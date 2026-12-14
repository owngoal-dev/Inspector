import Darwin
import Dispatch
import Foundation
import XPC

final class PeerSession {
    private weak var server: DaemonServer?
    private let networkSampler = NetworkSampler()
    private let clientPID: Int32
    private var connection: xpc_connection_t?
    private var pendingSignal: (ticket: Data, target: ProcessIdentity, signal: InspectorSignal, deadline: UInt64)?
    private var handshakeComplete = false, snapshotInFlight = false, active = true
    private var snapshotGeneration: UInt64 = 0

    init(connection: xpc_connection_t, clientPID: Int32, server: DaemonServer) {
        self.connection = connection
        self.clientPID = clientPID
        self.server = server
    }

    func activate() {
        guard let connection else { return }
        xpc_connection_set_event_handler(connection) { [weak self] event in autoreleasepool { self?.handle(event) } }
        xpc_connection_activate(connection)
    }

    private func handle(_ request: xpc_object_t) {
        guard active, xpc_get_type(request) == InspectorXPC.typeDictionary,
              let reply = xpc_dictionary_create_reply(request) else { return invalidate() }
        xpc_dictionary_set_uint64(reply, InspectorWireKey.version, InspectorProtocol.version)
        guard xpc_dictionary_get_uint64(request, InspectorWireKey.version) == InspectorProtocol.version,
              let operation = InspectorOperation(rawValue: xpc_dictionary_get_uint64(request, InspectorWireKey.operation)) else {
            return send(reply, .invalidRequest)
        }
        guard handshakeComplete || operation == .hello else { return send(reply, .invalidRequest) }
        if operation != .hello, snapshotInFlight { return send(reply, .busy) }

        switch operation {
        case .hello:
            guard !handshakeComplete else { return send(reply, .invalidRequest) }
            handshakeComplete = true
            send(reply, .success)
        case .snapshot: beginSnapshot(request, reply)
        case .prepareSignal: prepareSignal(request, reply)
        case .commitSignal: commitSignal(request, reply)
        case .processDetails: beginDetails(request, reply)
        case .goodbye:
            send(reply, .success)
            server?.controlQueue.async { [weak self] in self?.invalidate() }
        }
    }

    private func beginSnapshot(_ request: xpc_object_t, _ reply: xpc_object_t) {
        let collectors = ProcessCollectorMask(rawValue: xpc_dictionary_get_uint64(request, InspectorWireKey.collectorMask))
        guard collectors.subtracting(.supported).isEmpty else { return send(reply, .invalidRequest) }
        snapshotGeneration &+= 1
        let generation = snapshotGeneration
        runSampling(reply) { session, server in
            let wantNetwork = collectors.contains(.network)
            let network = wantNetwork ? session.networkSampler.sample() : nil
            guard var snapshot = server.sampler.snapshot(collectors: collectors, generation: generation, network: network) else { return nil }
            if wantNetwork {
                let err = session.networkSampler.errorCode
                snapshot.system.networkErrorCode = err
                snapshot.system.networkStatus = network != nil ? .available : (err == EPERM || err == EACCES ? .permissionDenied : .failed)
            }
            return try? SnapshotWireCodec.encode(snapshot)
        }
    }

    private func beginDetails(_ request: xpc_object_t, _ reply: xpc_object_t) {
        guard let kind = ProcessDetailKind(rawValue: xpc_dictionary_get_uint64(request, InspectorWireKey.detailKind)),
              let identity = identity(from: request) else { return send(reply, .invalidRequest) }
        runSampling(reply) { _, server in try? SnapshotWireCodec.encode(server.detailSampler.snapshot(kind: kind, identity: identity)) }
    }

    private func runSampling(_ reply: xpc_object_t, work: @escaping (PeerSession, DaemonServer) -> Data?) {
        guard let server else { return send(reply, .operationFailed) }
        snapshotInFlight = true
        server.samplingQueue.async { [weak self, weak server] in
            guard let self, let server else { return }
            let payload = autoreleasepool { work(self, server) }
            server.controlQueue.async { [weak self] in
                guard let self, self.active else { return }
                self.snapshotInFlight = false
                guard let payload else { return self.send(reply, .operationFailed) }
                self.setData(payload, key: InspectorWireKey.payload, dictionary: reply)
                self.send(reply, .success)
            }
        }
    }

    private func prepareSignal(_ request: xpc_object_t, _ reply: xpc_object_t) {
        guard let signal = InspectorSignal(rawValue: xpc_dictionary_get_uint64(request, InspectorWireKey.signal)),
              let target = identity(from: request, allowNegative: true) else { return send(reply, .invalidRequest) }
        guard target.pid > 1, target.pid != getpid(), target.pid != clientPID, target.startTime != 0 else { return send(reply, .operationFailed) }
        guard server?.sampler.startTime(for: target.pid) == target.startTime else { return send(reply, .targetChanged) }
        var bytes = [UInt8](repeating: 0, count: InspectorProtocol.signalTicketByteCount)
        arc4random_buf(&bytes, bytes.count)
        let ticket = Data(bytes)
        pendingSignal = (ticket, target, signal, DispatchTime.now().uptimeNanoseconds + 5_000_000_000)
        setData(ticket, key: InspectorWireKey.signalTicket, dictionary: reply)
        send(reply, .success)
    }

    private func commitSignal(_ request: xpc_object_t, _ reply: xpc_object_t) {
        var count = 0
        guard let raw = xpc_dictionary_get_data(request, InspectorWireKey.signalTicket, &count),
              count == InspectorProtocol.signalTicketByteCount else { return send(reply, .invalidRequest) }
        guard let action = pendingSignal else { return send(reply, .operationFailed) }
        pendingSignal = nil
        let ticket = Data(bytes: raw, count: count)
        guard ticket.count == action.ticket.count,
              zip(ticket, action.ticket).reduce(UInt8(0), { $0 | ($1.0 ^ $1.1) }) == 0 else { return send(reply, .operationFailed) }
        guard DispatchTime.now().uptimeNanoseconds <= action.deadline else { return send(reply, .ticketExpired) }
        guard server?.sampler.startTime(for: action.target.pid) == action.target.startTime else { return send(reply, .targetChanged) }
        guard kill(action.target.pid, Int32(action.signal.rawValue)) == 0 else { return send(reply, .operationFailed) }
        send(reply, .success)
    }

    private func identity(from request: xpc_object_t, allowNegative: Bool = false) -> ProcessIdentity? {
        let pid = xpc_dictionary_get_int64(request, InspectorWireKey.pid)
        guard pid >= (allowNegative ? Int64(Int32.min) : 0), pid <= Int64(Int32.max) else { return nil }
        return ProcessIdentity(pid: Int32(pid), startTime: xpc_dictionary_get_uint64(request, InspectorWireKey.processStartTime))
    }

    private func send(_ reply: xpc_object_t, _ code: InspectorReplyCode) {
        guard let connection, active else { return }
        xpc_dictionary_set_int64(reply, InspectorWireKey.code, code.rawValue)
        xpc_connection_send_message(connection, reply)
    }

    private func invalidate() {
        guard active else { return }
        active = false
        handshakeComplete = false
        pendingSignal = nil
        server?.samplingQueue.async { [networkSampler] in networkSampler.close() }
        connection.map(xpc_connection_cancel)
        connection = nil
        server?.remove(self)
    }

    private func setData(_ data: Data, key: String, dictionary: xpc_object_t) {
        data.withUnsafeBytes { if let bytes = $0.baseAddress { xpc_dictionary_set_data(dictionary, key, bytes, $0.count) } }
    }
}
