struct ProcessAvailability: OptionSet, Codable, Sendable {
    let rawValue: UInt64

    init(rawValue: UInt64) { self.rawValue = rawValue }
    init(from decoder: Decoder) throws { rawValue = try decoder.singleValueContainer().decode(UInt64.self) }
    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    static let bsd = Self(rawValue: 1 << 0), task = Self(rawValue: 1 << 1), resourceUsage = Self(rawValue: 1 << 2)
    static let fileDescriptors = Self(rawValue: 1 << 3), executablePath = Self(rawValue: 1 << 4), commandLine = Self(rawValue: 1 << 5)
    static let ports = Self(rawValue: 1 << 6), sandbox = Self(rawValue: 1 << 7), network = Self(rawValue: 1 << 8), taskMetadata = Self(rawValue: 1 << 9)
}

enum ProcessSandboxStatus: Int8, Codable, Sendable { case unavailable = -1, unrestricted = 0, sandboxed = 1 }

struct SystemRecord: Codable, Equatable, Sendable {
    var physicalMemory: UInt64 = 0, freeMemory: UInt64 = 0
    var activeProcessorCount: UInt32 = 0
    var totalThreadCount: UInt64 = 0, totalUserTime: UInt64 = 0, totalSystemTime: UInt64 = 0
    var networkStatus: CollectorStatus = .unsupported
    var networkErrorCode: Int32 = 0
}

struct ProcessIdentity: Codable, Hashable, Sendable {
    let pid: Int32
    let startTime: UInt64
}

struct ProcessRecord: Codable, Equatable, Sendable {
    var pid: Int32, parentPID: Int32 = 0
    var userID: UInt32 = 0, groupID: UInt32 = 0, status: UInt32 = 0, flags: UInt32 = 0
    var nice: Int32 = 0
    var threadCount: UInt32 = 0, runningThreadCount: UInt32 = 0
    var priority: Int32 = 0, basePriority: Int32 = 0
    var terminalDevice: UInt32 = 0, taskRole: UInt32 = 0, fileDescriptorCount: UInt32 = 0, socketCount: UInt32 = 0, portCount: UInt32 = 0
    var availability: ProcessAvailability = []
    var sandboxStatus: ProcessSandboxStatus = .unavailable
    var startTime: UInt64 = 0, userTime: UInt64 = 0, systemTime: UInt64 = 0
    var packageIdleWakeups: UInt64 = 0, interruptWakeups: UInt64 = 0, timerWakeups: UInt64 = 0, pageIns: UInt64 = 0
    var wiredSize: UInt64 = 0, residentSize: UInt64 = 0, physicalFootprint: UInt64 = 0, maximumResidentSize: UInt64 = 0, virtualSize: UInt64 = 0
    var diskBytesRead: UInt64 = 0, diskBytesWritten: UInt64 = 0, faults: UInt64 = 0, copyOnWriteFaults: UInt64 = 0
    var messagesSent: UInt64 = 0, messagesReceived: UInt64 = 0, machSystemCalls: UInt64 = 0, unixSystemCalls: UInt64 = 0, contextSwitches: UInt64 = 0
    var networkBytesReceived: UInt64 = 0, networkBytesSent: UInt64 = 0, networkPacketsReceived: UInt64 = 0, networkPacketsSent: UInt64 = 0
    var name = "", executablePath = ""
    var arguments: [String] = []

    var identity: ProcessIdentity { ProcessIdentity(pid: pid, startTime: startTime) }
    var totalCPUTime: UInt64 { userTime > .max - systemTime ? .max : userTime + systemTime }
}

struct ProcessSnapshot: Codable, Equatable, Sendable {
    let generation, sampleUptimeNanoseconds: UInt64
    let machTimebaseNumerator, machTimebaseDenominator: UInt32
    let processes: [ProcessRecord]
    var system = SystemRecord()
}

struct ProcessInterval: Equatable, Sendable {
    let process: ProcessRecord
    let elapsedNanoseconds, cpuTimeNanoseconds, diskBytesRead, timerWakeups, networkBytesReceived: UInt64

    var cpuCoreFraction: Double { elapsedNanoseconds > 0 ? Double(cpuTimeNanoseconds) / Double(elapsedNanoseconds) : 0 }
}

struct ProcessSnapshotUpdate: Equatable, Sendable {
    let snapshot: ProcessSnapshot
    let intervals: [ProcessInterval]
    let started, exited: [ProcessIdentity]
}

struct ProcessSnapshotReducer: Sendable {
    private var previous: ProcessSnapshot?

    mutating func reset() { previous = nil }

    mutating func consume(_ snapshot: ProcessSnapshot) -> ProcessSnapshotUpdate {
        defer { previous = snapshot }
        guard let previous else {
            return ProcessSnapshotUpdate(snapshot: snapshot, intervals: [], started: snapshot.processes.map(\.identity), exited: [])
        }
        let elapsed = delta(snapshot.sampleUptimeNanoseconds, previous.sampleUptimeNanoseconds)
        let previousByIdentity = Dictionary(previous.processes.map { ($0.identity, $0) }, uniquingKeysWith: { _, latest in latest })
        let currentIdentities = Set(snapshot.processes.map(\.identity))
        var intervals = [ProcessInterval](), started = [ProcessIdentity]()
        for process in snapshot.processes {
            guard let old = previousByIdentity[process.identity] else {
                started.append(process.identity)
                continue
            }
            let cpuTime = machTicksToNanoseconds(delta(process.totalCPUTime, old.totalCPUTime), numerator: snapshot.machTimebaseNumerator, denominator: snapshot.machTimebaseDenominator)
            intervals.append(ProcessInterval(
                process: process, elapsedNanoseconds: elapsed, cpuTimeNanoseconds: cpuTime,
                diskBytesRead: delta(process.diskBytesRead, old.diskBytesRead),
                timerWakeups: delta(process.timerWakeups, old.timerWakeups),
                networkBytesReceived: delta(process.networkBytesReceived, old.networkBytesReceived)
            ))
        }
        let exited = previous.processes.map(\.identity).filter { !currentIdentities.contains($0) }
        return ProcessSnapshotUpdate(snapshot: snapshot, intervals: intervals, started: started, exited: exited)
    }

    private func delta(_ current: UInt64, _ previous: UInt64) -> UInt64 { current >= previous ? current - previous : 0 }

    private func machTicksToNanoseconds(_ ticks: UInt64, numerator: UInt32, denominator: UInt32) -> UInt64 {
        guard denominator != 0 else { return 0 }
        let divisor = UInt64(denominator)
        let product = ticks.multipliedFullWidth(by: UInt64(numerator))
        return product.high < divisor ? divisor.dividingFullWidth(product).quotient : .max
    }
}
