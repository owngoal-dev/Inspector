import CommonCrypto
import Darwin
import Foundation

final class ContainerMirrorVerifier {
    static let defaultContainerAppsRoot = "/private/var/containers/Bundle/Application"
    static let defaultAppBundleName = "Inspector.app"
    static let defaultExecutableName = "Inspector"

    private static let hashChunkSize = 64 * 1024
    private static let maxCachedEntries = 16
    private static let maxSymlinkHops = 32

    private enum EntryKind: Equatable {
        case directory
        case regularFile
        case symlink(target: String)
    }

    private struct BundleEntryMetadata: Equatable {
        let relativePath: String
        let kind: EntryKind
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let mtimeSeconds: Int
        let mtimeNanoseconds: Int
        let ctimeSeconds: Int
        let ctimeNanoseconds: Int

        init(relativePath: String, kind: EntryKind, stat st: stat) {
            self.relativePath = relativePath
            self.kind = kind
            self.device = st.st_dev
            self.inode = st.st_ino
            self.size = st.st_size
            self.mtimeSeconds = st.st_mtimespec.tv_sec
            self.mtimeNanoseconds = st.st_mtimespec.tv_nsec
            self.ctimeSeconds = st.st_ctimespec.tv_sec
            self.ctimeNanoseconds = st.st_ctimespec.tv_nsec
        }
    }

    private struct CacheKey: Hashable {
        let installedBundlePath: String
        let containerBundlePath: String
    }

    private struct VerifiedSnapshot: Equatable {
        let installed: [BundleEntryMetadata]
        let container: [BundleEntryMetadata]
    }

    let trustedOwner: uid_t
    let containerAppsRoot: String
    let appBundleName: String
    let executableName: String

    private let lock = NSLock()
    private var cache: [CacheKey: VerifiedSnapshot] = [:]
    private var _hashOperationCount = 0

    var hashOperationCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _hashOperationCount
    }

    init(
        trustedOwner: uid_t = 0,
        containerAppsRoot: String = ContainerMirrorVerifier.defaultContainerAppsRoot,
        appBundleName: String = ContainerMirrorVerifier.defaultAppBundleName,
        executableName: String = ContainerMirrorVerifier.defaultExecutableName
    ) {
        self.trustedOwner = trustedOwner
        self.containerAppsRoot = containerAppsRoot
        self.appBundleName = appBundleName
        self.executableName = executableName
    }

    static func canonicalPath(_ path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        return realpath(path, &buffer).map { _ in String(cString: buffer) }
    }

    static func hasCleanPathComponents(_ path: String) -> Bool {
        guard path.hasPrefix("/"), !path.hasSuffix("/"), !path.utf8.contains(0), !path.contains("//") else {
            return false
        }
        for component in path.split(separator: "/") {
            if component == "." || component == ".." { return false }
        }
        return true
    }

    static func isValidUUIDComponent(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count == 36 else { return false }
        for (index, byte) in bytes.enumerated() {
            if index == 8 || index == 13 || index == 18 || index == 23 {
                guard byte == UInt8(ascii: "-") else { return false }
            } else {
                let isHex = (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
                    || (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "f"))
                    || (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "F"))
                guard isHex else { return false }
            }
        }
        return true
    }

    func isTrustedExecutable(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0
            && st.st_uid == trustedOwner
            && (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG)
            && (st.st_mode & mode_t(S_IXUSR)) != 0
            && (st.st_mode & mode_t(S_IWGRP | S_IWOTH)) == 0
    }

    func isAuthorizedClientPath(
        _ clientPath: String,
        installedClientPaths: [String],
        installRoot: String?
    ) -> Bool {
        guard Self.hasCleanPathComponents(clientPath),
              let canonicalClient = Self.canonicalPath(clientPath) else {
            return false
        }

        // Fast path for standard jailbreak layouts: exact match against canonical installed client paths.
        if installedClientPaths.contains(where: { candidate in
            (candidate == canonicalClient || Self.canonicalPath(candidate) == canonicalClient)
                && isTrustedExecutable(canonicalClient)
        }) {
            return true
        }

        guard let installRoot else { return false }
        return verifyContainerMirror(
            rawClientPath: clientPath,
            canonicalClientPath: canonicalClient,
            installRoot: installRoot
        )
    }

    func verifyContainerMirror(
        rawClientPath: String,
        canonicalClientPath: String? = nil,
        installRoot: String
    ) -> Bool {
        guard Self.hasCleanPathComponents(rawClientPath),
              let resolvedClient = canonicalClientPath ?? Self.canonicalPath(rawClientPath),
              let containerBundlePath = parseContainerBundlePath(
                  rawClientPath: rawClientPath,
                  canonicalClientPath: resolvedClient
              ) else {
            return false
        }

        let normalizedInstallRoot: String
        if installRoot == "/" {
            normalizedInstallRoot = ""
        } else if installRoot.hasSuffix("/") {
            normalizedInstallRoot = String(installRoot.dropLast())
        } else {
            normalizedInstallRoot = installRoot
        }

        let installedBundleCandidate = "\(normalizedInstallRoot)/Applications/\(appBundleName)"
        guard let installedBundlePath = Self.canonicalPath(installedBundleCandidate) else {
            return false
        }

        let installedExecutablePath = "\(installedBundlePath)/\(executableName)"
        let containerExecutablePath = "\(containerBundlePath)/\(executableName)"
        guard isTrustedExecutable(installedExecutablePath),
              isTrustedExecutable(containerExecutablePath) else {
            return false
        }

        let key = CacheKey(
            installedBundlePath: installedBundlePath,
            containerBundlePath: containerBundlePath
        )

        guard let installedEntries = collectBundleEntries(rootPath: installedBundlePath),
              let containerEntries = collectBundleEntries(rootPath: containerBundlePath),
              Self.structurallyMatches(installedEntries, containerEntries) else {
            invalidateCache(for: key)
            return false
        }

        let snapshot = VerifiedSnapshot(installed: installedEntries, container: containerEntries)
        if isCachedVerified(key: key, snapshot: snapshot) {
            return true
        }

        invalidateCache(for: key)

        for (installedEntry, containerEntry) in zip(installedEntries, containerEntries) {
            guard case .regularFile = installedEntry.kind else { continue }
            let installedFile = "\(installedBundlePath)/\(installedEntry.relativePath)"
            let containerFile = "\(containerBundlePath)/\(containerEntry.relativePath)"
            guard let installedDigest = sha256Digest(at: installedFile, expected: installedEntry),
                  let containerDigest = sha256Digest(at: containerFile, expected: containerEntry),
                  installedDigest == containerDigest else {
                return false
            }
        }

        storeVerified(key: key, snapshot: snapshot)
        return true
    }

    private func parseContainerBundlePath(
        rawClientPath: String,
        canonicalClientPath: String
    ) -> String? {
        guard let canonicalAppsRoot = Self.canonicalPath(containerAppsRoot) else { return nil }
        let rootPrefix = canonicalAppsRoot == "/" ? "/" : canonicalAppsRoot + "/"
        guard canonicalClientPath.hasPrefix(rootPrefix) else { return nil }

        let relative = String(canonicalClientPath.dropFirst(rootPrefix.count))
        let expectedSuffix = "/\(appBundleName)/\(executableName)"
        guard relative.hasSuffix(expectedSuffix) else { return nil }

        let uuid = String(relative.dropLast(expectedSuffix.count))
        guard Self.isValidUUIDComponent(uuid) else { return nil }

        let rawComponents = rawClientPath.split(separator: "/")
        guard rawComponents.count >= 3,
              rawComponents[rawComponents.count - 3] == uuid[...],
              rawComponents[rawComponents.count - 2] == appBundleName[...],
              rawComponents[rawComponents.count - 1] == executableName[...] else {
            return nil
        }

        let containerUUIDPath = rootPrefix + uuid
        var uuidStat = stat()
        guard lstat(containerUUIDPath, &uuidStat) == 0,
              (uuidStat.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else {
            return nil
        }

        return "\(containerUUIDPath)/\(appBundleName)"
    }

    private func collectBundleEntries(rootPath: String) -> [BundleEntryMetadata]? {
        let rootFD = open(rootPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard rootFD >= 0 else { return nil }

        var rootStat = stat()
        guard fstat(rootFD, &rootStat) == 0,
              isTrustedEntry(rootStat, expectedType: mode_t(S_IFDIR)) else {
            close(rootFD)
            return nil
        }

        var entries: [BundleEntryMetadata] = [
            BundleEntryMetadata(relativePath: "", kind: .directory, stat: rootStat),
        ]
        guard walkDirectory(fd: rootFD, fullPath: rootPath, relativePrefix: "", entries: &entries) else {
            return nil
        }

        entries.sort { $0.relativePath < $1.relativePath }
        guard Self.allSymlinksResolveWithinBundle(entries) else {
            return nil
        }
        return entries
    }

    private func walkDirectory(
        fd: Int32,
        fullPath: String,
        relativePrefix: String,
        entries: inout [BundleEntryMetadata]
    ) -> Bool {
        guard let dir = fdopendir(fd) else {
            close(fd)
            return false
        }
        defer { closedir(dir) }

        while true {
            errno = 0
            guard let entryPtr = readdir(dir) else {
                return errno == 0
            }

            let name = withUnsafePointer(to: entryPtr.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                    String(cString: $0)
                }
            }
            if name == "." || name == ".." { continue }
            guard !name.isEmpty, !name.contains("/") else { return false }

            let childRelative = relativePrefix.isEmpty ? name : "\(relativePrefix)/\(name)"
            let childFull = "\(fullPath)/\(name)"

            var st = stat()
            guard lstat(childFull, &st) == 0,
                  st.st_uid == trustedOwner,
                  (st.st_mode & mode_t(S_IWGRP | S_IWOTH)) == 0 else {
                return false
            }

            switch st.st_mode & mode_t(S_IFMT) {
            case mode_t(S_IFDIR):
                let childFD = open(childFull, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard childFD >= 0 else { return false }
                var openedStat = stat()
                guard fstat(childFD, &openedStat) == 0,
                      openedStat.st_dev == st.st_dev,
                      openedStat.st_ino == st.st_ino,
                      isTrustedEntry(openedStat, expectedType: mode_t(S_IFDIR)) else {
                    close(childFD)
                    return false
                }
                entries.append(BundleEntryMetadata(relativePath: childRelative, kind: .directory, stat: openedStat))
                guard walkDirectory(fd: childFD, fullPath: childFull, relativePrefix: childRelative, entries: &entries) else {
                    return false
                }

            case mode_t(S_IFREG):
                entries.append(BundleEntryMetadata(relativePath: childRelative, kind: .regularFile, stat: st))

            case mode_t(S_IFLNK):
                guard let target = Self.readLinkTarget(at: childFull),
                      !target.isEmpty,
                      !target.hasPrefix("/") else {
                    return false
                }
                entries.append(BundleEntryMetadata(relativePath: childRelative, kind: .symlink(target: target), stat: st))

            default:
                return false
            }
        }
    }

    private func isTrustedEntry(_ st: stat, expectedType: mode_t) -> Bool {
        st.st_uid == trustedOwner
            && (st.st_mode & mode_t(S_IFMT)) == expectedType
            && (st.st_mode & mode_t(S_IWGRP | S_IWOTH)) == 0
    }

    private static func readLinkTarget(at path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) + 1)
        let length = readlink(path, &buffer, Int(MAXPATHLEN))
        guard length > 0, length < Int(MAXPATHLEN) else { return nil }
        let bytes = buffer.prefix(length).map { UInt8(bitPattern: $0) }
        guard !bytes.contains(0) else { return nil }
        return String(bytes: bytes, encoding: .utf8)
    }

    private static func allSymlinksResolveWithinBundle(_ entries: [BundleEntryMetadata]) -> Bool {
        var symlinks: [String: String] = [:]
        for entry in entries {
            if case .symlink(let target) = entry.kind {
                symlinks[entry.relativePath] = target
            }
        }
        for (relativePath, target) in symlinks {
            guard resolvesWithinBundle(target: target, fromRelativePath: relativePath, symlinks: symlinks) else {
                return false
            }
        }
        return true
    }

    private static func resolvesWithinBundle(
        target: String,
        fromRelativePath relativePath: String,
        symlinks: [String: String]
    ) -> Bool {
        guard !target.isEmpty, !target.hasPrefix("/") else { return false }

        var stack = relativePath.split(separator: "/").map(String.init)
        if !stack.isEmpty { stack.removeLast() }

        var pending = target.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        var hops = 0

        while !pending.isEmpty {
            let segment = pending.removeFirst()
            if segment.isEmpty || segment == "." { continue }
            if segment == ".." {
                guard !stack.isEmpty else { return false }
                stack.removeLast()
                continue
            }

            stack.append(segment)
            let candidate = stack.joined(separator: "/")
            if let chainedTarget = symlinks[candidate] {
                hops += 1
                guard hops <= maxSymlinkHops, !chainedTarget.isEmpty, !chainedTarget.hasPrefix("/") else {
                    return false
                }
                stack.removeLast()
                let expanded = chainedTarget.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
                pending.insert(contentsOf: expanded, at: 0)
            }
        }
        return true
    }

    private static func structurallyMatches(
        _ lhs: [BundleEntryMetadata],
        _ rhs: [BundleEntryMetadata]
    ) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (a, b) in zip(lhs, rhs) {
            guard a.relativePath == b.relativePath, a.kind == b.kind else { return false }
            if case .regularFile = a.kind, a.size != b.size { return false }
        }
        return true
    }

    private func sha256Digest(at path: String, expected: BundleEntryMetadata) -> [UInt8]? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0,
              isTrustedEntry(st, expectedType: mode_t(S_IFREG)),
              st.st_dev == expected.device,
              st.st_ino == expected.inode,
              st.st_size == expected.size,
              st.st_mtimespec.tv_sec == expected.mtimeSeconds,
              st.st_mtimespec.tv_nsec == expected.mtimeNanoseconds,
              st.st_ctimespec.tv_sec == expected.ctimeSeconds,
              st.st_ctimespec.tv_nsec == expected.ctimeNanoseconds else {
            return nil
        }

        var context = CC_SHA256_CTX()
        CC_SHA256_Init(&context)

        var buffer = [UInt8](repeating: 0, count: Self.hashChunkSize)
        var totalRead: off_t = 0
        while true {
            let bytesRead = buffer.withUnsafeMutableBytes { raw -> ssize_t in
                guard let base = raw.baseAddress else { return -1 }
                while true {
                    let count = read(fd, base, raw.count)
                    if count < 0 && errno == EINTR { continue }
                    return count
                }
            }
            if bytesRead < 0 { return nil }
            if bytesRead == 0 { break }
            totalRead += off_t(bytesRead)
            if totalRead > expected.size { return nil }
            _ = buffer.withUnsafeBytes { raw in
                CC_SHA256_Update(&context, raw.baseAddress, CC_LONG(bytesRead))
            }
        }
        guard totalRead == expected.size else { return nil }

        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        CC_SHA256_Final(&digest, &context)

        lock.lock()
        _hashOperationCount += 1
        lock.unlock()

        return digest
    }

    private func isCachedVerified(key: CacheKey, snapshot: VerifiedSnapshot) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return cache[key] == snapshot
    }

    private func invalidateCache(for key: CacheKey) {
        lock.lock()
        cache.removeValue(forKey: key)
        lock.unlock()
    }

    private func storeVerified(key: CacheKey, snapshot: VerifiedSnapshot) {
        lock.lock()
        if cache.count >= Self.maxCachedEntries, cache[key] == nil {
            cache.removeAll(keepingCapacity: true)
        }
        cache[key] = snapshot
        lock.unlock()
    }
}
