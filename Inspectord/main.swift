import Darwin
import Dispatch
import Foundation
import XPC

final class DaemonServer {
    let controlQueue = DispatchQueue(label: "wiki.qaq.inspector.daemon.control", qos: .utility, autoreleaseFrequency: .workItem)
    let samplingQueue = DispatchQueue(label: "wiki.qaq.inspector.daemon.sampling", qos: .utility, autoreleaseFrequency: .workItem)
    let sampler = ProcessSampler()
    lazy var detailSampler = DetailSampler(processes: sampler)
    private var sessions = [ObjectIdentifier: PeerSession]()
    private var idleGeneration: UInt64 = 0

    func start() -> xpc_connection_t? {
        guard let listener = inspectorCreateMachServiceListener(InspectorProtocol.serviceName, controlQueue, 1) else { return nil }
        xpc_connection_set_event_handler(listener) { [weak self] event in autoreleasepool { self?.accept(event) } }
        xpc_connection_activate(listener)
        return listener
    }

    func remove(_ session: PeerSession) {
        guard sessions.removeValue(forKey: ObjectIdentifier(session)) != nil, sessions.isEmpty else { return }
        scheduleIdleExit()
    }

    private func accept(_ event: xpc_object_t) {
        guard xpc_get_type(event) == InspectorXPC.typeConnection else { return }
        guard let clientPID = PeerAuthenticator.authenticate(event) else {
            xpc_connection_cancel(event)
            return scheduleIdleExit()
        }
        idleGeneration &+= 1
        let session = PeerSession(connection: event, clientPID: clientPID, server: self)
        sessions[ObjectIdentifier(session)] = session
        session.activate()
    }

    private func scheduleIdleExit() {
        idleGeneration &+= 1
        let generation = idleGeneration
        controlQueue.asyncAfter(deadline: .now() + .seconds(3)) { [weak self] in
            guard let self, self.sessions.isEmpty, self.idleGeneration == generation else { return }
            exit(EXIT_SUCCESS)
        }
    }
}

autoreleasepool {
    let server = DaemonServer()
    guard let listener = server.start() else { exit(EXIT_FAILURE) }
    withExtendedLifetime((server, listener)) { dispatchMain() }
}
