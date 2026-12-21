import Darwin
import Foundation

@main
enum ContainerMirrorHarness {
    private static let validUUID = "12345678-1234-4ABC-8DEF-0123456789AB"
    private static let lowercaseUUID = "abcdef01-2345-4678-9abc-def012345678"

    static func main() throws {
        try testFastPathInstalledClients()
        try testValidContainerMirrorAndCache()
        try testModifiedMainExecutableRejected()
        try testModifiedNestedFrameworkFileRejected()
        try testExtraAndMissingFilesRejected()
        try testOwnershipAndWritableModeRejected()
        try testInvalidUUIDAndPathTraversalRejected()
        try testSymlinkSecurityAndSpecialFilesRejected()
        print("Inspector container-mirror harness passed")
    }

    private struct Sandbox {
        let root: URL
        let installRoot: URL
        let containerAppsRoot: URL
        let installedApp: URL
        let installedExecutable: URL
        let installedCLI: URL

        var installedClientPaths: [String] {
            [installedExecutable.path, installedCLI.path].compactMap(ContainerMirrorVerifier.canonicalPath)
        }

        func makeVerifier(trustedOwner: uid_t = getuid()) -> ContainerMirrorVerifier {
            ContainerMirrorVerifier(
                trustedOwner: trustedOwner,
                containerAppsRoot: containerAppsRoot.path
            )
        }

        func containerApp(uuid: String = validUUID) -> URL {
            containerAppsRoot
                .appendingPathComponent(uuid, isDirectory: true)
                .appendingPathComponent("Inspector.app", isDirectory: true)
        }

        func containerExecutable(uuid: String = validUUID) -> URL {
            containerApp(uuid: uuid).appendingPathComponent("Inspector")
        }

        func createMirror(uuid: String = validUUID) throws -> URL {
            let uuidDir = containerAppsRoot.appendingPathComponent(uuid, isDirectory: true)
            try FileManager.default.createDirectory(at: uuidDir, withIntermediateDirectories: true)
            try setMode(uuidDir.path, 0o755)
            let dest = uuidDir.appendingPathComponent("Inspector.app", isDirectory: true)
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.copyItem(at: installedApp, to: dest)
            try normalizeTreePermissions(at: dest)
            return dest
        }

        func cleanup() {
            try? FileManager.default.removeItem(at: root)
        }
    }

    private static func makeSandbox() throws -> Sandbox {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("inspector-mirror-\(UUID().uuidString)", isDirectory: true)
        let installRoot = root.appendingPathComponent("install-root", isDirectory: true)
        let containerAppsRoot = root.appendingPathComponent("containers/Bundle/Application", isDirectory: true)
        let installedApp = installRoot.appendingPathComponent("Applications/Inspector.app", isDirectory: true)
        let installedExecutable = installedApp.appendingPathComponent("Inspector")
        let installedCLI = installRoot.appendingPathComponent("usr/bin/inspector")

        try fm.createDirectory(at: installedApp.appendingPathComponent("Frameworks/Helper.framework/Versions/A", isDirectory: true), withIntermediateDirectories: true)
        try fm.createDirectory(at: installedCLI.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: containerAppsRoot, withIntermediateDirectories: true)

        // Include a > 64 KiB executable payload to exercise multi-chunk streaming SHA-256.
        let mainPayload = Data((0..<(96 * 1024)).map { UInt8($0 & 0xFF) })
        try mainPayload.write(to: installedExecutable)
        try setMode(installedExecutable.path, 0o755)

        try Data("cli-binary".utf8).write(to: installedCLI)
        try setMode(installedCLI.path, 0o755)

        let infoPlist = installedApp.appendingPathComponent("Info.plist")
        try Data("<plist><dict><key>CFBundleIdentifier</key><string>wiki.qaq.Inspector</string></dict></plist>".utf8).write(to: infoPlist)
        try setMode(infoPlist.path, 0o644)

        let frameworkBinary = installedApp.appendingPathComponent("Frameworks/Helper.framework/Versions/A/Helper")
        try Data("helper-framework-macho-bytes".utf8).write(to: frameworkBinary)
        try setMode(frameworkBinary.path, 0o755)

        // Add legitimate relative in-bundle framework symlinks.
        let currentLink = installedApp.appendingPathComponent("Frameworks/Helper.framework/Versions/Current")
        try fm.createSymbolicLink(atPath: currentLink.path, withDestinationPath: "A")
        let topLink = installedApp.appendingPathComponent("Frameworks/Helper.framework/Helper")
        try fm.createSymbolicLink(atPath: topLink.path, withDestinationPath: "Versions/Current/Helper")

        try normalizeTreePermissions(at: installedApp)

        return Sandbox(
            root: root,
            installRoot: installRoot,
            containerAppsRoot: containerAppsRoot,
            installedApp: installedApp,
            installedExecutable: installedExecutable,
            installedCLI: installedCLI
        )
    }

    private static func testFastPathInstalledClients() throws {
        let sandbox = try makeSandbox()
        defer { sandbox.cleanup() }
        let verifier = sandbox.makeVerifier()

        expect(
            verifier.isAuthorizedClientPath(
                sandbox.installedExecutable.path,
                installedClientPaths: sandbox.installedClientPaths,
                installRoot: sandbox.installRoot.path
            ),
            "fast path must accept canonical installed Inspector.app executable"
        )
        expect(
            verifier.isAuthorizedClientPath(
                sandbox.installedCLI.path,
                installedClientPaths: sandbox.installedClientPaths,
                installRoot: sandbox.installRoot.path
            ),
            "fast path must accept canonical installed CLI executable"
        )
        expect(verifier.hashOperationCount == 0, "fast path must not trigger bundle mirror hashing")

        // Fast path must still reject group-writable installed executable.
        try setMode(sandbox.installedExecutable.path, 0o775)
        expect(
            !verifier.isAuthorizedClientPath(
                sandbox.installedExecutable.path,
                installedClientPaths: sandbox.installedClientPaths,
                installRoot: sandbox.installRoot.path
            ),
            "fast path must reject group-writable installed executable"
        )
    }

    private static func testValidContainerMirrorAndCache() throws {
        let sandbox = try makeSandbox()
        defer { sandbox.cleanup() }

        _ = try sandbox.createMirror(uuid: validUUID)
        let verifier = sandbox.makeVerifier()
        let containerExec = sandbox.containerExecutable(uuid: validUUID).path

        expect(
            verifier.isAuthorizedClientPath(
                containerExec,
                installedClientPaths: sandbox.installedClientPaths,
                installRoot: sandbox.installRoot.path
            ),
            "valid container mirror under <containerAppsRoot>/<UUID>/Inspector.app must be accepted"
        )
        let initialHashes = verifier.hashOperationCount
        expect(initialHashes > 0, "first container mirror verification must hash bundle files")

        // Second check with unchanged tree metadata must reuse cache with zero new hashes.
        expect(
            verifier.isAuthorizedClientPath(
                containerExec,
                installedClientPaths: sandbox.installedClientPaths,
                installRoot: sandbox.installRoot.path
            ),
            "repeated container mirror verification with unchanged metadata must succeed"
        )
        expect(
            verifier.hashOperationCount == initialHashes,
            "unchanged metadata snapshot must hit cache without re-hashing"
        )

        // Updating BOTH sides identically invalidates cache, re-hashes, and still succeeds.
        let updated = Data("<plist><dict><key>CFBundleVersion</key><string>2</string></dict></plist>".utf8)
        let installedInfo = sandbox.installedApp.appendingPathComponent("Info.plist")
        let containerInfo = sandbox.containerApp(uuid: validUUID).appendingPathComponent("Info.plist")
        try updated.write(to: installedInfo)
        try updated.write(to: containerInfo)
        try setMode(installedInfo.path, 0o644)
        try setMode(containerInfo.path, 0o644)

        expect(
            verifier.isAuthorizedClientPath(
                containerExec,
                installedClientPaths: sandbox.installedClientPaths,
                installRoot: sandbox.installRoot.path
            ),
            "matching updates to both installed and container bundles must re-verify and succeed"
        )
        expect(
            verifier.hashOperationCount > initialHashes,
            "metadata change must invalidate cache and trigger re-hashing"
        )

        // Lowercase RFC 4122 UUID is also valid.
        _ = try sandbox.createMirror(uuid: lowercaseUUID)
        expect(
            verifier.isAuthorizedClientPath(
                sandbox.containerExecutable(uuid: lowercaseUUID).path,
                installedClientPaths: sandbox.installedClientPaths,
                installRoot: sandbox.installRoot.path
            ),
            "valid lowercase RFC 4122 UUID container must be accepted"
        )
    }

    private static func testModifiedMainExecutableRejected() throws {
        let sandbox = try makeSandbox()
        defer { sandbox.cleanup() }
        _ = try sandbox.createMirror()
        let verifier = sandbox.makeVerifier()
        let containerExec = sandbox.containerExecutable()

        // Prime cache first to also verify cache invalidation on tampering.
        expect(
            verifier.isAuthorizedClientPath(
                containerExec.path,
                installedClientPaths: sandbox.installedClientPaths,
                installRoot: sandbox.installRoot.path
            ),
            "initial mirror verification should succeed before tampering"
        )

        // Flip a single byte in the middle of the executable (same byte size!).
        var bytes = try Data(contentsOf: containerExec)
        bytes[bytes.count / 2] ^= 0x01
        try bytes.write(to: containerExec)
        try setMode(containerExec.path, 0o755)

        expect(
            !verifier.isAuthorizedClientPath(
                containerExec.path,
                installedClientPaths: sandbox.installedClientPaths,
                installRoot: sandbox.installRoot.path
            ),
            "same-size 1-byte modification to container main executable must be rejected"
        )
    }

    private static func testModifiedNestedFrameworkFileRejected() throws {
        let sandbox = try makeSandbox()
        defer { sandbox.cleanup() }
        let containerApp = try sandbox.createMirror()
        let verifier = sandbox.makeVerifier()
        let containerExec = sandbox.containerExecutable().path

        expect(
            verifier.isAuthorizedClientPath(
                containerExec,
                installedClientPaths: sandbox.installedClientPaths,
                installRoot: sandbox.installRoot.path
            ),
            "initial mirror verification should succeed before framework tampering"
        )

        let helperBinary = containerApp.appendingPathComponent("Frameworks/Helper.framework/Versions/A/Helper")
        var bytes = try Data(contentsOf: helperBinary)
        bytes[0] ^= 0xFF
        try bytes.write(to: helperBinary)
        try setMode(helperBinary.path, 0o755)

        expect(
            !verifier.isAuthorizedClientPath(
                containerExec,
                installedClientPaths: sandbox.installedClientPaths,
                installRoot: sandbox.installRoot.path
            ),
            "modified file under Frameworks/ must be rejected"
        )
    }

    private static func testExtraAndMissingFilesRejected() throws {
        let sandbox = try makeSandbox()
        defer { sandbox.cleanup() }
        let containerApp = try sandbox.createMirror()
        let verifier = sandbox.makeVerifier()
        let containerExec = sandbox.containerExecutable().path

        // Extra unexpected file in container bundle.
        let injectedDylib = containerApp.appendingPathComponent("Frameworks/Injected.dylib")
        try Data("evil".utf8).write(to: injectedDylib)
        try setMode(injectedDylib.path, 0o755)

        expect(
            !verifier.isAuthorizedClientPath(
                containerExec,
                installedClientPaths: sandbox.installedClientPaths,
                installRoot: sandbox.installRoot.path
            ),
            "extra unexpected file inside container bundle must be rejected"
        )

        try FileManager.default.removeItem(at: injectedDylib)
        expect(
            verifier.isAuthorizedClientPath(
                containerExec,
                installedClientPaths: sandbox.installedClientPaths,
                installRoot: sandbox.installRoot.path
            ),
            "removing the extra file restores exact mirror validity"
        )

        // Missing file in container bundle.
        try FileManager.default.removeItem(at: containerApp.appendingPathComponent("Info.plist"))
        expect(
            !verifier.isAuthorizedClientPath(
                containerExec,
                installedClientPaths: sandbox.installedClientPaths,
                installRoot: sandbox.installRoot.path
            ),
            "missing file in container bundle must be rejected"
        )
    }

    private static func testOwnershipAndWritableModeRejected() throws {
        let sandbox = try makeSandbox()
        defer { sandbox.cleanup() }
        let containerApp = try sandbox.createMirror()
        let containerExec = sandbox.containerExecutable().path

        // Wrong owner (e.g. trustedOwner = getuid() + 1 simulates uid 501/33 when root=0 is required).
        let wrongOwnerVerifier = sandbox.makeVerifier(trustedOwner: getuid() &+ 1)
        expect(
            !wrongOwnerVerifier.isAuthorizedClientPath(
                containerExec,
                installedClientPaths: sandbox.installedClientPaths,
                installRoot: sandbox.installRoot.path
            ),
            "container owned by non-trusted UID must be rejected"
        )

        let verifier = sandbox.makeVerifier()

        // Group-writable regular file.
        let containerInfo = containerApp.appendingPathComponent("Info.plist")
        try setMode(containerInfo.path, 0o664)
        expect(
            !verifier.isAuthorizedClientPath(
                containerExec,
                installedClientPaths: sandbox.installedClientPaths,
                installRoot: sandbox.installRoot.path
            ),
            "group-writable regular file in container must be rejected"
        )
        try setMode(containerInfo.path, 0o644)

        // World-writable subdirectory.
        let frameworksDir = containerApp.appendingPathComponent("Frameworks")
        try setMode(frameworksDir.path, 0o757)
        expect(
            !verifier.isAuthorizedClientPath(
                containerExec,
                installedClientPaths: sandbox.installedClientPaths,
                installRoot: sandbox.installRoot.path
            ),
            "world-writable subdirectory in container must be rejected"
        )
        try setMode(frameworksDir.path, 0o755)

        // Group-writable root .app directory.
        try setMode(containerApp.path, 0o775)
        expect(
            !verifier.isAuthorizedClientPath(
                containerExec,
                installedClientPaths: sandbox.installedClientPaths,
                installRoot: sandbox.installRoot.path
            ),
            "group-writable root .app directory must be rejected"
        )
        try setMode(containerApp.path, 0o755)

        // Group-writable symlink mode on container.
        let containerLink = containerApp.appendingPathComponent("Frameworks/Helper.framework/Helper")
        if lchmod(containerLink.path, 0o775) == 0 {
            expect(
                !verifier.isAuthorizedClientPath(
                    containerExec,
                    installedClientPaths: sandbox.installedClientPaths,
                    installRoot: sandbox.installRoot.path
                ),
                "group-writable symlink in container must be rejected"
            )
            _ = lchmod(containerLink.path, 0o755)
        }

        // Restoring safe permissions succeeds again.
        expect(
            verifier.isAuthorizedClientPath(
                containerExec,
                installedClientPaths: sandbox.installedClientPaths,
                installRoot: sandbox.installRoot.path
            ),
            "restoring non-writable permissions must allow verification again"
        )
    }

    private static func testInvalidUUIDAndPathTraversalRejected() throws {
        let sandbox = try makeSandbox()
        defer { sandbox.cleanup() }
        _ = try sandbox.createMirror(uuid: validUUID)
        let verifier = sandbox.makeVerifier()

        // Invalid UUID directory names.
        for badUUID in [
            "not-a-uuid",
            "12345678-1234-4ABC-8DEF-0123456789AG", // non-hex 'G'
            "12345678-1234-4ABC-8DEF-0123456789A",  // too short (35)
            "12345678-1234-4ABC-8DEF-0123456789ABC", // too long (37)
            "1234567812344ABC8DEF0123456789AB",      // missing hyphens
            ".jbroot-1234567890ABCDEF",
        ] {
            expect(!ContainerMirrorVerifier.isValidUUIDComponent(badUUID), "bad UUID '\(badUUID)' must fail UUID validation")
            _ = try sandbox.createMirror(uuid: badUUID)
            expect(
                !verifier.isAuthorizedClientPath(
                    sandbox.containerExecutable(uuid: badUUID).path,
                    installedClientPaths: sandbox.installedClientPaths,
                    installRoot: sandbox.installRoot.path
                ),
                "container with invalid UUID '\(badUUID)' must be rejected"
            )
        }

        // Extra path segment under UUID.
        let nestedDir = sandbox.containerAppsRoot
            .appendingPathComponent(validUUID, isDirectory: true)
            .appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        let nestedApp = nestedDir.appendingPathComponent("Inspector.app", isDirectory: true)
        try FileManager.default.copyItem(at: sandbox.installedApp, to: nestedApp)
        try normalizeTreePermissions(at: nestedApp)
        expect(
            !verifier.isAuthorizedClientPath(
                nestedApp.appendingPathComponent("Inspector").path,
                installedClientPaths: sandbox.installedClientPaths,
                installRoot: sandbox.installRoot.path
            ),
            "extra path segment between UUID and Inspector.app must be rejected"
        )

        // Path traversal in clientPath.
        let traversalPath = "\(sandbox.containerAppsRoot.path)/\(validUUID)/../\(validUUID)/Inspector.app/Inspector"
        expect(
            !verifier.isAuthorizedClientPath(
                traversalPath,
                installedClientPaths: sandbox.installedClientPaths,
                installRoot: sandbox.installRoot.path
            ),
            "path traversal using '..' must be rejected"
        )

        // Symlinked non-UUID directory pointing to valid UUID container.
        let aliasDir = sandbox.containerAppsRoot.appendingPathComponent("alias-dir")
        try FileManager.default.createSymbolicLink(atPath: aliasDir.path, withDestinationPath: validUUID)
        expect(
            !verifier.isAuthorizedClientPath(
                aliasDir.appendingPathComponent("Inspector.app/Inspector").path,
                installedClientPaths: sandbox.installedClientPaths,
                installRoot: sandbox.installRoot.path
            ),
            "symlinked alias to valid UUID container must be rejected"
        )

        // Symlinked valid UUID directory pointing to another valid UUID container.
        let symlinkUUID = "00000000-1111-4222-8333-444444444444"
        let symlinkUUIDPath = sandbox.containerAppsRoot.appendingPathComponent(symlinkUUID)
        try FileManager.default.createSymbolicLink(atPath: symlinkUUIDPath.path, withDestinationPath: validUUID)
        expect(
            !verifier.isAuthorizedClientPath(
                symlinkUUIDPath.appendingPathComponent("Inspector.app/Inspector").path,
                installedClientPaths: sandbox.installedClientPaths,
                installRoot: sandbox.installRoot.path
            ),
            "symlinked UUID directory must be rejected"
        )
    }

    private static func testSymlinkSecurityAndSpecialFilesRejected() throws {
        // 1. Absolute symlink target must be rejected even if identical on both sides.
        do {
            let sandbox = try makeSandbox()
            defer { sandbox.cleanup() }
            let absInstalled = sandbox.installedApp.appendingPathComponent("abs-link")
            try FileManager.default.createSymbolicLink(atPath: absInstalled.path, withDestinationPath: "/etc/hosts")
            _ = try sandbox.createMirror()
            let verifier = sandbox.makeVerifier()
            expect(
                !verifier.isAuthorizedClientPath(
                    sandbox.containerExecutable().path,
                    installedClientPaths: sandbox.installedClientPaths,
                    installRoot: sandbox.installRoot.path
                ),
                "absolute symlink inside bundle must be rejected"
            )
        }

        // 2. Relative symlink escaping the bundle via '..' must be rejected.
        do {
            let sandbox = try makeSandbox()
            defer { sandbox.cleanup() }
            let escapeLink = sandbox.installedApp.appendingPathComponent("Frameworks/escape-link")
            try FileManager.default.createSymbolicLink(atPath: escapeLink.path, withDestinationPath: "../../outside")
            _ = try sandbox.createMirror()
            let verifier = sandbox.makeVerifier()
            expect(
                !verifier.isAuthorizedClientPath(
                    sandbox.containerExecutable().path,
                    installedClientPaths: sandbox.installedClientPaths,
                    installRoot: sandbox.installRoot.path
                ),
                "relative symlink escaping bundle root via '..' must be rejected"
            )
        }

        // 3. Symlink-chain escape (dir/up -> .., then pivot -> dir/up/../outside) must be rejected.
        do {
            let sandbox = try makeSandbox()
            defer { sandbox.cleanup() }
            let dir = sandbox.installedApp.appendingPathComponent("dir", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try setMode(dir.path, 0o755)
            try FileManager.default.createSymbolicLink(atPath: dir.appendingPathComponent("up").path, withDestinationPath: "..")
            try FileManager.default.createSymbolicLink(atPath: sandbox.installedApp.appendingPathComponent("pivot").path, withDestinationPath: "dir/up/../outside")
            _ = try sandbox.createMirror()
            let verifier = sandbox.makeVerifier()
            expect(
                !verifier.isAuthorizedClientPath(
                    sandbox.containerExecutable().path,
                    installedClientPaths: sandbox.installedClientPaths,
                    installRoot: sandbox.installRoot.path
                ),
                "chained symlink escape must be rejected"
            )
        }

        // 4. Different symlink target in container bundle must be rejected.
        do {
            let sandbox = try makeSandbox()
            defer { sandbox.cleanup() }
            let containerApp = try sandbox.createMirror()
            let link = containerApp.appendingPathComponent("Frameworks/Helper.framework/Helper")
            try FileManager.default.removeItem(at: link)
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "Versions/A/Helper")
            _ = lchmod(link.path, 0o755)
            let verifier = sandbox.makeVerifier()
            expect(
                !verifier.isAuthorizedClientPath(
                    sandbox.containerExecutable().path,
                    installedClientPaths: sandbox.installedClientPaths,
                    installRoot: sandbox.installRoot.path
                ),
                "mismatched symlink target in container bundle must be rejected"
            )
        }

        // 5. Special file type (FIFO) must be rejected.
        do {
            let sandbox = try makeSandbox()
            defer { sandbox.cleanup() }
            let containerApp = try sandbox.createMirror()
            let installedFifo = sandbox.installedApp.appendingPathComponent("pipe").path
            let containerFifo = containerApp.appendingPathComponent("pipe").path
            expect(mkfifo(installedFifo, 0o644) == 0, "mkfifo installed pipe must succeed")
            expect(mkfifo(containerFifo, 0o644) == 0, "mkfifo container pipe must succeed")
            let verifier = sandbox.makeVerifier()
            expect(
                !verifier.isAuthorizedClientPath(
                    sandbox.containerExecutable().path,
                    installedClientPaths: sandbox.installedClientPaths,
                    installRoot: sandbox.installRoot.path
                ),
                "special file type (FIFO) inside bundle must be rejected"
            )
        }
    }

    private static func normalizeTreePermissions(at root: URL) throws {
        let fm = FileManager.default
        var st = stat()
        guard lstat(root.path, &st) == 0 else { return }
        switch st.st_mode & mode_t(S_IFMT) {
        case mode_t(S_IFDIR):
            try setMode(root.path, 0o755)
            for name in try fm.contentsOfDirectory(atPath: root.path) {
                try normalizeTreePermissions(at: root.appendingPathComponent(name))
            }
        case mode_t(S_IFREG):
            let mode: mode_t = (st.st_mode & mode_t(S_IXUSR)) != 0 ? 0o755 : 0o644
            try setMode(root.path, mode)
        case mode_t(S_IFLNK):
            _ = lchmod(root.path, 0o755)
        default:
            break
        }
    }

    private static func setMode(_ path: String, _ mode: mode_t) throws {
        guard chmod(path, mode) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() {
            fputs("FAIL: \(message)\n", stderr)
            exit(EXIT_FAILURE)
        }
    }
}
