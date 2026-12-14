import Darwin
import Foundation
import MachO

final class DetailSampler {
    private static let maximumPorts = 8_192, maximumModules = 2_048
    private typealias CopyLoadedKextInfo = @convention(c) (CFArray?, CFArray?) -> Unmanaged<CFDictionary>?
    private static let copyLoadedKextInfo: CopyLoadedKextInfo? = PrivateSystem.symbol(
        "OSKextCopyLoadedKextInfo", in: "/System/Library/Frameworks/IOKit.framework/IOKit"
    )

    private let processes: ProcessSampler

    init(processes: ProcessSampler) { self.processes = processes }

    func snapshot(kind: ProcessDetailKind, identity: ProcessIdentity) -> ProcessDetailSnapshot {
        guard processes.isCurrent(identity) else { return failure(kind, identity, ESRCH) }
        let pid = identity.pid
        switch kind {
        case .summary:
            return processes.record(for: pid, collectors: .all).map {
                ProcessDetailSnapshot(identity: identity, kind: kind, status: .available, errorCode: 0, process: $0, bundle: bundleMetadata(for: $0.executablePath))
            } ?? failure(kind, identity, ESRCH)
        case .threads: return threads(for: pid).map { ProcessDetailSnapshot(identity: identity, kind: kind, status: .available, errorCode: 0, threads: $0) } ?? failure(kind, identity, errno)
        case .files: return files(for: pid).map { ProcessDetailSnapshot(identity: identity, kind: kind, status: .available, errorCode: 0, files: $0) } ?? failure(kind, identity, errno)
        case .ports: return ports(for: pid).map { ProcessDetailSnapshot(identity: identity, kind: kind, status: .available, errorCode: 0, ports: $0) } ?? failure(kind, identity, errno)
        case .modules: return modules(for: pid).map { ProcessDetailSnapshot(identity: identity, kind: kind, status: $0.status, errorCode: 0, modules: $0.records) } ?? failure(kind, identity, errno)
        }
    }

    private func threads(for pid: Int32) -> [ThreadRecord]? {
        var ids = [UInt64](repeating: 0, count: 4_096)
        let bufferSize = Int32(ids.count * MemoryLayout<UInt64>.size)
        let bytes = inspectorProcPIDInfo(pid, 28, 0, &ids, bufferSize)
        let (flavor, result): (Int32, Int32) = bytes > 0 ? (15, bytes) : (5, inspectorProcPIDInfo(pid, 6, 0, &ids, bufferSize))
        guard result > 0, result <= bufferSize else { return PrivateSystem.fail(ESRCH, ifZero: true) }
        return ids.prefix(Int(result) / 8).compactMap { id in
            guard id != 0 else { return nil }
            return autoreleasepool {
                PrivateSystem.procInfo(pid, flavor: flavor, arg: id, size: 112)?.withUnsafeBytes { b in
                    ThreadRecord(
                        id: id, userTime: b.read(at: 0), systemTime: b.read(at: 8), cpuUsage: b.read(at: 16),
                        policy: b.read(at: 20), runState: b.read(at: 24), flags: b.read(at: 28), sleepTime: b.read(at: 32),
                        currentPriority: b.read(at: 36), basePriority: b.read(at: 40), maximumPriority: b.read(at: 44),
                        name: b.inspectorCString(at: 48, capacity: 64)
                    )
                }
            }
        }
    }

    private func files(for pid: Int32) -> [FileDescriptorRecord]? {
        PrivateSystem.procFileDescriptors(pid)?.compactMap { fd, kind in
            autoreleasepool { file(pid: pid, descriptor: fd, kind: kind) }
        }
    }

    private func file(pid: Int32, descriptor: Int32, kind: FileDescriptorKind) -> FileDescriptorRecord? {
        let (flavor, size): (Int32, Int) = switch kind {
        case .vnode: (2, 1_200)
        case .socket: (3, 792)
        case .pipe: (6, 184)
        case .kqueue: (7, 168)
        }
        var info = [UInt8](repeating: 0, count: size)
        guard inspectorProcPIDFDInfo(pid, descriptor, flavor, &info, Int32(size)) == size else { return nil }
        return info.withUnsafeBytes { b in
            var record = FileDescriptorRecord(descriptor: descriptor, kind: kind, openFlags: b.read(at: 0))
            switch kind {
            case .vnode:
                (record.object, record.path) = (b.read(at: 32), b.inspectorCString(at: 176, capacity: 1_024))
            case .pipe:
                (record.object, record.peer, record.status, record.detail) = (b.read(at: 160), b.read(at: 168), b.read(at: 176), "PIPE")
            case .kqueue:
                let status: UInt32 = b.read(at: 160)
                (record.status, record.object, record.detail) = (status, UInt64(status), "KQUEUE")
            case .socket:
                let base = 264, socketKind: Int32 = b.read(at: 256), family: Int32 = b.read(at: 184)
                (record.object, record.status) = (b.read(at: 160), UInt32(bitPattern: socketKind))
                switch socketKind {
                case 1, 2:
                    let port: (Int) -> UInt16 = { UInt16(bigEndian: UInt16(truncatingIfNeeded: b.read(UInt32.self, at: $0))) }
                    let endpoint: (String, UInt16) -> String = { $0.contains(":") ? "[\($0)]:\($1)" : "\($0):\($1)" }
                    let localPort = port(base + 4), remotePort = port(base)
                    record.localAddress = endpoint(address(b, family: family, at: base + 48), localPort)
                    record.remoteAddress = remotePort == 0 ? "Listening" : endpoint(address(b, family: family, at: base + 32), remotePort)
                    record.detail = (socketKind == 2 ? "TCP" : "UDP") + (family == AF_INET6 ? "6" : "")
                case 3:
                    (record.peer, record.localAddress, record.remoteAddress, record.detail) = (
                        b.read(at: base), b.inspectorCString(at: base + 18, capacity: 104),
                        b.inspectorCString(at: base + 273, capacity: 104), "UNIX \(b.read(Int32.self, at: 176))"
                    )
                case 4: record.detail = "NDRV \(family)"
                case 5: record.detail = "KEVNT \(b.read(UInt32.self, at: base))/\(b.read(UInt32.self, at: base + 4))/\(b.read(UInt32.self, at: base + 8))"
                case 6: record.detail = "KCTL \(b.inspectorCString(at: base + 24, capacity: 96))"
                default: record.detail = "SOCKET \(family)"
                }
            }
            return record
        }
    }

    private func ports(for pid: Int32) -> [MachPortRecord]? {
        PrivateSystem.withTask(pid) { task in
            var space = ipc_info_space_t(), table: ipc_info_name_array_t?, tree: ipc_info_tree_name_array_t?
            var tableCount: mach_msg_type_number_t = 0, treeCount: mach_msg_type_number_t = 0
            guard mach_port_space_info(task, &space, &table, &tableCount, &tree, &treeCount) == KERN_SUCCESS else {
                return PrivateSystem.fail(EPERM)
            }
            defer {
                deallocateVM(table, count: tableCount)
                deallocateVM(tree, count: treeCount)
            }
            guard tableCount <= Self.maximumPorts, let table else { return PrivateSystem.fail(ENOSPC) }
            return (0..<Int(tableCount)).map { index in
                autoreleasepool {
                    let info = table[index]
                    var objectType = ipc_info_object_type_t(rawValue: 0)!, objectAddress: mach_vm_address_t = 0
                    let kobjType = mach_port_kobject(task, info.iin_name, &objectType, &objectAddress) == KERN_SUCCESS ? UInt32(objectType.rawValue) : 0
                    return MachPortRecord(
                        name: info.iin_name, rights: info.iin_type, userReferences: info.iin_urefs,
                        object: info.iin_object, objectType: kobjType,
                        setMembers: portSetMembers(task: task, name: info.iin_name, rights: info.iin_type)
                    )
                }
            }
        }
    }

    private func portSetMembers(task: mach_port_t, name: mach_port_name_t, rights: mach_port_type_t) -> [UInt32] {
        guard rights & mach_port_type_t(1 << 19) != 0 else { return [] }
        var members: mach_port_name_array_t?, count: mach_msg_type_number_t = 0
        guard mach_port_get_set_status(task, name, &members, &count) == KERN_SUCCESS else { return [] }
        defer { deallocateVM(members, count: count) }
        guard count <= Self.maximumPorts, let members else { return [] }
        return Array(UnsafeBufferPointer(start: members, count: Int(count)))
    }

    private func deallocateVM<T>(_ pointer: UnsafeMutablePointer<T>?, count: mach_msg_type_number_t) {
        guard let pointer else { return }
        vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: pointer)), vm_size_t(count) * vm_size_t(MemoryLayout<T>.stride))
    }

    private func modules(for pid: Int32) -> (records: [ModuleRecord], status: CollectorStatus)? {
        if pid == 0 { return kernelModules().map { ($0, .available) } }
        // Query dyld images before falling back to PROC_PIDREGIONPATHINFO:
        // walking launchd's VM map via PROC_PIDREGIONPATHINFO panics XNU 27.0.1
        // in vm_entry_lock.c, while TASK_DYLD_INFO + Mach-O headers already yield
        // every loaded image and its mapped size without touching region locks.
        if let dyld = PrivateSystem.withTask(pid, { task -> [ModuleRecord]? in
            guard let images = dyldImages(task: task), !images.isEmpty else { return nil }
            var seen = Set<String>()
            let records = images.compactMap { image -> ModuleRecord? in
                guard seen.count < Self.maximumModules, seen.insert(image.path).inserted else { return nil }
                return autoreleasepool {
                    ModuleRecord(
                        path: image.path, identifier: "", address: image.address,
                        size: imageSize(task: task, address: image.address), referenceCount: 0
                    )
                }
            }
            return records.sorted { $0.address < $1.address }
        }) {
            return (dyld, .available)
        }
        return regionModules(for: pid).map { ($0, .partial) }
    }

    private func regionModules(for pid: Int32) -> [ModuleRecord]? {
        var address: UInt64 = 0, regions = 0
        var modules = [String: (record: ModuleRecord, executable: Bool)]()
        while regions < 16_384, let bytes = PrivateSystem.procInfo(pid, flavor: 8, arg: address, size: 1_272) {
            regions += 1
            let (path, start, size, refs, exec) = bytes.withUnsafeBytes { b in
                (b.inspectorCString(at: 248, capacity: 1_024), b.read(UInt64.self, at: 80), b.read(UInt64.self, at: 88),
                 b.read(UInt32.self, at: 52), (b.read(UInt32.self, at: 0) | b.read(UInt32.self, at: 4)) & UInt32(VM_PROT_EXECUTE) != 0)
            }
            let (next, overflow) = start.addingReportingOverflow(size)
            guard size > 0, !overflow, next > address else { break }
            address = next
            guard !path.isEmpty else { continue }
            if modules[path] == nil, modules.count >= Self.maximumModules { return PrivateSystem.fail(ENOSPC) }
            let prev = modules[path]
            modules[path] = (
                ModuleRecord(
                    path: path, identifier: "",
                    address: prev.map { min($0.record.address, start) } ?? start,
                    size: (prev?.record.size ?? 0).saturatingAdd(size),
                    referenceCount: max(prev?.record.referenceCount ?? 0, refs)
                ),
                (prev?.executable ?? false) || exec
            )
        }
        guard regions > 0 else { return PrivateSystem.fail(ESRCH, ifZero: true) }
        return modules.values.filter(\.executable).map(\.record).sorted { $0.address < $1.address }
    }

    private func dyldImages(task: mach_port_t) -> [(address: UInt64, path: String)]? {
        guard let info = PrivateSystem.taskInfo(task, flavor: TASK_DYLD_INFO, task_dyld_info_data_t()),
              info.all_image_info_format == TASK_DYLD_ALL_IMAGE_INFO_64,
              let header = readMemory(task: task, address: info.all_image_info_addr, count: 16) else { return nil }
        let (imageCount, imageArray) = header.withUnsafeBytes { ($0.read(UInt32.self, at: 4), $0.read(UInt64.self, at: 8)) }
        let (byteCount, overflow) = Int(imageCount).multipliedReportingOverflow(by: 24)
        guard imageCount <= Self.maximumModules, !overflow,
              let entries = readMemory(task: task, address: imageArray, count: byteCount) else { return nil }
        return entries.withUnsafeBytes { b in
            stride(from: 0, to: byteCount, by: 24).compactMap { offset in
                autoreleasepool {
                    guard let path = readCString(task: task, address: b.read(UInt64.self, at: offset + 8)), !path.isEmpty else { return nil }
                    return (b.read(UInt64.self, at: offset), path)
                }
            }
        }
    }

    private func imageSize(task: mach_port_t, address: UInt64) -> UInt64 {
        guard let header = readMemory(task: task, address: address, count: 32) else { return 0 }
        let (magic, commandCount, commandBytes) = header.withUnsafeBytes {
            ($0.read(UInt32.self, at: 0), $0.read(UInt32.self, at: 16), $0.read(UInt32.self, at: 20))
        }
        let (start, overflow) = address.addingReportingOverflow(32)
        guard magic == MH_MAGIC_64, commandCount > 0, commandBytes >= 8, commandBytes <= 32_768,
              !overflow, let commands = readMemory(task: task, address: start, count: Int(commandBytes)) else { return 0 }
        return commands.withUnsafeBytes { b in
            var total: UInt64 = 0, offset = 0
            for _ in 0..<commandCount {
                guard let cmd: UInt32 = b.inspectorLoad(at: offset),
                      let cmdSize: UInt32 = b.inspectorLoad(at: offset + 4),
                      cmdSize >= 8, offset + Int(cmdSize) <= Int(commandBytes) else { break }
                if cmd == UInt32(LC_SEGMENT_64), cmdSize >= 72, let mapped: UInt64 = b.inspectorLoad(at: offset + 32) {
                    let name = b.inspectorCString(at: offset + 8, capacity: 16)
                    if name != "__PAGEZERO", name != "__LINKEDIT" { total = total.saturatingAdd(mapped) }
                }
                offset += Int(cmdSize)
            }
            return total
        }
    }

    private func readMemory(task: mach_port_t, address: UInt64, count: Int) -> [UInt8]? {
        guard count >= 0, count <= 65_536 else { return nil }
        if count == 0 { return [] }
        var bytes = [UInt8](repeating: 0, count: count), copied: mach_vm_size_t = 0
        let ok = bytes.withUnsafeMutableBytes {
            inspectorMachVMReadOverwrite(task, address, mach_vm_size_t(count), mach_vm_address_t(UInt(bitPattern: $0.baseAddress!)), &copied) == KERN_SUCCESS
        }
        return ok && copied == count ? bytes : nil
    }

    private func readCString(task: mach_port_t, address: UInt64) -> String? {
        guard address != 0 else { return nil }
        var bytes = [UInt8]()
        while bytes.count < Int(MAXPATHLEN) {
            let (chunkAddress, overflow) = address.addingReportingOverflow(UInt64(bytes.count))
            guard !overflow, let chunk = readMemory(task: task, address: chunkAddress, count: 64) else { return nil }
            if let end = chunk.firstIndex(of: 0) { return String(decoding: bytes + chunk[..<end], as: UTF8.self) }
            bytes.append(contentsOf: chunk)
        }
        return nil
    }

    private func kernelModules() -> [ModuleRecord]? {
        guard let copy = Self.copyLoadedKextInfo, let unmanaged = copy(nil, nil) else { return PrivateSystem.fail(ENOTSUP) }
        let dictionary = unmanaged.takeRetainedValue() as NSDictionary
        var records = [ModuleRecord]()
        for (key, value) in dictionary where records.count < Self.maximumModules {
            autoreleasepool {
                guard let info = value as? NSDictionary else { return }
                let id = key as? String ?? info["CFBundleIdentifier"] as? String ?? ""
                let num: (String) -> UInt64 = { (info[$0] as? NSNumber)?.uint64Value ?? 0 }
                records.append(ModuleRecord(
                    path: info["OSBundleExecutablePath"] as? String ?? info["OSBundlePath"] as? String ?? id,
                    identifier: id, address: num("OSBundleLoadAddress"),
                    size: num("OSBundleLoadSize"), referenceCount: UInt32(clamping: num("OSBundleRetainCount"))
                ))
            }
        }
        return records.sorted { $0.address < $1.address }
    }

    private func bundleMetadata(for executablePath: String) -> BundleMetadata? {
        let dir = URL(fileURLWithPath: executablePath).deletingLastPathComponent()
        guard dir.pathExtension == "app" else { return nil }
        let plist = dir.appendingPathComponent("Info.plist")
        guard let size = ((try? FileManager.default.attributesOfItem(atPath: plist.path))?[.size] as? NSNumber)?.intValue,
              size > 0, size <= 1_024 * 1_024,
              let data = try? Data(contentsOf: plist, options: .mappedIfSafe),
              let values = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        let str: (String) -> String = { (values[$0] as? String) ?? (values[$0] as? NSNumber)?.stringValue ?? "" }
        return BundleMetadata(
            identifier: str("CFBundleIdentifier"), name: str("CFBundleName"), displayName: str("CFBundleDisplayName"),
            version: str("CFBundleVersion"), minimumOSVersion: str("MinimumOSVersion"), SDKName: str("DTSDKName"),
            platformVersion: str("DTPlatformVersion"), compiler: str("DTCompiler")
        )
    }

    private func address(_ bytes: UnsafeRawBufferPointer, family: Int32, at offset: Int) -> String {
        let (count, start) = family == AF_INET ? (4, offset + 12) : family == AF_INET6 ? (16, offset) : (0, -1)
        guard count > 0, start >= 0, start + count <= bytes.count, let base = bytes.baseAddress else { return "" }
        var output = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        return inet_ntop(family, base.advanced(by: start), &output, socklen_t(output.count)).map { _ in String(cString: output) } ?? ""
    }

    private func failure(_ kind: ProcessDetailKind, _ identity: ProcessIdentity, _ error: Int32) -> ProcessDetailSnapshot {
        let status: CollectorStatus = switch error {
        case ESRCH: .processExited
        case EPERM, EACCES: .permissionDenied
        case ENOTSUP: .unsupported
        default: .failed
        }
        return ProcessDetailSnapshot(identity: identity, kind: kind, status: status, errorCode: error)
    }
}
