import Foundation

extension ProcessDetailKind {
    var listSpec: (title: String, prompt: String, defaultSort: ProcessDetailSortOrder) {
        switch self {
        case .summary: (String(localized: "Overview"), String(localized: "Search"), .name)
        case .threads: (String(localized: "Threads"), String(localized: "Search by name or thread ID"), .cpu)
        case .files: (String(localized: "Open Files"), String(localized: "Search by path or descriptor"), .descriptor)
        case .ports: (String(localized: "Mach Ports"), String(localized: "Search by port name or rights"), .port)
        case .modules: (String(localized: "Loaded Modules"), String(localized: "Search by name or path"), .address)
        }
    }
}

enum ProcessDetailSortOrder: String {
    case cpu, priority, state, name, descriptor, fileKind, port, rights, references, address, size

    var label: String {
        switch self {
        case .cpu: String(localized: "CPU Usage")
        case .priority: String(localized: "Priority")
        case .state: String(localized: "State")
        case .name: String(localized: "Name")
        case .descriptor: String(localized: "File Descriptor")
        case .fileKind: String(localized: "Kind")
        case .port: String(localized: "Port Name")
        case .rights: String(localized: "Rights")
        case .references: String(localized: "References")
        case .address: String(localized: "Address")
        case .size: String(localized: "Size")
        }
    }

    var isAscending: Bool { ![Self.cpu, .priority, .references, .size].contains(self) }
}

struct DetailField {
    let label, value: String
    var isMonospaced = false
}

struct DetailRow {
    let id, title, exportLine: String
    let cells: [String]
    let fields: [DetailField]

    var inspectionText: String { ([title] + fields.map { "\($0.label): \($0.value)" }).joined(separator: "\n") }
}

enum ProcessDetailRecords {
    static func total(in detail: ProcessDetailSnapshot, kind: ProcessDetailKind) -> Int {
        switch kind {
        case .summary: 0
        case .threads: detail.threads.count
        case .files: detail.files.count
        case .ports: detail.ports.count
        case .modules: detail.modules.count
        }
    }

    static func exportText(title: String, process: String, rows: [DetailRow]) -> String {
        (["\(title) — \(process)", String(localized: "\(rows.count) in total"), ""] + rows.map(\.exportLine)).joined(separator: "\n")
    }

    static func rows(in detail: ProcessDetailSnapshot, kind: ProcessDetailKind, order: ProcessDetailSortOrder, query: String) -> [DetailRow] {
        let q = query.trimmingCharacters(in: .whitespaces), asc = order.isAscending
        func hex<I: UnsignedInteger>(_ v: I) -> String { InspectorFormat.hex(UInt64(v)) }
        func build<T>(_ items: [T], match: (T) -> [String], less: (T, T) -> Bool, make: (T) -> DetailRow) -> [DetailRow] {
            items
                .filter { q.isEmpty || match($0).contains { !$0.isEmpty && $0.localizedCaseInsensitiveContains(q) } }
                .sorted { asc ? less($0, $1) : less($1, $0) }
                .map(make)
        }
        let built: [DetailRow] = switch kind {
        case .summary: []
        case .threads:
            build(detail.threads, match: { [$0.name, hex($0.id), InspectorFormat.threadState($0.runState)] }, less: { l, r in
                switch order {
                case .name: cmpStr(l.name, r.name, l.id, r.id)
                case .state: cmp(l.runState, r.runState, l.id, r.id)
                case .priority: cmp(l.currentPriority, r.currentPriority, l.id, r.id)
                default: cmp(l.cpuUsage, r.cpuUsage, l.id, r.id)
                }
            }) { t in
                let hexID = hex(t.id), state = InspectorFormat.threadState(t.runState), cpu = String(format: "%.1f", Double(t.cpuUsage) / 10)
                return row("thread-\(t.id)", t.name.isEmpty ? String(localized: "Thread \(hexID)") : t.name,
                           cells: [t.name.isEmpty ? hexID : t.name, state, "\(t.currentPriority)", cpu],
                           export: join(hexID, t.name, state, "priority \(t.currentPriority)", "\(cpu)%"),
                           fields: [
                               field(String(localized: "Thread ID"), hexID, mono: true),
                               field(String(localized: "State"), state),
                               field(String(localized: "CPU Usage"), "\(cpu)%"),
                               field(String(localized: "Priority"), "\(t.currentPriority)"),
                               field(String(localized: "Base Priority"), "\(t.basePriority)"),
                               field(String(localized: "Maximum Priority"), "\(t.maximumPriority)"),
                               field(String(localized: "Scheduling Policy"), "\(t.policy)"),
                               field(String(localized: "Sleeping For"), "\(t.sleepTime)"),
                           ])
            }
        case .files:
            build(detail.files, match: { [String($0.descriptor), $0.path, $0.detail, $0.localAddress, $0.remoteAddress, InspectorFormat.fileKind($0.kind)] }, less: { l, r in
                switch order {
                case .fileKind: cmp(l.kind.rawValue, r.kind.rawValue, l.descriptor, r.descriptor)
                case .name: cmpStr(fileName(l), fileName(r), l.descriptor, r.descriptor)
                default: l.descriptor < r.descriptor
                }
            }) { f in
                let name = fileName(f), fileKind = InspectorFormat.fileKind(f.kind)
                return row("file-\(f.descriptor)", String(localized: "File Descriptor \(f.descriptor)"),
                           cells: [name.isEmpty ? f.detail : name, fileKind, "\(f.descriptor)"],
                           export: join("fd \(f.descriptor)", f.detail.isEmpty ? fileKind : f.detail, name),
                           fields: [
                               field(String(localized: "Kind"), fileKind),
                               field(String(localized: "Path"), f.path, mono: true),
                               field(String(localized: "Local Address"), f.localAddress, mono: true),
                               field(String(localized: "Remote Address"), f.remoteAddress, mono: true),
                               field(String(localized: "Detail"), f.detail),
                               field(String(localized: "Open Flags"), hex(f.openFlags), mono: true),
                               field(String(localized: "Status"), hex(f.status), mono: true),
                               field(String(localized: "Object"), f.object != 0 ? hex(f.object) : nil, mono: true),
                               field(String(localized: "Peer"), f.peer != 0 ? hex(f.peer) : nil, mono: true),
                           ])
            }
        case .ports:
            build(detail.ports, match: { [String($0.name), hex($0.name), InspectorFormat.portRights($0.rights)] }, less: { l, r in
                switch order {
                case .rights: cmp(l.rights, r.rights, l.name, r.name)
                case .references: cmp(l.userReferences, r.userReferences, l.name, r.name)
                default: l.name < r.name
                }
            }) { p in
                let hexName = hex(p.name), rights = InspectorFormat.portRights(p.rights)
                let members = p.setMembers.isEmpty ? nil : p.setMembers.map(hex).joined(separator: ", ")
                return row("port-\(p.name)", String(localized: "Port \(hexName)"),
                           cells: [hexName, rights, "\(p.userReferences)"],
                           export: join(hexName, rights, p.objectType != 0 ? "kobject \(p.objectType)" : nil, "refs \(p.userReferences)"),
                           fields: [
                               field(String(localized: "Rights"), rights),
                               field(String(localized: "References"), "\(p.userReferences)"),
                               field(String(localized: "Object"), hex(p.object), mono: true),
                               field(String(localized: "Kernel Object Type"), p.objectType != 0 ? "\(p.objectType)" : nil),
                               field(String(localized: "Port Set Members"), members, mono: true),
                           ])
            }
        case .modules:
            build(detail.modules, match: { [$0.path, $0.identifier, hex($0.address)] }, less: { l, r in
                switch order {
                case .name: cmpStr(moduleName(l), moduleName(r), l.address, r.address)
                case .size: cmp(l.size, r.size, l.address, r.address)
                case .references: cmp(l.referenceCount, r.referenceCount, l.address, r.address)
                default: l.address < r.address
                }
            }) { m in
                let name = moduleName(m), hexAddr = hex(m.address), sizeText = m.size > 0 ? InspectorFormat.memoryBytes(m.size) : nil
                return row("module-\(m.address)-\(m.path)", name,
                           cells: [name, String(m.address, radix: 16), m.size > 0 ? InspectorFormat.memoryColumn(m.size) : "—", "\(m.referenceCount)"],
                           export: join(name, hexAddr, sizeText, m.referenceCount > 0 ? "refs \(m.referenceCount)" : nil, m.path),
                           fields: [
                               field(String(localized: "Address"), hexAddr, mono: true),
                               field(String(localized: "Size"), sizeText.map { "\($0) (\(m.size) bytes)" }),
                               field(String(localized: "References"), "\(m.referenceCount)"),
                               field(String(localized: "Identifier"), m.identifier),
                               field(String(localized: "Path"), m.path, mono: true),
                           ])
            }
        }
        var seen = Set<String>()
        return built.filter { seen.insert($0.id).inserted }
    }

    private static func row(_ id: String, _ title: String, cells: [String], export: String, fields: [DetailField?]) -> DetailRow {
        DetailRow(id: id, title: title, exportLine: export, cells: cells, fields: fields.compactMap { $0 })
    }

    private static func fileName(_ f: FileDescriptorRecord) -> String {
        if !f.path.isEmpty { return f.path }
        if f.localAddress.isEmpty { return "" }
        return f.remoteAddress.isEmpty ? f.localAddress : "\(f.localAddress) → \(f.remoteAddress)"
    }

    private static func moduleName(_ m: ModuleRecord) -> String {
        let last = m.path.isEmpty ? "" : (m.path as NSString).lastPathComponent
        return !last.isEmpty ? last : (m.identifier.isEmpty ? InspectorFormat.hex(m.address) : m.identifier)
    }

    private static func cmp<V: Comparable, K: Comparable>(_ a: V, _ b: V, _ ka: K, _ kb: K) -> Bool { a != b ? a < b : ka < kb }

    private static func cmpStr<K: Comparable>(_ a: String, _ b: String, _ ka: K, _ kb: K) -> Bool {
        let r = a.localizedCaseInsensitiveCompare(b)
        return r == .orderedSame ? ka < kb : r == .orderedAscending
    }

    private static func field(_ label: String, _ value: String?, mono: Bool = false) -> DetailField? {
        value.flatMap { $0.isEmpty ? nil : DetailField(label: label, value: $0, isMonospaced: mono) }
    }

    private static func join(_ parts: String?...) -> String {
        parts.compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · ")
    }
}
