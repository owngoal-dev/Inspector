import ArgumentParser
import Darwin
import Foundation

@_silgen_name("proc_pidpath")
private func inspectorCLIProcessPath(_ pid: Int32, _ buffer: UnsafeMutableRawPointer, _ size: UInt32) -> Int32

@main
struct InspectorCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "inspector", abstract: "Inspect processes through inspectord.",
        subcommands: [SelfTestCommand.self, ListProcesses.self, InspectProcess.self, ProcessDetails.self, WatchProcesses.self, SignalProcess.self, SignalTestChild.self]
    )
}

struct SelfTestCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "self-test", abstract: "Validate the XPC process data path.")
    @Flag(name: .customLong("signal"), help: "Also SIGTERM an owned test child.") var testsSignal = false

    func run() async throws {
        try await withSession { session in
            let first = try await session.sample(collectors: .all)
            guard first.started.count == first.snapshot.processes.count,
                  let own = first.snapshot.processes.first(where: { $0.pid == getpid() }) else { throw CommandFailure("first snapshot") }
            let required: ProcessAvailability = [.bsd, .task, .fileDescriptors, .executablePath, .commandLine, .ports, .sandbox, .network, .taskMetadata]
            guard own.availability.contains(required) else {
                throw CommandFailure("collector availability 0x\(String(own.availability.rawValue, radix: 16)); network \(first.snapshot.system.networkStatus.rawValue) (\(first.snapshot.system.networkErrorCode))")
            }
            guard own.startTime > 0, !own.name.isEmpty, !own.executablePath.isEmpty else { throw CommandFailure("own process fields") }

            try await Task.sleep(nanoseconds: 200_000_000)
            let second = try await session.sample(collectors: .all)
            guard second.snapshot.generation > first.snapshot.generation,
                  second.intervals.contains(where: { $0.process.identity == own.identity && $0.elapsedNanoseconds > 0 }),
                  second.snapshot.processes.contains(where: { $0.networkBytesReceived > 0 || $0.networkBytesSent > 0 }) else {
                throw CommandFailure("snapshot delta or network counters")
            }

            var detailLines = [String]()
            for kind in ProcessDetailKind.allCases {
                let r = try await session.details(kind, for: own.identity)
                guard r.status == .available || r.status == .partial else { throw CommandFailure("\(kind) endpoint: \(r.status.rawValue) (\(r.errorCode))") }
                let (count, failure): (Int, String) = switch kind {
                case .summary: (r.process?.identity == own.identity ? 1 : 0, "summary identity")
                case .threads: (r.threads.count, "thread records")
                case .files: (r.files.count, "file records")
                case .ports: (r.ports.count, "port records")
                case .modules: (r.modules.count, "module records")
                }
                guard count > 0 else { throw CommandFailure(failure) }
                detailLines.append("PASS \(kind) endpoint: \(r.status.rawValue), \(count) records")
            }
            if testsSignal {
                for signal: InspectorSignal in [.terminate, .forceKill] { try await Self.signalSelfTest(session, signal: signal) }
            }
            print("PASS xpc authentication and connection lifecycle")
            print("PASS \(second.snapshot.processes.count) process records and interval deltas")
            print("PASS system, process, command line, task, FD, port, sandbox, and network fields")
            for line in detailLines { print(line) }
            if testsSignal { print("PASS two-phase SIGTERM and SIGKILL against owned test children") }
        }
    }

    private static func signalSelfTest(_ session: ProcessDataSession, signal: InspectorSignal) async throws {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard buffer.withUnsafeMutableBytes({ inspectorCLIProcessPath(getpid(), $0.baseAddress!, UInt32($0.count)) }) > 0 else { throw CommandFailure("proc_pidpath") }
        var args = [strdup(String(cString: buffer)), strdup("_signal-test-child"), nil]
        defer { args.forEach { free($0) } }
        var child: pid_t = 0
        guard let execPath = args[0], args.withUnsafeMutableBufferPointer({ posix_spawn(&child, execPath, nil, nil, $0.baseAddress!, environ) }) == 0, child > 1 else {
            throw CommandFailure("posix_spawn")
        }
        var reaped = false, status: Int32 = 0
        defer {
            if !reaped {
                kill(child, SIGKILL)
                waitpid(child, &status, 0)
            }
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        let process = try await findProcess(child, in: session, collectors: .all, notFound: "test child sampling")
        try await sendSignal(signal, to: process.identity, session: session)
        for _ in 0..<40 {
            if !reaped, waitpid(child, &status, WNOHANG) == child { reaped = true }
            try await Task.sleep(nanoseconds: 50_000_000)
            if reaped, !(try await session.sample().snapshot.processes).contains(where: { $0.identity == process.identity }) { return }
        }
        throw CommandFailure("test child termination")
    }
}

struct ListProcesses: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "list", abstract: "List sampled processes.")
    func run() async throws {
        try await withSession { session in
            let processes = try await session.sample().snapshot.processes.sorted { $0.pid < $1.pid }
            print("PID\tPPID\tUID\tTHREADS\tRSS\tNAME")
            for p in processes { print("\(p.pid)\t\(p.parentPID)\t\(p.userID)\t\(p.threadCount)\t\(p.residentSize)\t\(p.name)") }
        }
    }
}

struct InspectProcess: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "inspect", abstract: "Print every process-list field as JSON.")
    @Argument(help: "Nonnegative process identifier.") var pid: Int32
    func run() async throws {
        guard pid >= 0 else { throw ValidationError("PID must be nonnegative.") }
        try await withSession { try printJSON(try await findProcess(pid, in: $0, collectors: .all)) }
    }
}

struct ProcessDetails: AsyncParsableCommand {
    enum Kind: String, ExpressibleByArgument { case all, summary, threads, files, ports, modules }
    static let configuration = CommandConfiguration(commandName: "details", abstract: "Print Summary, Threads, Files, Ports, or Modules as JSON.")
    @Argument(help: "Nonnegative process identifier.") var pid: Int32
    @Argument(help: "Detail kind: all, summary, threads, files, ports, or modules.") var kind: Kind = .all

    func run() async throws {
        guard pid >= 0 else { throw ValidationError("PID must be nonnegative.") }
        try await withSession { session in
            let identity = try await findProcess(pid, in: session).identity
            let kinds = kind == .all ? ProcessDetailKind.allCases : ProcessDetailKind.allCases.filter { "\($0)" == kind.rawValue }
            var results = [ProcessDetailSnapshot]()
            for value in kinds { results.append(try await session.details(value, for: identity)) }
            try printJSON(["results": results])
        }
    }
}

struct WatchProcesses: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "watch", abstract: "Print the top 15 processes by interval CPU.")
    @Option(help: "Number of samples (1...3600).") var count = 10
    @Option(name: .customLong("interval-ms"), help: "Interval in milliseconds (100...30000).") var intervalMilliseconds = 1_000

    func run() async throws {
        guard (1...3_600).contains(count) else { throw ValidationError("Count must be between 1 and 3600.") }
        guard (100...30_000).contains(intervalMilliseconds) else { throw ValidationError("Interval must be between 100 and 30000 milliseconds.") }
        try await withSession { session in
            _ = try await session.sample()
            for sample in 1...count {
                try await Task.sleep(nanoseconds: UInt64(intervalMilliseconds) * 1_000_000)
                let update = try await session.sample()
                print("sample \(sample): \(update.snapshot.processes.count) processes, +\(update.started.count)/-\(update.exited.count)\n   PID     CPU%          RSS    FOOTPRINT NAME")
                for item in update.intervals.sorted(by: { $0.cpuCoreFraction > $1.cpuCoreFraction }).prefix(15) {
                    print(String(format: "%6d %7.2f%% %12llu %12llu %@", item.process.pid, item.cpuCoreFraction * 100, item.process.residentSize, item.process.physicalFootprint, item.process.name))
                }
            }
        }
    }
}

struct SignalProcess: AsyncParsableCommand {
    enum Name: String, ExpressibleByArgument { case term, kill }
    static let configuration = CommandConfiguration(commandName: "signal", abstract: "Send a two-phase confirmed signal.")
    @Argument(help: "Process identifier greater than 1.") var pid: Int32
    @Argument(help: "Signal name: term or kill.") var signal: Name
    @Flag(help: "Confirm the signal operation.") var yes = false

    func run() async throws {
        guard pid > 1 else { throw ValidationError("PID must be greater than 1.") }
        guard yes else { throw ValidationError("Pass --yes to confirm the signal operation.") }
        try await withSession { session in
            let process = try await findProcess(pid, in: session, collectors: .all)
            try await sendSignal(signal == .term ? .terminate : .forceKill, to: process.identity, session: session)
            print("sent \(signal == .term ? "SIGTERM" : "SIGKILL") to \(pid) (\(process.name))")
        }
    }
}

struct SignalTestChild: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "_signal-test-child", shouldDisplay: false)
    func run() throws {
        var signals = sigset_t()
        sigemptyset(&signals)
        sigaddset(&signals, SIGTERM)
        pthread_sigmask(SIG_UNBLOCK, &signals, nil)
        signal(SIGTERM) { _ in _exit(EXIT_SUCCESS) }
        while true { pause() }
    }
}

private func withSession(_ body: (ProcessDataSession) async throws -> Void) async throws {
    let session = ProcessDataSession()
    try await session.activate()
    var caught: Error?
    do { try await body(session) } catch { caught = error }
    await session.deactivate()
    if let caught { throw caught }
}

private func findProcess(_ pid: Int32, in session: ProcessDataSession, collectors: ProcessCollectorMask = .standard, notFound: String? = nil) async throws -> ProcessRecord {
    if let process = try await session.sample(collectors: collectors).snapshot.processes.first(where: { $0.pid == pid }) { return process }
    throw CommandFailure(notFound ?? "process \(pid) was not found")
}

private func sendSignal(_ signal: InspectorSignal, to identity: ProcessIdentity, session: ProcessDataSession) async throws {
    try await session.commitSignal(ticket: try await session.prepareSignal(signal, for: identity))
}

private func printJSON<T: Encodable>(_ value: T) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    print(String(decoding: try encoder.encode(value), as: UTF8.self))
}

struct CommandFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
