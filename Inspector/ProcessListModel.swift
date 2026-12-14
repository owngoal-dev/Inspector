import Combine
import Foundation

struct ProcessRow: Identifiable, Equatable {
    let record: ProcessRecord
    let cpuFraction: Double

    var id: ProcessIdentity { record.identity }
    var displayName: String { record.name.isEmpty ? "pid \(record.pid)" : record.name }
    var isApp: Bool { ApplicationIconProvider.hostApplicationPath(for: record.executablePath) != nil }
}

enum ProcessSortOrder: String, CaseIterable {
    case cpu = "CPU", memory = "Memory", threads = "Threads", pid = "PID", name = "Name", user = "User"

    var label: String {
        switch self {
        case .cpu: String(localized: "CPU Usage")
        case .memory: String(localized: "Memory Used")
        case .threads: String(localized: "Threads")
        case .pid: String(localized: "PID")
        case .name: String(localized: "Name")
        case .user: String(localized: "User")
        }
    }

    func areInOrder(_ lhs: ProcessRow, _ rhs: ProcessRow) -> Bool {
        switch self {
        case .cpu where lhs.cpuFraction != rhs.cpuFraction: return lhs.cpuFraction > rhs.cpuFraction
        case .cpu where lhs.record.physicalFootprint != rhs.record.physicalFootprint,
             .memory where lhs.record.physicalFootprint != rhs.record.physicalFootprint:
            return lhs.record.physicalFootprint > rhs.record.physicalFootprint
        case .threads where lhs.record.threadCount != rhs.record.threadCount:
            return lhs.record.threadCount > rhs.record.threadCount
        case .name, .user:
            let a = self == .user ? InspectorFormat.userName(lhs.record.userID) : lhs.record.name
            let b = self == .user ? InspectorFormat.userName(rhs.record.userID) : rhs.record.name
            let cmp = a.localizedCaseInsensitiveCompare(b)
            return cmp == .orderedSame ? lhs.record.pid < rhs.record.pid : cmp == .orderedAscending
        default: return lhs.record.pid < rhs.record.pid
        }
    }
}

enum ProcessScopeFilter: String, CaseIterable {
    case all, root, mobile, apps

    var label: String {
        switch self {
        case .all: String(localized: "Everything")
        case .root: String(localized: "System (root)")
        case .mobile: String(localized: "User (mobile)")
        case .apps: String(localized: "Apps")
        }
    }

    func matches(_ row: ProcessRow) -> Bool {
        switch self {
        case .all: true
        case .root: UserAccountResolver.shared.id(for: "root") == row.record.userID
        case .mobile: UserAccountResolver.shared.id(for: "mobile") == row.record.userID
        case .apps: row.isApp
        }
    }
}

enum ProcessRefreshInterval: Int, CaseIterable {
    case oneSecond = 1, twoSeconds = 2, fiveSeconds = 5, tenSeconds = 10

    var seconds: TimeInterval { TimeInterval(rawValue) }
    var label: String { String(localized: "\(rawValue) seconds") }
}

private struct PreparedSample: Sendable {
    let rows, visibleRows: [ProcessRow]
    let rowsByIdentity: [ProcessIdentity: ProcessRow]
    let totalCPUFraction: Double
    let snapshot: ProcessSnapshot

    static func sample(from session: ProcessDataSession, scope: ProcessScopeFilter, order: ProcessSortOrder, query: String) async throws -> Self {
        let update = try await session.sample(collectors: [.taskCounters, .executablePaths])
        let cpu = Dictionary(update.intervals.map { ($0.process.identity, $0.cpuCoreFraction) }, uniquingKeysWith: { a, _ in a })
        let rows = update.snapshot.processes.map { ProcessRow(record: $0, cpuFraction: cpu[$0.identity] ?? 0) }
        return Self(
            rows: rows,
            visibleRows: ProcessListModel.visibleRows(in: rows, scope: scope, order: order, query: query),
            rowsByIdentity: Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }),
            totalCPUFraction: update.intervals.reduce(0) { $0 + $1.cpuCoreFraction },
            snapshot: update.snapshot
        )
    }
}

@MainActor
final class ProcessListModel {
    enum Phase: Equatable { case idle, connecting, active, failed(String) }

    let changes = PassthroughSubject<Void, Never>()
    private(set) var phase: Phase = .idle { didSet { changes.send() } }
    private(set) var rows: [ProcessRow] = [], visibleRows: [ProcessRow] = []
    private(set) var totalCPUFraction: Double = 0
    var system: SystemRecord { snapshot?.system ?? SystemRecord() }
    var uptimeNanoseconds: UInt64 { snapshot?.sampleUptimeNanoseconds ?? 0 }
    var machTimebaseNumerator: UInt32 { snapshot?.machTimebaseNumerator ?? 1 }
    var machTimebaseDenominator: UInt32 { snapshot?.machTimebaseDenominator ?? 1 }

    var sortOrder: ProcessSortOrder { didSet { updatePref(sortOrder, oldValue, "processList.sortOrder") } }
    var scopeFilter: ProcessScopeFilter { didSet { updatePref(scopeFilter, oldValue, "processList.scopeFilter") } }
    var refreshInterval: ProcessRefreshInterval {
        didSet {
            guard refreshInterval != oldValue else { return }
            defaults.set(refreshInterval.rawValue, forKey: "processList.refreshInterval")
            changes.send()
            sleepTask?.cancel()
        }
    }
    var searchText = "" { didSet { if searchText != oldValue { rebuildVisibleRows() } } }
    var isPaused = false {
        didSet {
            guard isPaused != oldValue else { return }
            changes.send()
            if isPaused { samplingTask?.cancel() } else { ensureSampling() }
        }
    }

    private let defaults: UserDefaults
    private let session = ProcessDataSession()
    private var snapshot: ProcessSnapshot?
    private var rowsByIdentity: [ProcessIdentity: ProcessRow] = [:]
    private var shouldRun = false
    private var samplingTask, sleepTask: Task<Void, Never>?
    private var operationChain: Task<Void, Never> = Task {}

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        sortOrder = defaults.string(forKey: "processList.sortOrder").flatMap(ProcessSortOrder.init(rawValue:)) ?? .cpu
        scopeFilter = defaults.string(forKey: "processList.scopeFilter").flatMap(ProcessScopeFilter.init(rawValue:)) ?? .all
        refreshInterval = ProcessRefreshInterval(rawValue: defaults.integer(forKey: "processList.refreshInterval")) ?? .fiveSeconds
    }

    func row(for identity: ProcessIdentity) -> ProcessRow? { rowsByIdentity[identity] }

    func start() {
        shouldRun = true
        ensureSampling()
    }

    func stop() {
        shouldRun = false
        samplingTask?.cancel()
    }

    func details(_ kind: ProcessDetailKind, for identity: ProcessIdentity) async throws -> ProcessDetailSnapshot {
        try await withSession { try await $0.details(kind, for: identity) }
    }

    func sendSignal(_ signal: InspectorSignal, to identity: ProcessIdentity) async throws {
        let (scope, order, query) = (scopeFilter, sortOrder, searchText)
        let prepared = try await withSession { session -> PreparedSample? in
            try await session.commitSignal(ticket: try await session.prepareSignal(signal, for: identity))
            return try? await PreparedSample.sample(from: session, scope: scope, order: order, query: query)
        }
        if let prepared { apply(prepared) }
    }

    private func updatePref<T: RawRepresentable & Equatable>(_ value: T, _ old: T, _ key: String) {
        guard value != old else { return }
        defaults.set(value.rawValue, forKey: key)
        rebuildVisibleRows()
    }

    private func withSession<T: Sendable>(_ body: @escaping @Sendable (ProcessDataSession) async throws -> T) async throws -> T {
        let close = !shouldRun || isPaused
        return try await enqueue { [session] in
            try await session.activateIfNeeded()
            do {
                let value = try await body(session)
                if close { await session.deactivate() }
                return value
            } catch {
                if close { await session.deactivate() }
                throw error
            }
        }
    }

    private func ensureSampling() {
        guard shouldRun, !isPaused, samplingTask == nil else { return }
        samplingTask = Task(priority: .utility) { await runSampling() }
    }

    private func runSampling() async {
        phase = .connecting
        do {
            try await enqueue { [session] in try await session.activate() }
            phase = .active
            var isFirst = true
            while !Task.isCancelled {
                let (scope, order, query) = (scopeFilter, sortOrder, searchText)
                let prepared = try await enqueue { [session] in
                    try await PreparedSample.sample(from: session, scope: scope, order: order, query: query)
                }
                guard !Task.isCancelled else { break }
                apply(prepared)
                await wait(seconds: isFirst ? 1 : refreshInterval.seconds)
                isFirst = false
            }
        } catch {
            if !Task.isCancelled {
                shouldRun = false
                (rows, rowsByIdentity, visibleRows, totalCPUFraction) = ([], [:], [], 0)
                phase = .failed(InspectorErrorText.describe(error))
            }
        }
        try? await enqueue { [session] in await session.deactivate() }
        if phase == .active || phase == .connecting { phase = .idle }
        samplingTask = nil
        ensureSampling()
    }

    private func wait(seconds: TimeInterval) async {
        let sleep = Task { _ = try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
        sleepTask = sleep
        await withTaskCancellationHandler { await sleep.value } onCancel: { sleep.cancel() }
        if sleepTask == sleep { sleepTask = nil }
    }

    private func apply(_ prepared: PreparedSample) {
        (rows, rowsByIdentity, visibleRows, totalCPUFraction, snapshot) = (
            prepared.rows, prepared.rowsByIdentity, prepared.visibleRows, prepared.totalCPUFraction, prepared.snapshot
        )
        changes.send()
    }

    private func rebuildVisibleRows() {
        visibleRows = Self.visibleRows(in: rows, scope: scopeFilter, order: sortOrder, query: searchText)
        changes.send()
    }

    nonisolated static func visibleRows(in rows: [ProcessRow], scope: ProcessScopeFilter, order: ProcessSortOrder, query: String) -> [ProcessRow] {
        let query = query.trimmingCharacters(in: .whitespaces), pidQuery = Int32(query)
        return rows.filter {
            scope.matches($0) && (query.isEmpty || $0.record.name.localizedCaseInsensitiveContains(query) || $0.record.pid == pidQuery)
        }.sorted(by: order.areInOrder)
    }

    private func enqueue<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) async throws -> T {
        let previous = operationChain
        let task = Task { () throws -> T in
            await previous.value
            return try await body()
        }
        operationChain = Task { _ = try? await task.value }
        return try await task.value
    }
}
