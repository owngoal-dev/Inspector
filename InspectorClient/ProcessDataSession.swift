import Dispatch
import Foundation
import XPC

@_silgen_name("xpc_connection_create_mach_service")
private func inspectorCreateMachServiceConnection(_ name: UnsafePointer<CChar>, _ queue: DispatchQueue?, _ flags: UInt64) -> xpc_connection_t?

actor ProcessDataSession {
    private let queue = DispatchQueue(label: "wiki.qaq.inspector.client.xpc", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private var connection: xpc_connection_t?
    private var isActive = false, requestInFlight = false
    private var generation: UInt64 = 0, requestSerial: UInt64 = 0
    private var reducer = ProcessSnapshotReducer()
    #if targetEnvironment(simulator)
    private var simulator = SimulatorProcessSource()
    #endif

    func activate() async throws {
        reducer.reset()
        try await connect()
    }

    func activateIfNeeded() async throws {
        if connection == nil { try await connect() }
    }

    func sample(collectors: ProcessCollectorMask = .standard) async throws -> ProcessSnapshotUpdate {
        #if targetEnvironment(simulator)
        return reducer.consume(simulator.snapshot())
        #else
        guard collectors.subtracting(.supported).isEmpty else { throw InspectorDataError.invalidReply }
        let snapshot: ProcessSnapshot = try await fetchPayload(.snapshot, uint64: (InspectorWireKey.collectorMask, collectors.rawValue))
        return reducer.consume(snapshot)
        #endif
    }

    func details(_ kind: ProcessDetailKind, for identity: ProcessIdentity) async throws -> ProcessDetailSnapshot {
        #if targetEnvironment(simulator)
        return simulator.details(kind, for: identity)
        #else
        let details: ProcessDetailSnapshot = try await fetchPayload(.processDetails, identity: identity, uint64: (InspectorWireKey.detailKind, kind.rawValue))
        guard details.identity == identity, details.kind == kind else { throw InspectorDataError.invalidReply }
        return details
        #endif
    }

    func prepareSignal(_ signal: InspectorSignal, for identity: ProcessIdentity) async throws -> Data {
        guard let ticket = try await send(.prepareSignal, identity: identity, uint64: (InspectorWireKey.signal, signal.rawValue), replyKey: InspectorWireKey.signalTicket),
              ticket.count == InspectorProtocol.signalTicketByteCount else { throw InspectorDataError.invalidReply }
        return ticket
    }

    func commitSignal(ticket: Data) async throws {
        guard ticket.count == InspectorProtocol.signalTicketByteCount else { throw InspectorDataError.invalidReply }
        try await send(.commitSignal, data: (InspectorWireKey.signalTicket, ticket))
    }

    func deactivate() async {
        if !requestInFlight, isActive { _ = try? await send(.goodbye) }
        disconnect(generation: generation)
        reducer.reset()
    }

    private func connect() async throws {
        #if !targetEnvironment(simulator)
        guard connection == nil else { throw InspectorDataError.alreadyActive }
        guard let connection = InspectorProtocol.serviceName.withCString({ inspectorCreateMachServiceConnection($0, queue, 0) }) else {
            throw InspectorDataError.transportFailure
        }
        generation &+= 1
        let currentGeneration = generation
        self.connection = connection
        xpc_connection_set_event_handler(connection) { [weak self] event in
            guard xpc_get_type(event) == InspectorXPC.typeError else { return }
            Task { await self?.disconnect(generation: currentGeneration) }
        }
        xpc_connection_activate(connection)
        do {
            try await send(.hello)
            isActive = true
        } catch {
            disconnect(generation: currentGeneration)
            throw error
        }
        #endif
    }

    private func fetchPayload<T: Decodable>(_ operation: InspectorOperation, identity: ProcessIdentity? = nil, uint64: (String, UInt64)? = nil) async throws -> T {
        guard let data = try await send(operation, identity: identity, uint64: uint64, replyKey: InspectorWireKey.payload) else {
            throw InspectorDataError.invalidReply
        }
        do { return try autoreleasepool { try SnapshotWireCodec.decode(data, as: T.self) } }
        catch { throw InspectorDataError.malformedSnapshot }
    }

    @discardableResult
    private func send(_ operation: InspectorOperation, identity: ProcessIdentity? = nil, uint64: (String, UInt64)? = nil, data: (String, Data)? = nil, replyKey: String? = nil) async throws -> Data? {
        guard !requestInFlight else { throw InspectorDataError.busy }
        guard let connection, isActive || operation == .hello else { throw InspectorDataError.disconnected }
        requestInFlight = true
        requestSerial &+= 1
        let serial = requestSerial, requestGeneration = generation
        return try await withCheckedThrowingContinuation { continuation in
            autoreleasepool {
                let message = xpc_dictionary_create(nil, nil, 0)
                xpc_dictionary_set_uint64(message, InspectorWireKey.version, InspectorProtocol.version)
                xpc_dictionary_set_uint64(message, InspectorWireKey.operation, operation.rawValue)
                if let identity {
                    xpc_dictionary_set_int64(message, InspectorWireKey.pid, Int64(identity.pid))
                    xpc_dictionary_set_uint64(message, InspectorWireKey.processStartTime, identity.startTime)
                }
                if let uint64 { xpc_dictionary_set_uint64(message, uint64.0, uint64.1) }
                if let data { data.1.withUnsafeBytes { if let b = $0.baseAddress { xpc_dictionary_set_data(message, data.0, b, $0.count) } } }
                queue.asyncAfter(deadline: .now() + .seconds(30)) { [weak self] in Task { await self?.expire(serial) } }
                xpc_connection_send_message_with_reply(connection, message, queue) { object in
                    let result = autoreleasepool { Self.parseReply(object, key: replyKey) }
                    Task { await self.finish(result, generation: requestGeneration, continuation: continuation) }
                }
            }
        }
    }

    private func finish(_ result: Result<Data?, Error>, generation requestGeneration: UInt64, continuation: CheckedContinuation<Data?, Error>) {
        guard requestGeneration == generation else { return continuation.resume(throwing: InspectorDataError.disconnected) }
        requestInFlight = false
        continuation.resume(with: result)
    }

    private func expire(_ serial: UInt64) {
        if requestInFlight, serial == requestSerial, let connection { xpc_connection_cancel(connection) }
    }

    private func disconnect(generation expected: UInt64) {
        guard expected == generation else { return }
        if let connection { xpc_connection_cancel(connection) }
        (connection, isActive, requestInFlight) = (nil, false, false)
        generation &+= 1
    }

    private static func parseReply(_ object: xpc_object_t, key: String?) -> Result<Data?, Error> {
        guard xpc_get_type(object) == InspectorXPC.typeDictionary,
              xpc_dictionary_get_uint64(object, InspectorWireKey.version) == InspectorProtocol.version,
              let code = InspectorReplyCode(rawValue: xpc_dictionary_get_int64(object, InspectorWireKey.code)) else {
            return .failure(InspectorDataError.transportFailure)
        }
        guard code == .success else { return .failure(InspectorDataError.rejected(code)) }
        guard let key else { return .success(nil) }
        var count = 0
        guard let bytes = xpc_dictionary_get_data(object, key, &count),
              count <= InspectorProtocol.maximumMessageDataByteCount else { return .success(nil) }
        return .success(Data(bytes: bytes, count: count))
    }
}
