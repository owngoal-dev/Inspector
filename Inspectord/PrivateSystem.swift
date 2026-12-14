import Darwin
import XPC

enum PrivateSystem {
    private typealias TaskRead = @convention(c) (mach_port_t, Int32, UnsafeMutablePointer<mach_port_t>) -> kern_return_t
    private static let taskRead: TaskRead? = symbol("task_read_for_pid")

    static func symbol<T>(_ name: String, in library: String? = nil) -> T? {
        dlopen(library, RTLD_LAZY).flatMap { dlsym($0, name) }.map { unsafeBitCast($0, to: T.self) }
    }

    static func fail<T>(_ code: Int32, ifZero: Bool = false) -> T? {
        if !ifZero || errno == 0 { errno = code }
        return nil
    }

    @discardableResult
    static func withTask<T>(_ pid: Int32, _ body: (mach_port_t) -> T?) -> T? {
        guard let taskRead else { return fail(ENOTSUP) }
        var task = mach_port_t(MACH_PORT_NULL)
        guard taskRead(mach_task_self_, pid, &task) == KERN_SUCCESS, task != MACH_PORT_NULL else { return fail(EPERM) }
        defer { mach_port_deallocate(mach_task_self_, task) }
        return body(task)
    }

    static func procInfo(_ pid: Int32, flavor: Int32, arg: UInt64 = 0, size: Int) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: size)
        return inspectorProcPIDInfo(pid, flavor, arg, &bytes, Int32(size)) == size ? bytes : nil
    }

    static func procFileDescriptors(_ pid: Int32) -> [(fd: Int32, kind: FileDescriptorKind)]? {
        let required = Int(inspectorProcPIDInfo(pid, 1, 0, nil, 0))
        guard required > 0, required <= 32_768 else { return fail(required > 0 ? ENOSPC : ESRCH, ifZero: true) }
        var bytes = [UInt8](repeating: 0, count: min(required * 2, 32_768))
        let count = Int(inspectorProcPIDInfo(pid, 1, 0, &bytes, Int32(bytes.count)))
        guard count > 0, count <= bytes.count else { return fail(ESRCH, ifZero: true) }
        return bytes.withUnsafeBytes { buf in
            stride(from: 0, to: count - 7, by: 8).compactMap { offset in
                FileDescriptorKind(rawValue: buf.read(UInt32.self, at: offset + 4)).map { (buf.read(Int32.self, at: offset), $0) }
            }
        }
    }

    static func procString(capacity: Int, _ read: (UnsafeMutableRawPointer, UInt32) -> Int32) -> String? {
        var buffer = [UInt8](repeating: 0, count: capacity)
        let count = Int(read(&buffer, UInt32(capacity)))
        guard count > 0, count <= capacity else { return nil }
        return String(decoding: buffer[..<(buffer.prefix(count).firstIndex(of: 0) ?? count)], as: UTF8.self)
    }

    static func procPath(_ pid: Int32) -> String? {
        procString(capacity: Int(MAXPATHLEN)) { inspectorProcPIDPath(pid, $0, $1) }
    }

    static func machInfo<T>(_ initial: T, _ read: (UnsafeMutablePointer<integer_t>, inout mach_msg_type_number_t) -> kern_return_t) -> T? {
        var info = initial, count = mach_msg_type_number_t(MemoryLayout<T>.size / MemoryLayout<integer_t>.size)
        let ok = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { read($0, &count) == KERN_SUCCESS }
        }
        return ok ? info : nil
    }

    static func taskInfo<T>(_ task: mach_port_t, flavor: Int32, _ initial: T) -> T? {
        machInfo(initial) { task_info(task, task_flavor_t(flavor), $0, &$1) }
    }
}

@_silgen_name("proc_listallpids") func inspectorProcListAllPIDs(_ buffer: UnsafeMutableRawPointer?, _ size: Int32) -> Int32
@_silgen_name("proc_name") func inspectorProcName(_ pid: Int32, _ buffer: UnsafeMutableRawPointer, _ size: UInt32) -> Int32
@_silgen_name("proc_pidpath") func inspectorProcPIDPath(_ pid: Int32, _ buffer: UnsafeMutableRawPointer, _ size: UInt32) -> Int32
@_silgen_name("proc_pidinfo") func inspectorProcPIDInfo(_ pid: Int32, _ flavor: Int32, _ argument: UInt64, _ buffer: UnsafeMutableRawPointer?, _ size: Int32) -> Int32
@_silgen_name("proc_pidfdinfo") func inspectorProcPIDFDInfo(_ pid: Int32, _ descriptor: Int32, _ flavor: Int32, _ buffer: UnsafeMutableRawPointer?, _ size: Int32) -> Int32
@_silgen_name("proc_pid_rusage") func inspectorProcPIDResourceUsage(_ pid: Int32, _ flavor: Int32, _ buffer: UnsafeMutableRawPointer) -> Int32
@_silgen_name("mach_vm_read_overwrite") func inspectorMachVMReadOverwrite(_ task: mach_port_t, _ address: mach_vm_address_t, _ size: mach_vm_size_t, _ destination: mach_vm_address_t, _ copied: UnsafeMutablePointer<mach_vm_size_t>) -> kern_return_t
@_silgen_name("xpc_connection_get_audit_token") func inspectorXPCConnectionGetAuditToken(_ connection: xpc_connection_t, _ token: UnsafeMutablePointer<audit_token_t>)
@_silgen_name("xpc_copy_entitlement_for_token") func inspectorXPCCopyEntitlement(_ name: UnsafePointer<CChar>, _ token: UnsafeMutablePointer<audit_token_t>) -> xpc_object_t?
@_silgen_name("xpc_connection_create_mach_service") func inspectorCreateMachServiceListener(_ name: UnsafePointer<CChar>, _ targetQueue: DispatchQueue?, _ flags: UInt64) -> xpc_connection_t?

extension UInt64 {
    func saturatingAdd(_ rhs: UInt64) -> UInt64 { self > .max - rhs ? .max : self + rhs }
}

extension UnsafeRawBufferPointer {
    func read<T>(_ type: T.Type = T.self, at offset: Int) -> T { loadUnaligned(fromByteOffset: offset, as: type) }

    func inspectorLoad<T>(_ type: T.Type = T.self, at offset: Int) -> T? {
        let (end, overflow) = offset.addingReportingOverflow(MemoryLayout<T>.size)
        guard !overflow, offset >= 0, end <= count else { return nil }
        return loadUnaligned(fromByteOffset: offset, as: type)
    }

    func inspectorCString(at offset: Int, capacity: Int) -> String {
        guard offset >= 0, capacity >= 0, offset + capacity <= count else { return "" }
        let bytes = self[offset..<(offset + capacity)]
        return String(decoding: bytes[..<(bytes.firstIndex(of: 0) ?? bytes.endIndex)], as: UTF8.self)
    }
}
