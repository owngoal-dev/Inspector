import Darwin
import XPC

enum PeerAuthenticator {
    private static let requiredEntitlements = [InspectorProtocol.clientEntitlement, "platform-application", "com.apple.private.security.no-sandbox"]

    private static let installedClientPaths: [String] = {
        let suffix = "/usr/libexec/inspectord"
        guard let daemonPath = PrivateSystem.procPath(getpid()).flatMap(canonicalPath), daemonPath.hasSuffix(suffix) else { return [] }
        let root = daemonPath.dropLast(suffix.count)
        return InspectorProtocol.clientPaths.compactMap { canonicalPath(String(root) + $0) }
    }()

    static func authenticate(_ connection: xpc_connection_t) -> Int32? {
        var token = audit_token_t()
        inspectorXPCConnectionGetAuditToken(connection, &token)
        let pid = Int32(bitPattern: token.val.5)
        guard pid > 1, token.val.1 == 0 || token.val.1 == 501,
              requiredEntitlements.allSatisfy({
                  inspectorXPCCopyEntitlement($0, &token).map { xpc_get_type($0) == InspectorXPC.typeBool && xpc_bool_get_value($0) } ?? false
              }),
              let clientPath = PrivateSystem.procPath(pid).flatMap(canonicalPath) else { return nil }
        return installedClientPaths.contains { clientPath == $0 && isRootOwnedExecutable($0) } ? pid : nil
    }

    private static func canonicalPath(_ path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        return realpath(path, &buffer).map { _ in String(cString: buffer) }
    }

    private static func isRootOwnedExecutable(_ path: String) -> Bool {
        var st = stat()
        return stat(path, &st) == 0 && st.st_uid == 0 && st.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG)
            && st.st_mode & mode_t(S_IXUSR) != 0 && st.st_mode & mode_t(S_IWGRP | S_IWOTH) == 0
    }
}
