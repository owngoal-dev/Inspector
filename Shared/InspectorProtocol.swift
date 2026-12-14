enum InspectorProtocol {
    static let version: UInt64 = 3
    static let serviceName = "wiki.qaq.inspector.service", clientEntitlement = "wiki.qaq.inspector.client"
    static let clientPaths = ["/Applications/Inspector.app/Inspector", "/usr/bin/inspector"]
    static let signalTicketByteCount = 32, maximumMessageDataByteCount = 2 * 1_024 * 1_024
}

enum InspectorOperation: UInt64, Sendable { case hello = 1, snapshot, prepareSignal, commitSignal, goodbye, processDetails }
enum InspectorReplyCode: Int64, Sendable { case success = 0, invalidRequest, busy, targetChanged, ticketExpired, operationFailed }
enum InspectorSignal: UInt64, Sendable { case terminate = 15, forceKill = 9 }

struct ProcessCollectorMask: OptionSet, Sendable {
    let rawValue: UInt64
    static let taskCounters = Self(rawValue: 1 << 0), fileDescriptors = Self(rawValue: 1 << 1), executablePaths = Self(rawValue: 1 << 2), commandLines = Self(rawValue: 1 << 3)
    static let ports = Self(rawValue: 1 << 4), sandbox = Self(rawValue: 1 << 5), network = Self(rawValue: 1 << 6), taskMetadata = Self(rawValue: 1 << 7)
    static let standard: Self = [.taskCounters], all = Self(rawValue: (1 << 8) - 1), supported = all
}

enum InspectorDataError: Error, Equatable, Sendable {
    case disconnected, alreadyActive, busy, invalidReply, rejected(InspectorReplyCode), transportFailure, malformedSnapshot
}

enum InspectorWireKey {
    static let version = "v", operation = "op", code = "code", payload = "payload", collectorMask = "mask"
    static let pid = "pid", processStartTime = "start", signal = "signal", signalTicket = "ticket", detailKind = "detail"
}
