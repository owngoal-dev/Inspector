import UIKit

extension UIFont {
    enum InspectorDesign { case standard, monospacedDigit, monospaced }

    static func inspector(_ style: TextStyle, weight: Weight = .regular, design: InspectorDesign = .standard, compatibleWith traits: UITraitCollection? = nil) -> UIFont {
        let size = preferredFont(forTextStyle: style, compatibleWith: UITraitCollection(preferredContentSizeCategory: .large)).pointSize
        let base: UIFont = switch design {
        case .standard: .systemFont(ofSize: size, weight: weight)
        case .monospacedDigit: .monospacedDigitSystemFont(ofSize: size, weight: weight)
        case .monospaced: .monospacedSystemFont(ofSize: size, weight: weight)
        }
        let metrics = UIFontMetrics(forTextStyle: style)
        return traits.map { metrics.scaledFont(for: base, compatibleWith: $0) } ?? metrics.scaledFont(for: base)
    }
}

enum InspectorFormat {
    private static let memoryColumnFormats: [(ByteCountFormatter, String)] = [
        (ByteCountFormatter.Units.useBytes, "B"), (.useKB, "K"), (.useMB, "M"), (.useGB, "G"), (.useTB, "T"), (.usePB, "P"), (.useEB, "E"),
    ].map { unit, suffix in
        let f = ByteCountFormatter()
        f.countStyle = .memory
        f.allowedUnits = unit
        f.includesUnit = false
        f.allowsNonnumericFormatting = false
        return (f, suffix)
    }

    static func memoryBytes(_ value: UInt64) -> String { ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .memory) }
    static func dataBytes(_ value: UInt64) -> String { ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .file) }
    static func percent(_ fraction: Double) -> String { String(format: "%.1f%%", fraction * 100) }
    static func hex(_ value: UInt64) -> String { "0x" + String(value, radix: 16) }
    static func user(_ uid: UInt32) -> String { "\(userName(uid)) (\(uid))" }
    static func userName(_ uid: UInt32) -> String { UserAccountResolver.shared.name(for: uid_t(uid)) ?? "UID \(uid)" }

    static func memoryColumn(_ value: UInt64) -> String {
        let bytes = Int64(clamping: value)
        var scaled = Double(bytes), index = 0
        while scaled >= 1000, index < memoryColumnFormats.count - 1 {
            scaled /= 1024
            index += 1
        }
        return memoryColumnFormats[index].0.string(fromByteCount: bytes) + memoryColumnFormats[index].1
    }

    static func cpuTime(_ ticks: UInt64, numerator: UInt32, denominator: UInt32) -> String {
        guard denominator != 0, numerator != 0 else { return "—" }
        let seconds = Double(ticks) * Double(numerator) / Double(denominator) / 1_000_000_000
        if seconds < 60 { return String(format: "%.1f s", seconds) }
        let total = Int(seconds), (h, m, s) = (total / 3_600, (total % 3_600) / 60, total % 60)
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    static func duration(_ nanoseconds: UInt64) -> String {
        let total = Int(nanoseconds / 1_000_000_000), (d, h, m) = (total / 86_400, (total % 86_400) / 3_600, (total % 3_600) / 60)
        return d > 0 ? String(localized: "\(d)d \(h)h") : h > 0 ? String(localized: "\(h)h \(m)m") : String(localized: "\(m)m")
    }

    static func sandbox(_ status: ProcessSandboxStatus) -> String {
        switch status {
        case .unavailable: String(localized: "Unknown")
        case .unrestricted: String(localized: "No")
        case .sandboxed: String(localized: "Yes")
        }
    }

    static func threadState(_ runState: Int32) -> String {
        [1: String(localized: "Running"), 2: String(localized: "Stopped"), 3: String(localized: "Waiting"), 4: String(localized: "Uninterruptible"), 5: String(localized: "Halted")][runState]
            ?? String(localized: "State \(Int(runState))")
    }

    static func fileKind(_ kind: FileDescriptorKind) -> String {
        switch kind {
        case .vnode: String(localized: "File")
        case .socket: String(localized: "Socket")
        case .kqueue: String(localized: "Kqueue")
        case .pipe: String(localized: "Pipe")
        }
    }

    static func portRights(_ rights: UInt32) -> String {
        let names = [(0x10000 as UInt32, "send"), (0x20000, "receive"), (0x40000, "send-once"), (0x80000, "port-set"), (0x100000, "dead")]
            .compactMap { rights & $0.0 != 0 ? $0.1 : nil }
        return names.isEmpty ? hex(UInt64(rights)) : names.joined(separator: ", ")
    }

    static var appVersion: String {
        let info = Bundle.main.infoDictionary
        return "\(info?["CFBundleShortVersionString"] as? String ?? "0") (\(info?["CFBundleVersion"] as? String ?? "0"))"
    }
}

enum InspectorErrorText {
    static func describe(_ error: Error) -> String {
        guard let error = error as? InspectorDataError else { return String(localized: "Something unexpected went wrong.") }
        return switch error {
        case .disconnected: String(localized: "Lost the connection to the inspector service.")
        case .alreadyActive: String(localized: "This session is already running.")
        case .busy: String(localized: "Another request is still finishing.")
        case .invalidReply: String(localized: "The inspector service sent an unexpected reply.")
        case .transportFailure: String(localized: "Couldn’t reach the inspector service.")
        case .malformedSnapshot: String(localized: "The process data couldn’t be read.")
        case .rejected(.success): String(localized: "Done.")
        case .rejected(.invalidRequest): String(localized: "The inspector service turned down this request.")
        case .rejected(.busy): String(localized: "The inspector service is busy right now.")
        case .rejected(.targetChanged): String(localized: "This process has ended or changed.")
        case .rejected(.ticketExpired): String(localized: "That took too long. Please try again.")
        case .rejected(.operationFailed): String(localized: "The inspector service couldn’t complete this.")
        }
    }
}
