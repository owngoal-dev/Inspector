#if targetEnvironment(simulator)
import Foundation

struct SimulatorProcessSource {
    private var generation: UInt64 = 0, userTimes: [Int32: UInt64] = [:]
    private var lastUptime = DispatchTime.now().uptimeNanoseconds

    private static let names = "launchd SpringBoard backboardd mediaserverd locationd Inspector MobileSafari MobileMail Preferences cfprefsd logd notifyd configd wifid bluetoothd apsd nsurlsessiond kbd".split(separator: " ").map(String.init)

    mutating func snapshot() -> ProcessSnapshot {
        generation += 1
        let tick = generation, uptime = DispatchTime.now().uptimeNanoseconds, elapsed = uptime - lastUptime
        lastUptime = uptime
        let processes = Self.names.enumerated().map { i, name -> ProcessRecord in
            let pid = Int32(i == 0 ? 1 : 100 + i * 7), isApp = name.first?.isUppercase == true && name != "SpringBoard"
            let isBusy = (tick + UInt64(i)) % UInt64(3 + i % 5) == 0
            userTimes[pid, default: 0] += isBusy ? elapsed / 10 * UInt64(i % 4 + 1) : elapsed / 1_000
            let path = isApp ? "/Applications/\(name).app/\(name)" : "/usr/libexec/\(name)"
            return ProcessRecord(
                pid: pid, parentPID: i == 0 ? 0 : 1, userID: isApp ? 501 : 0,
                threadCount: UInt32(3 + i % 9), runningThreadCount: UInt32(i % 2), priority: 31, basePriority: 31,
                fileDescriptorCount: UInt32(12 + i * 3), socketCount: UInt32(i % 4), portCount: UInt32(80 + i * 11),
                availability: [.bsd, .task, .fileDescriptors, .ports, .executablePath, .network],
                sandboxStatus: isApp ? .sandboxed : .unrestricted, startTime: UInt64(i + 1) * 1_000, userTime: userTimes[pid, default: 0],
                residentSize: UInt64(8 + i * 6) << 20, physicalFootprint: UInt64(5 + i * 4) << 20 + (tick % 7) << 16,
                virtualSize: 400 << 30, diskBytesRead: tick << 14, diskBytesWritten: tick << 12,
                networkBytesReceived: tick << 10, networkBytesSent: tick << 8, name: name, executablePath: path, arguments: [path]
            )
        }
        let system = SystemRecord(physicalMemory: 8 << 30, freeMemory: 3 << 30, activeProcessorCount: 6, totalThreadCount: processes.reduce(0) { $0 + UInt64($1.threadCount) })
        return ProcessSnapshot(generation: generation, sampleUptimeNanoseconds: uptime, machTimebaseNumerator: 1, machTimebaseDenominator: 1, processes: processes, system: system)
    }

    func details(_ kind: ProcessDetailKind, for identity: ProcessIdentity) -> ProcessDetailSnapshot {
        var result = ProcessDetailSnapshot(identity: identity, kind: kind, status: .available, errorCode: 0)
        switch kind {
        case .summary:
            var copy = self
            result.process = copy.snapshot().processes.first { $0.pid == identity.pid }
            result.bundle = BundleMetadata(identifier: "com.example.simulated", name: "Simulated", displayName: "Simulated", version: "1.0", minimumOSVersion: "13.0", SDKName: "iphoneos", platformVersion: "", compiler: "")
        case .threads:
            result.threads = (0..<8).map { (i: Int) in ThreadRecord(id: UInt64(0x1a00 + i), userTime: 0, systemTime: 0, cpuUsage: Int32(i * 37 % 200), policy: 1, runState: Int32(i % 3 + 1), flags: 0, sleepTime: Int32(i), currentPriority: Int32(31 + i), basePriority: 31, maximumPriority: 63, name: i == 0 ? "com.apple.main-thread" : "") }
        case .files:
            result.files = (0..<24).map { i in
                let isSocket = i % 5 == 4
                return FileDescriptorRecord(descriptor: Int32(i), kind: isSocket ? .socket : .vnode, path: isSocket ? "" : "/private/var/mobile/Library/Caches/com.example.simulated/store-\(i).sqlite", localAddress: isSocket ? "127.0.0.1:\(5000 + i)" : "", detail: isSocket ? "tcp4" : "")
            }
        case .ports:
            result.ports = (0..<40).map { (i: Int) in MachPortRecord(name: UInt32(0x103 + i * 0x100), rights: i % 3 == 0 ? 0x20000 : 0x10000, userReferences: UInt32(1 + i % 5), object: UInt32(0x4000 + i), objectType: 0, setMembers: []) }
        case .modules:
            result.modules = ["dyld", "libSystem.B.dylib", "Foundation", "UIKitCore", "CoreFoundation"].enumerated().map {
                ModuleRecord(path: "/usr/lib/\($1)", identifier: "", address: 0x1_8000_0000 + UInt64($0) << 24, size: UInt64($0 + 1) << 20, referenceCount: 1)
            }
        }
        return result
    }
}
#endif
