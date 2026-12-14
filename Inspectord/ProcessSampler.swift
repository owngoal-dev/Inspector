import Darwin
import Dispatch
import Foundation

final class ProcessSampler {
    private static let maximumProcessCount = 2_048
    private typealias SandboxCheck = @convention(c) (Int32, UnsafePointer<CChar>?, Int32) -> Int32
    private static let sandboxCheck: SandboxCheck? = PrivateSystem.symbol("sandbox_check")

    func snapshot(collectors: ProcessCollectorMask, generation: UInt64, network: [Int32: NetworkUsage]? = nil) -> ProcessSnapshot? {
        guard let pids = listAllPIDs() else { return nil }
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let sampleUptime = DispatchTime.now().uptimeNanoseconds
        let usages = pids.map { ($0, resourceUsage(for: $0)) }
        let processes: [ProcessRecord] = usages.compactMap { pid, usage in
            autoreleasepool {
                guard var record = record(for: pid, usage: usage, collectors: collectors) else { return nil }
                if let network {
                    if let net = network[pid] {
                        (record.networkBytesReceived, record.networkBytesSent, record.networkPacketsReceived, record.networkPacketsSent) =
                            (net.bytesReceived, net.bytesSent, net.packetsReceived, net.packetsSent)
                    }
                    record.availability.insert(.network)
                }
                return record
            }
        }
        return ProcessSnapshot(
            generation: generation, sampleUptimeNanoseconds: sampleUptime,
            machTimebaseNumerator: timebase.numer, machTimebaseDenominator: timebase.denom,
            processes: processes, system: systemRecord(processes: processes)
        )
    }

    func record(for pid: Int32, collectors: ProcessCollectorMask) -> ProcessRecord? {
        record(for: pid, usage: resourceUsage(for: pid), collectors: collectors)
    }

    func isCurrent(_ identity: ProcessIdentity) -> Bool {
        if let startTime = startTime(for: identity.pid) { return startTime == identity.startTime }
        return identity.pid == 0 && identity.startTime == 0
    }

    func startTime(for pid: Int32) -> UInt64? {
        resourceUsage(for: pid).flatMap { $0.ri_proc_start_abstime != 0 ? $0.ri_proc_start_abstime : nil }
    }

    private func listAllPIDs() -> [Int32]? {
        let reported = Int(inspectorProcListAllPIDs(nil, 0))
        guard reported > 0, reported <= Self.maximumProcessCount else { return nil }
        let capacity = min(reported + 64, Self.maximumProcessCount)
        var pids = [Int32](repeating: 0, count: capacity)
        let count = Int(inspectorProcListAllPIDs(&pids, Int32(capacity * MemoryLayout<Int32>.stride)))
        guard count >= 0, count <= capacity else { return nil }
        pids.removeSubrange(count..<pids.count)
        if !pids.contains(0) {
            guard pids.count < Self.maximumProcessCount else { return nil }
            pids.insert(0, at: 0)
        }
        return pids
    }

    private func record(for pid: Int32, usage: rusage_info_v4?, collectors: ProcessCollectorMask) -> ProcessRecord? {
        var process = ProcessRecord(pid: pid)
        if let u = usage {
            process.startTime = u.ri_proc_start_abstime
            (process.userTime, process.systemTime) = (u.ri_user_time, u.ri_system_time)
            (process.packageIdleWakeups, process.interruptWakeups, process.pageIns) = (u.ri_pkg_idle_wkups, u.ri_interrupt_wkups, u.ri_pageins)
            (process.wiredSize, process.residentSize, process.physicalFootprint) = (u.ri_wired_size, u.ri_resident_size, u.ri_phys_footprint)
            (process.diskBytesRead, process.diskBytesWritten) = (u.ri_diskio_bytesread, u.ri_diskio_byteswritten)
            process.availability.insert(.resourceUsage)
        } else if pid != 0 {
            return nil
        }

        if let rawInfo = PrivateSystem.procInfo(pid, flavor: 2, size: 232) {
            rawInfo.withUnsafeBytes { bytes in
                populateBSDInfo(from: bytes, into: &process)
                if collectors.contains(.taskCounters) { populateTaskInfo(from: bytes, into: &process) }
            }
        } else {
            process.name = PrivateSystem.procString(capacity: 256) { inspectorProcName(pid, $0, $1) } ?? ""
        }
        if pid == 0, process.name.isEmpty { process.name = "kernel_task" }

        if collectors.contains(.fileDescriptors), process.availability.contains(.bsd) {
            if let fds = PrivateSystem.procFileDescriptors(pid) {
                process.fileDescriptorCount = UInt32(fds.count)
                process.socketCount = UInt32(fds.reduce(0) { $0 + ($1.kind == .socket ? 1 : 0) })
                process.availability.insert(.fileDescriptors)
            }
        } else {
            process.fileDescriptorCount = 0
        }

        func collect<T>(_ mask: ProcessCollectorMask, _ flag: ProcessAvailability, _ keyPath: WritableKeyPath<ProcessRecord, T>, _ fetch: () -> T?) {
            guard collectors.contains(mask), let value = fetch() else { return }
            process[keyPath: keyPath] = value
            process.availability.insert(flag)
        }
        collect(.executablePaths, .executablePath, \.executablePath) { PrivateSystem.procPath(pid) }
        collect(.commandLines, .commandLine, \.arguments) { commandLine(for: pid) }
        collect(.ports, .ports, \.portCount) { portCount(for: pid) }
        collect(.sandbox, .sandbox, \.sandboxStatus) { sandboxStatus(for: pid) }
        if collectors.contains(.taskMetadata) { populateTaskMetadata(pid: pid, process: &process) }

        return pid != 0 && process.startTime == 0 ? nil : process
    }

    private func resourceUsage(for pid: Int32) -> rusage_info_v4? {
        var usage = rusage_info_v4()
        return inspectorProcPIDResourceUsage(pid, 4, &usage) == 0 ? usage : nil
    }

    private func populateBSDInfo(from b: UnsafeRawBufferPointer, into p: inout ProcessRecord) {
        (p.flags, p.status, p.parentPID, p.userID, p.groupID) = (b.read(at: 0), b.read(at: 4), b.read(at: 16), b.read(at: 20), b.read(at: 24))
        (p.fileDescriptorCount, p.terminalDevice, p.nice) = (b.read(at: 96), b.read(at: 108), b.read(at: 116))
        let registered = b.inspectorCString(at: 64, capacity: 32)
        p.name = registered.isEmpty ? b.inspectorCString(at: 48, capacity: 16) : registered
        p.availability.insert(.bsd)
    }

    private func populateTaskInfo(from b: UnsafeRawBufferPointer, into p: inout ProcessRecord) {
        let base = 136
        let u64: (Int) -> UInt64 = { UInt64(clamping: b.read(Int32.self, at: base + $0)) }
        p.virtualSize = b.read(at: base)
        if p.residentSize == 0 { p.residentSize = b.read(at: base + 8) }
        (p.faults, p.copyOnWriteFaults) = (u64(52), u64(60))
        (p.messagesSent, p.messagesReceived) = (u64(64), u64(68))
        (p.machSystemCalls, p.unixSystemCalls, p.contextSwitches) = (u64(72), u64(76), u64(80))
        (p.threadCount, p.runningThreadCount) = (UInt32(clamping: b.read(Int32.self, at: base + 84)), UInt32(clamping: b.read(Int32.self, at: base + 88)))
        p.priority = b.read(at: base + 92)
        p.availability.insert(.task)
    }

    private func portCount(for pid: Int32) -> UInt32? {
        PrivateSystem.procInfo(pid, flavor: 32, size: 8)?.withUnsafeBytes {
            let size: UInt32 = $0.read(at: 0), free: UInt32 = $0.read(at: 4)
            return size >= free ? size - free : nil
        }
    }

    private func commandLine(for pid: Int32) -> [String]? {
        var mib = [Int32(CTL_KERN), Int32(KERN_PROCARGS2), pid], size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4, size <= 65_536 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &bytes, &size, nil, 0) == 0, size >= 4 else { return nil }
        let argCount = bytes.withUnsafeBytes { $0.read(Int32.self, at: 0) }
        guard argCount >= 0, argCount <= 128 else { return nil }
        return bytes[4..<size].drop { $0 != 0 }.split(separator: 0).prefix(Int(argCount)).map { String(decoding: $0, as: UTF8.self) }
    }

    private func sandboxStatus(for pid: Int32) -> ProcessSandboxStatus? {
        guard pid != 0, let check = Self.sandboxCheck else { return pid == 0 ? .unrestricted : nil }
        let result = check(pid, nil, 0)
        return result < 0 ? nil : result == 0 ? .unrestricted : .sandboxed
    }

    private func populateTaskMetadata(pid: Int32, process: inout ProcessRecord) {
        var info = kinfo_proc(), infoSize = MemoryLayout<kinfo_proc>.size
        var mib = [Int32(CTL_KERN), Int32(KERN_PROC), Int32(KERN_PROC_PID), pid]
        if sysctl(&mib, 4, &info, &infoSize, nil, 0) == 0, infoSize == MemoryLayout<kinfo_proc>.size {
            process.basePriority = Int32(info.kp_proc.p_priority)
        }
        PrivateSystem.withTask(pid) { task -> Void? in
            process.availability.insert(.taskMetadata)
            if let basic = PrivateSystem.taskInfo(task, flavor: MACH_TASK_BASIC_INFO, mach_task_basic_info_data_t()) {
                process.maximumResidentSize = basic.resident_size_max
            }
            var role: integer_t = 0, roleCount: mach_msg_type_number_t = 1, getDefault = boolean_t(0)
            if task_policy_get(task, task_policy_flavor_t(TASK_CATEGORY_POLICY), &role, &roleCount, &getDefault) == KERN_SUCCESS {
                process.taskRole = UInt32(bitPattern: role)
            }
            if let power = PrivateSystem.taskInfo(task, flavor: TASK_POWER_INFO, task_power_info_data_t()) {
                process.timerWakeups = power.task_timer_wakeups_bin_1.saturatingAdd(power.task_timer_wakeups_bin_2)
            }
            return ()
        }
    }

    private func systemRecord(processes: [ProcessRecord]) -> SystemRecord {
        let info = ProcessInfo.processInfo
        var record = SystemRecord(physicalMemory: info.physicalMemory, activeProcessorCount: UInt32(clamping: info.activeProcessorCount))
        for p in processes {
            record.totalThreadCount = record.totalThreadCount.saturatingAdd(UInt64(p.threadCount))
            record.totalUserTime = record.totalUserTime.saturatingAdd(p.userTime)
            record.totalSystemTime = record.totalSystemTime.saturatingAdd(p.systemTime)
        }
        if let stats = PrivateSystem.machInfo(vm_statistics64(), { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &$1) }) {
            let (free, overflow) = UInt64(stats.free_count).multipliedReportingOverflow(by: UInt64(vm_kernel_page_size))
            record.freeMemory = overflow ? .max : free
        }
        return record
    }
}
