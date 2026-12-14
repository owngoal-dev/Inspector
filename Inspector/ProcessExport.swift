import Foundation

enum ProcessExport {
    private struct Document: Codable {
        struct SectionStatus: Codable {
            var status: String
            var errorCode: Int32 = 0
            var failure: String?
        }

        var formatVersion = 1, exportedAt = Date()
        var pid: Int32, startTime: UInt64
        var process: ProcessRecord?, bundle: BundleMetadata?
        var threads: [ThreadRecord] = [], files: [FileDescriptorRecord] = []
        var ports: [MachPortRecord] = [], modules: [ModuleRecord] = []
        var collectors: [String: SectionStatus] = [:]
    }

    private static var exportsDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("Exports", isDirectory: true)
    }

    @MainActor
    static func export(for identity: ProcessIdentity, named name: String, using model: ProcessListModel) async throws -> URL {
        var doc = Document(pid: identity.pid, startTime: identity.startTime)
        for kind in ProcessDetailKind.allCases {
            let key = String(describing: kind)
            do {
                let s = try await model.details(kind, for: identity)
                doc.collectors[key] = .init(status: s.status.rawValue, errorCode: s.errorCode)
                switch kind {
                case .summary: (doc.process, doc.bundle) = (s.process, s.bundle)
                case .threads: doc.threads = s.threads
                case .files: doc.files = s.files
                case .ports: doc.ports = s.ports
                case .modules: doc.modules = s.modules
                }
            } catch {
                doc.collectors[key] = .init(status: "failed", failure: InspectorErrorText.describe(error))
            }
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        let dir = exportsDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let safe = String(name.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "-" })
        let url = dir.appendingPathComponent("\(safe.isEmpty ? "process" : safe).plist")
        try encoder.encode(doc).write(to: url, options: .atomic)
        return url
    }

    static func removeExports() { try? FileManager.default.removeItem(at: exportsDirectory) }
}
