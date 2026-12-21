import Darwin
import XPC

enum PeerAuthenticator {
    private static let requiredEntitlements = [InspectorProtocol.clientEntitlement, "platform-application", "com.apple.private.security.no-sandbox"]

    private static let installRoot: String? = {
        let suffix = "/usr/libexec/inspectord"
        guard let daemonPath = PrivateSystem.procPath(getpid()).flatMap(ContainerMirrorVerifier.canonicalPath),
              daemonPath.hasSuffix(suffix) else { return nil }
        return String(daemonPath.dropLast(suffix.count))
    }()

    private static let installedClientPaths: [String] = {
        guard let root = installRoot else { return [] }
        return InspectorProtocol.clientPaths.compactMap { ContainerMirrorVerifier.canonicalPath(root + $0) }
    }()

    private static let mirrorVerifier = ContainerMirrorVerifier()

    static func authenticate(_ connection: xpc_connection_t) -> Int32? {
        var token = audit_token_t()
        inspectorXPCConnectionGetAuditToken(connection, &token)
        let pid = Int32(bitPattern: token.val.5)
        guard pid > 1, token.val.1 == 0 || token.val.1 == 501,
              requiredEntitlements.allSatisfy({
                  inspectorXPCCopyEntitlement($0, &token).map { xpc_get_type($0) == InspectorXPC.typeBool && xpc_bool_get_value($0) } ?? false
              }),
              let clientPath = PrivateSystem.procPath(pid).flatMap(ContainerMirrorVerifier.canonicalPath) else { return nil }
        return mirrorVerifier.isAuthorizedClientPath(
            clientPath,
            installedClientPaths: installedClientPaths,
            installRoot: installRoot
        ) ? pid : nil
    }
}
