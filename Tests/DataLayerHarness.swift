import Darwin
import Foundation
import XPC

@main
enum DataLayerHarness {
    static func main() throws {
        testProtocolClosedContracts()
        testBootstrapAgnosticClientPaths()
        testXPCTypeShims()
        try testSnapshotRoundTrip()
        try testProcessRecordWireJSONContract()
        try testDetailRoundTrip()
        try testAvailabilityAndSandboxDistinction()
        try testDetailStatusesAndPartialTruncationRoundTrip()
        try testMalformedAndFailClosedDecoding()
        try testMessageSizeLimit()
        testSnapshotReduction()
        print("Inspector data-layer harness passed")
    }

    private static func testProtocolClosedContracts() {
        expect(
            InspectorProtocol.serviceName == "wiki.qaq.inspector.service",
            "Mach service name must match launchd plist contract"
        )
        expect(
            InspectorProtocol.clientEntitlement == "wiki.qaq.inspector.client",
            "client entitlement must match signing contract"
        )
        expect(InspectorProtocol.version == 3, "protocol version must stay pinned unless intentionally bumped")
        expect(InspectorProtocol.signalTicketByteCount == 32, "signal ticket must be 32 random bytes")
        expect(
            InspectorProtocol.maximumMessageDataByteCount == 2 * 1_024 * 1_024,
            "wire payload limit must stay capped at 2 MiB"
        )

        let mismatchedVersions: [UInt64] = [0, InspectorProtocol.version - 1, InspectorProtocol.version + 1, .max]
        for candidate in mismatchedVersions {
            expect(candidate != InspectorProtocol.version, "mismatched protocol version must fail equality check")
        }

        let expectedOperations: [(UInt64, InspectorOperation)] = [
            (1, .hello),
            (2, .snapshot),
            (3, .prepareSignal),
            (4, .commitSignal),
            (5, .goodbye),
            (6, .processDetails),
        ]
        for (raw, expected) in expectedOperations {
            let decoded = InspectorOperation(rawValue: raw)
            expect(decoded == expected, "operation raw value \(raw) must decode to \(expected)")
            let verifiedRaw: UInt64
            switch expected {
            case .hello: verifiedRaw = 1
            case .snapshot: verifiedRaw = 2
            case .prepareSignal: verifiedRaw = 3
            case .commitSignal: verifiedRaw = 4
            case .goodbye: verifiedRaw = 5
            case .processDetails: verifiedRaw = 6
            }
            expect(expected.rawValue == verifiedRaw, "operation rawValue must match exhaustive table")
        }
        let validOperationRaws = Set(expectedOperations.map(\.0))
        for raw: UInt64 in (Array(0...1_024) + [.max]) {
            let decoded = InspectorOperation(rawValue: raw)
            expect(
                (decoded != nil) == validOperationRaws.contains(raw),
                "operation raw value \(raw) must fail closed outside the closed operation set"
            )
        }

        let expectedSignals: [(UInt64, InspectorSignal)] = [
            (UInt64(SIGTERM), .terminate),
            (UInt64(SIGKILL), .forceKill),
        ]
        expect(InspectorSignal.terminate.rawValue == 15, "terminate must map to SIGTERM (15)")
        expect(InspectorSignal.forceKill.rawValue == 9, "forceKill must map to SIGKILL (9)")
        for (raw, expected) in expectedSignals {
            let decoded = InspectorSignal(rawValue: raw)
            expect(decoded == expected, "signal raw value \(raw) must decode to \(expected)")
            let verifiedRaw: UInt64
            switch expected {
            case .terminate: verifiedRaw = UInt64(SIGTERM)
            case .forceKill: verifiedRaw = UInt64(SIGKILL)
            }
            expect(expected.rawValue == verifiedRaw, "signal enum must only allow SIGTERM and SIGKILL")
        }
        let validSignalRaws = Set(expectedSignals.map(\.0))
        for raw: UInt64 in (Array(0...128) + [.max]) {
            let decoded = InspectorSignal(rawValue: raw)
            expect(
                (decoded != nil) == validSignalRaws.contains(raw),
                "arbitrary signal number \(raw) must be rejected by InspectorSignal"
            )
        }

        let expectedReplyCodes: [(Int64, InspectorReplyCode)] = [
            (0, .success),
            (1, .invalidRequest),
            (2, .busy),
            (3, .targetChanged),
            (4, .ticketExpired),
            (5, .operationFailed),
        ]
        for (raw, expected) in expectedReplyCodes {
            expect(InspectorReplyCode(rawValue: raw) == expected, "reply code \(raw) must decode to \(expected)")
            let verifiedRaw: Int64
            switch expected {
            case .success: verifiedRaw = 0
            case .invalidRequest: verifiedRaw = 1
            case .busy: verifiedRaw = 2
            case .targetChanged: verifiedRaw = 3
            case .ticketExpired: verifiedRaw = 4
            case .operationFailed: verifiedRaw = 5
            }
            expect(expected.rawValue == verifiedRaw, "reply code rawValue must match exhaustive table")
        }
        let validReplyRaws = Set(expectedReplyCodes.map(\.0))
        for raw: Int64 in -16...64 {
            expect(
                (InspectorReplyCode(rawValue: raw) != nil) == validReplyRaws.contains(raw),
                "reply code \(raw) must fail closed outside the closed set"
            )
        }

        let collectorBits: [ProcessCollectorMask] = [
            .taskCounters,
            .fileDescriptors,
            .executablePaths,
            .commandLines,
            .ports,
            .sandbox,
            .network,
            .taskMetadata,
        ]
        let combinedCollectors = collectorBits.reduce(ProcessCollectorMask()) { $0.union($1) }
        expect(Set(collectorBits.map(\.rawValue)).count == 8, "every collector flag must occupy a distinct bit")
        expect(collectorBits.allSatisfy { $0.rawValue.nonzeroBitCount == 1 }, "collector flags must be single bits")
        expect(
            combinedCollectors == .all && ProcessCollectorMask.supported == .all,
            "supported collector mask must equal union of all 8 flags"
        )
        expect(ProcessCollectorMask.standard == [.taskCounters], "standard collector mask must request only taskCounters")
        expect(!ProcessCollectorMask(rawValue: 1 << 8).subtracting(.supported).isEmpty, "unknown collector bit 8 must be rejected")
        expect(!ProcessCollectorMask(rawValue: 1 << 63).subtracting(.supported).isEmpty, "unknown high collector bit must be rejected")

        let wireKeys = [
            InspectorWireKey.version,
            InspectorWireKey.operation,
            InspectorWireKey.code,
            InspectorWireKey.payload,
            InspectorWireKey.collectorMask,
            InspectorWireKey.pid,
            InspectorWireKey.processStartTime,
            InspectorWireKey.signal,
            InspectorWireKey.signalTicket,
            InspectorWireKey.detailKind,
        ]
        expect(wireKeys.allSatisfy { !$0.isEmpty }, "wire keys must be non-empty")
        expect(Set(wireKeys).count == wireKeys.count, "wire keys must be pairwise distinct")

        let dataErrors: [InspectorDataError] = [
            .disconnected,
            .alreadyActive,
            .busy,
            .invalidReply,
            .rejected(.invalidRequest),
            .rejected(.busy),
            .transportFailure,
            .malformedSnapshot,
        ]
        for i in dataErrors.indices {
            for j in dataErrors.indices {
                expect(
                    (dataErrors[i] == dataErrors[j]) == (i == j),
                    "InspectorDataError cases must remain pairwise distinct"
                )
            }
        }

        let expectedFDKinds: [(UInt32, FileDescriptorKind)] = [
            (1, .vnode),
            (2, .socket),
            (5, .kqueue),
            (6, .pipe),
        ]
        for (raw, expected) in expectedFDKinds {
            expect(FileDescriptorKind(rawValue: raw) == expected, "FD kind raw value \(raw) must decode to \(expected)")
            let verifiedRaw: UInt32
            switch expected {
            case .vnode: verifiedRaw = 1
            case .socket: verifiedRaw = 2
            case .kqueue: verifiedRaw = 5
            case .pipe: verifiedRaw = 6
            }
            expect(expected.rawValue == verifiedRaw, "FD kind rawValue must match closed table")
        }
        let validFDRaws = Set(expectedFDKinds.map(\.0))
        for raw: UInt32 in 0...16 {
            expect(
                (FileDescriptorKind(rawValue: raw) != nil) == validFDRaws.contains(raw),
                "unknown FileDescriptorKind raw value \(raw) must fail closed"
            )
        }

        let expectedSandboxStatuses: [(Int8, ProcessSandboxStatus)] = [
            (-1, .unavailable),
            (0, .unrestricted),
            (1, .sandboxed),
        ]
        let validSandboxRaws = Set(expectedSandboxStatuses.map(\.0))
        for (raw, expected) in expectedSandboxStatuses {
            expect(ProcessSandboxStatus(rawValue: raw) == expected, "sandbox status \(raw) must decode to \(expected)")
        }
        for raw: Int8 in -8...8 {
            expect(
                (ProcessSandboxStatus(rawValue: raw) != nil) == validSandboxRaws.contains(raw),
                "unknown ProcessSandboxStatus raw value \(raw) must fail closed"
            )
        }
    }

    private static func testBootstrapAgnosticClientPaths() {
        let expected = ["/Applications/Inspector.app/Inspector", "/usr/bin/inspector"]
        expect(InspectorProtocol.clientPaths == expected, "clientPaths must enumerate only the App and CLI executables")
        for path in InspectorProtocol.clientPaths {
            expect(path.hasPrefix("/"), "client path must be rooted relative to bootstrap prefix: \(path)")
            expect(!path.hasSuffix("/"), "client path must point to an executable, not a directory: \(path)")
            expect(!path.contains("/var/jb"), "clientPaths must not hardcode rootless /var/jb prefix: \(path)")
            expect(!path.contains("jbroot"), "clientPaths must not hardcode roothide jbroot prefix: \(path)")
            expect(!path.contains(".."), "clientPaths must not contain parent traversal segments: \(path)")
        }

        let daemonSuffix = "/usr/libexec/inspectord"
        let bootstrapLayouts: [(daemonPath: String, expectedPrefix: String)] = [
            ("/usr/libexec/inspectord", ""),
            ("/var/jb/usr/libexec/inspectord", "/var/jb"),
            ("/var/containers/Bundle/Application/jbroot-TEST/usr/libexec/inspectord", "/var/containers/Bundle/Application/jbroot-TEST"),
        ]
        for layout in bootstrapLayouts {
            expect(layout.daemonPath.hasSuffix(daemonSuffix), "daemon path must end with \(daemonSuffix)")
            let derivedRoot = String(layout.daemonPath.dropLast(daemonSuffix.count))
            expect(derivedRoot == layout.expectedPrefix, "derived bootstrap root must match \(layout.expectedPrefix)")
            let derivedClients = InspectorProtocol.clientPaths.map { derivedRoot + $0 }
            expect(
                derivedClients == [
                    layout.expectedPrefix + "/Applications/Inspector.app/Inspector",
                    layout.expectedPrefix + "/usr/bin/inspector",
                ],
                "derived client paths must resolve dynamically under \(layout.expectedPrefix)"
            )
            if layout.expectedPrefix.isEmpty {
                expect(derivedClients.allSatisfy { !$0.contains("/var/jb") }, "roothide relative layout must not introduce /var/jb")
            }
        }
    }

    private static func testXPCTypeShims() {
        let types = [
            InspectorXPC.typeBool,
            InspectorXPC.typeConnection,
            InspectorXPC.typeDictionary,
            InspectorXPC.typeError,
        ]
        for i in types.indices {
            for j in types.indices where i != j {
                expect(types[i] != types[j], "InspectorXPC type handles must be pairwise distinct")
            }
        }
        expect(xpc_get_type(xpc_bool_create(true)) == InspectorXPC.typeBool, "InspectorXPC.typeBool must match XPC bool")
        expect(
            xpc_get_type(xpc_dictionary_create(nil, nil, 0)) == InspectorXPC.typeDictionary,
            "InspectorXPC.typeDictionary must match XPC dictionary"
        )
    }

    private static func testSnapshotRoundTrip() throws {
        var process = ProcessRecord(pid: 42)
        process.parentPID = 1
        process.userID = 501
        process.groupID = 501
        process.status = 2
        process.flags = 0x10
        process.nice = -4
        process.threadCount = 7
        process.runningThreadCount = 2
        process.priority = 31
        process.basePriority = 27
        process.terminalDevice = 3
        process.taskRole = 1
        process.fileDescriptorCount = 12
        process.socketCount = 4
        process.portCount = 18
        process.availability = [
            .bsd,
            .task,
            .resourceUsage,
            .fileDescriptors,
            .executablePath,
            .commandLine,
            .ports,
            .sandbox,
            .network,
            .taskMetadata,
        ]
        process.sandboxStatus = .sandboxed
        process.startTime = 1_000
        process.userTime = 2_000
        process.systemTime = 3_000
        process.packageIdleWakeups = 4
        process.interruptWakeups = 5
        process.timerWakeups = 6
        process.pageIns = 7
        process.wiredSize = 8
        process.residentSize = 9
        process.physicalFootprint = 10
        process.maximumResidentSize = 11
        process.virtualSize = 12
        process.diskBytesRead = 13
        process.diskBytesWritten = 14
        process.faults = 15
        process.copyOnWriteFaults = 16
        process.messagesSent = 17
        process.messagesReceived = 18
        process.machSystemCalls = 19
        process.unixSystemCalls = 20
        process.contextSwitches = 21
        process.networkBytesReceived = 22
        process.networkBytesSent = 23
        process.networkPacketsReceived = 24
        process.networkPacketsSent = 25
        process.name = "测试进程"
        process.executablePath = "/Applications/Inspector.app/Inspector"
        process.arguments = ["Inspector", "--example"]

        let snapshot = ProcessSnapshot(
            generation: 9,
            sampleUptimeNanoseconds: 100,
            machTimebaseNumerator: 125,
            machTimebaseDenominator: 3,
            processes: [process],
            system: SystemRecord(
                physicalMemory: 100,
                freeMemory: 20,
                activeProcessorCount: 6,
                totalThreadCount: 7,
                totalUserTime: 8,
                totalSystemTime: 9,
                networkStatus: .available,
                networkErrorCode: 0
            )
        )
        let encoded = try SnapshotWireCodec.encode(snapshot)
        let decoded = try SnapshotWireCodec.decode(encoded)
        expect(decoded == snapshot, "snapshot codec must preserve every field")
    }

    private static func testProcessRecordWireJSONContract() throws {
        var standardOnly = ProcessRecord(pid: 512)
        standardOnly.parentPID = 1
        standardOnly.userID = 501
        standardOnly.threadCount = 4
        standardOnly.residentSize = 1_048_576
        standardOnly.name = "sample"
        standardOnly.availability = [.bsd, .task]

        let wireData = try SnapshotWireCodec.encode(standardOnly)
        guard let json = try JSONSerialization.jsonObject(with: wireData) as? [String: Any] else {
            expect(false, "encoded ProcessRecord must be a JSON object")
            return
        }
        expect((json["pid"] as? Int) == 512, "wire JSON must encode pid")
        expect((json["parentPID"] as? Int) == 1, "wire JSON must encode parentPID")
        expect((json["userID"] as? Int) == 501, "wire JSON must encode userID")
        expect((json["threadCount"] as? Int) == 4, "wire JSON must encode threadCount")
        expect((json["residentSize"] as? Int) == 1_048_576, "wire JSON must encode residentSize")
        expect((json["name"] as? String) == "sample", "wire JSON must encode name")
        expect(
            json["ppid"] == nil && json["uid"] == nil && json["threads"] == nil && json["residentBytes"] == nil,
            "wire ProcessRecord uses full wire property names, not narrow CLI summary aliases"
        )
        expect(
            (json["sandboxStatus"] as? Int) == Int(ProcessSandboxStatus.unavailable.rawValue)
                && (json["executablePath"] as? String) == ""
                && ((json["arguments"] as? [String])?.isEmpty == true),
            "standard-sampled ProcessRecord keeps uncollected wire placeholders and must not be dumped directly as a narrow list schema"
        )
    }

    private static func testDetailRoundTrip() throws {
        let identity = ProcessIdentity(pid: 42, startTime: 1_000)
        let detail = ProcessDetailSnapshot(
            identity: identity,
            kind: .modules,
            status: .partial,
            errorCode: 5,
            process: ProcessRecord(pid: identity.pid),
            threads: [ThreadRecord(
                id: 1,
                userTime: 2,
                systemTime: 3,
                cpuUsage: 4,
                policy: 5,
                runState: 6,
                flags: 7,
                sleepTime: 8,
                currentPriority: 9,
                basePriority: 10,
                maximumPriority: 11,
                name: "worker"
            )],
            files: [FileDescriptorRecord(
                descriptor: 3,
                kind: .socket,
                openFlags: 4,
                status: 5,
                object: 6,
                peer: 7,
                path: "/tmp/socket",
                localAddress: "127.0.0.1:1",
                remoteAddress: "127.0.0.1:2",
                detail: "TCP"
            )],
            ports: [MachPortRecord(
                name: 1,
                rights: 2,
                userReferences: 3,
                object: 4,
                objectType: 5,
                setMembers: [6]
            )],
            modules: [ModuleRecord(
                path: "/usr/lib/libSystem.B.dylib",
                identifier: "libSystem",
                address: 7,
                size: 8,
                referenceCount: 9
            )],
            bundle: BundleMetadata(
                identifier: "wiki.qaq.Inspector",
                name: "Inspector",
                displayName: "CCPI",
                version: "1",
                minimumOSVersion: "17.0",
                SDKName: "iphoneos",
                platformVersion: "17.0",
                compiler: "com.apple.compilers.llvm.clang.1_0"
            )
        )
        let encoded = try SnapshotWireCodec.encode(detail)
        let decoded = try SnapshotWireCodec.decode(encoded, as: ProcessDetailSnapshot.self)
        expect(decoded == detail, "detail codec must preserve every endpoint field")
    }

    private static func testAvailabilityAndSandboxDistinction() throws {
        let allFlags: [ProcessAvailability] = [
            .bsd,
            .task,
            .resourceUsage,
            .fileDescriptors,
            .executablePath,
            .commandLine,
            .ports,
            .sandbox,
            .network,
            .taskMetadata,
        ]
        expect(Set(allFlags.map(\.rawValue)).count == 10, "all 10 availability flags must be distinct")
        expect(allFlags.allSatisfy { $0.rawValue.nonzeroBitCount == 1 }, "availability flags must be single-bit masks")

        let unreadable = ProcessRecord(pid: 100)
        expect(unreadable.availability.isEmpty, "default record must mark every collector field unavailable")
        expect(unreadable.sandboxStatus == .unavailable, "default sandbox status must be unavailable (-1), not unrestricted (0)")
        expect(unreadable.residentSize == 0 && unreadable.fileDescriptorCount == 0 && unreadable.networkBytesReceived == 0, "default counters start at 0")

        var realZero = ProcessRecord(pid: 100)
        realZero.availability = [.bsd, .task, .resourceUsage, .fileDescriptors, .ports, .sandbox, .network, .taskMetadata]
        realZero.sandboxStatus = .unrestricted
        expect(realZero != unreadable, "real zero counters with availability bits must differ from unreadable fields")

        var sandboxed = ProcessRecord(pid: 101)
        sandboxed.availability = [.bsd, .sandbox]
        sandboxed.sandboxStatus = .sandboxed

        let systemCases: [SystemRecord] = [
            SystemRecord(),
            SystemRecord(networkStatus: .permissionDenied, networkErrorCode: EPERM),
            SystemRecord(networkStatus: .failed, networkErrorCode: EIO),
            SystemRecord(networkStatus: .available, networkErrorCode: 0),
        ]
        expect(systemCases[0].networkStatus == .unsupported, "default system network status must be unsupported")
        expect(Set(systemCases.map { "\($0.networkStatus.rawValue):\($0.networkErrorCode)" }).count == 4, "system network error states must be distinct")

        for system in systemCases {
            let snapshot = ProcessSnapshot(
                generation: 1,
                sampleUptimeNanoseconds: 10,
                machTimebaseNumerator: 1,
                machTimebaseDenominator: 1,
                processes: [unreadable, realZero, sandboxed],
                system: system
            )
            let decoded = try SnapshotWireCodec.decode(try SnapshotWireCodec.encode(snapshot))
            expect(decoded.processes[0].availability.isEmpty, "unreadable availability bitmask must stay empty across wire")
            expect(decoded.processes[0].sandboxStatus == .unavailable, "unavailable sandbox status must survive wire round-trip")
            expect(decoded.processes[1].availability == realZero.availability, "available bitmask must survive wire round-trip")
            expect(decoded.processes[1].sandboxStatus == .unrestricted, "unrestricted sandbox status must survive wire round-trip")
            expect(decoded.processes[2].sandboxStatus == .sandboxed, "sandboxed status must survive wire round-trip")
            expect(decoded.processes[0] != decoded.processes[1], "decoded unreadable and real-zero records must remain distinct")
            expect(decoded.system == system, "system availability and errorCode must survive wire round-trip")
        }
    }

    private static func testDetailStatusesAndPartialTruncationRoundTrip() throws {
        let expectedKinds: [(UInt64, ProcessDetailKind)] = [
            (1, .summary),
            (2, .threads),
            (3, .files),
            (4, .ports),
            (5, .modules),
        ]
        expect(ProcessDetailKind.allCases == expectedKinds.map(\.1), "ProcessDetailKind cases must match closed wire table")
        let validKindRaws = Set(expectedKinds.map(\.0))
        for raw: UInt64 in 0...32 {
            expect(
                (ProcessDetailKind(rawValue: raw) != nil) == validKindRaws.contains(raw),
                "unknown detail kind \(raw) must fail closed"
            )
        }

        let statuses: [CollectorStatus] = [
            .available,
            .partial,
            .unsupported,
            .permissionDenied,
            .processExited,
            .failed,
        ]
        let identity = ProcessIdentity(pid: 77, startTime: 4_096)
        let samplePort = MachPortRecord(name: 1, rights: 2, userReferences: 1, object: 99, objectType: 3, setMembers: [7, 8])

        for kind in ProcessDetailKind.allCases {
            for status in statuses {
                let errorCode: Int32 = (status == .available) ? 0 : EPERM
                let detail = ProcessDetailSnapshot(
                    identity: identity,
                    kind: kind,
                    status: status,
                    errorCode: errorCode,
                    ports: status == .partial || status == .available ? [samplePort] : []
                )
                let encoded = try SnapshotWireCodec.encode(detail)
                let decoded = try SnapshotWireCodec.decode(encoded, as: ProcessDetailSnapshot.self)
                expect(decoded == detail, "detail status \(status.rawValue) for kind \(kind) must round-trip losslessly")
                expect(decoded.status == status && decoded.errorCode == errorCode, "partial/truncated status and errorCode must be preserved")
            }
        }

        let fullPorts = ProcessDetailSnapshot(identity: identity, kind: .ports, status: .available, errorCode: 0, ports: [samplePort])
        let truncatedPorts = ProcessDetailSnapshot(identity: identity, kind: .ports, status: .partial, errorCode: 0, ports: [samplePort])
        let decodedFull = try SnapshotWireCodec.decode(try SnapshotWireCodec.encode(fullPorts), as: ProcessDetailSnapshot.self)
        let decodedTruncated = try SnapshotWireCodec.decode(try SnapshotWireCodec.encode(truncatedPorts), as: ProcessDetailSnapshot.self)
        expect(decodedFull != decodedTruncated, "truncated (.partial) detail payload must remain distinct from .available")
        expect(decodedTruncated.status == .partial, "truncated detail flag (.partial) must survive round-trip")
    }

    private static func testMalformedAndFailClosedDecoding() throws {
        let snapshot = ProcessSnapshot(
            generation: 1,
            sampleUptimeNanoseconds: 1,
            machTimebaseNumerator: 1,
            machTimebaseDenominator: 1,
            processes: [ProcessRecord(pid: 1)]
        )
        var truncated = try SnapshotWireCodec.encode(snapshot)
        truncated.removeLast()
        expectThrows("truncated snapshots must be rejected") {
            _ = try SnapshotWireCodec.decode(truncated)
        }

        do {
            _ = try SnapshotWireCodec.decode(Data())
            expect(false, "empty payload must be rejected with invalidSize")
        } catch SnapshotWireCodec.CodecError.invalidSize {
        }

        expectThrows("invalid UTF-8 bytes must be rejected") {
            _ = try SnapshotWireCodec.decode(Data([0xFF, 0xFE, 0xFD]))
        }
        expectThrows("empty JSON object must be rejected") {
            _ = try SnapshotWireCodec.decode(Data("{}".utf8))
        }
        expectThrows("wrong field types must be rejected") {
            _ = try SnapshotWireCodec.decode(Data(#"{"generation":"1"}"#.utf8))
        }

        let invalidSandboxJSON = Data(
            #"{"generation":1,"sampleUptimeNanoseconds":1,"machTimebaseNumerator":1,"machTimebaseDenominator":1,"processes":[{"pid":1,"parentPID":0,"userID":0,"groupID":0,"status":0,"flags":0,"nice":0,"threadCount":0,"runningThreadCount":0,"priority":0,"basePriority":0,"terminalDevice":0,"taskRole":0,"fileDescriptorCount":0,"socketCount":0,"portCount":0,"availability":0,"sandboxStatus":99,"startTime":0,"userTime":0,"systemTime":0,"packageIdleWakeups":0,"interruptWakeups":0,"timerWakeups":0,"pageIns":0,"wiredSize":0,"residentSize":0,"physicalFootprint":0,"maximumResidentSize":0,"virtualSize":0,"diskBytesRead":0,"diskBytesWritten":0,"faults":0,"copyOnWriteFaults":0,"messagesSent":0,"messagesReceived":0,"machSystemCalls":0,"unixSystemCalls":0,"contextSwitches":0,"networkBytesReceived":0,"networkBytesSent":0,"networkPacketsReceived":0,"networkPacketsSent":0,"name":"","executablePath":"","arguments":[]}],"system":{"physicalMemory":0,"freeMemory":0,"activeProcessorCount":0,"totalThreadCount":0,"totalUserTime":0,"totalSystemTime":0,"networkStatus":"unsupported","networkErrorCode":0}}"#.utf8
        )
        expectThrows("unknown ProcessSandboxStatus raw value must fail closed") {
            _ = try SnapshotWireCodec.decode(invalidSandboxJSON)
        }

        let invalidStatusJSON = Data(
            #"{"identity":{"pid":1,"startTime":1},"kind":1,"status":"unknown_status","errorCode":0,"threads":[],"files":[],"ports":[],"modules":[]}"#.utf8
        )
        expectThrows("unknown CollectorStatus raw value must fail closed") {
            _ = try SnapshotWireCodec.decode(invalidStatusJSON, as: ProcessDetailSnapshot.self)
        }

        let invalidKindJSON = Data(
            #"{"identity":{"pid":1,"startTime":1},"kind":999,"status":"available","errorCode":0,"threads":[],"files":[],"ports":[],"modules":[]}"#.utf8
        )
        expectThrows("unknown ProcessDetailKind raw value must fail closed") {
            _ = try SnapshotWireCodec.decode(invalidKindJSON, as: ProcessDetailSnapshot.self)
        }

        let invalidFDKindJSON = Data(
            #"{"descriptor":3,"kind":42,"openFlags":0,"status":0,"object":0,"peer":0,"path":"","localAddress":"","remoteAddress":"","detail":""}"#.utf8
        )
        expectThrows("unknown FileDescriptorKind raw value must fail closed") {
            _ = try SnapshotWireCodec.decode(invalidFDKindJSON, as: FileDescriptorRecord.self)
        }
    }

    private static func testMessageSizeLimit() throws {
        let oversized = Data(count: InspectorProtocol.maximumMessageDataByteCount + 1)
        do {
            _ = try SnapshotWireCodec.decode(oversized)
            expect(false, "oversized replies must be rejected before decoding")
        } catch SnapshotWireCodec.CodecError.invalidSize {
        }

        let value = String(
            repeating: "x",
            count: InspectorProtocol.maximumMessageDataByteCount
        )
        do {
            _ = try SnapshotWireCodec.encode([value])
            expect(false, "oversized replies must not be encoded")
        } catch SnapshotWireCodec.CodecError.invalidSize {
        }

        let baseSnapshot = ProcessSnapshot(
            generation: 7,
            sampleUptimeNanoseconds: 42,
            machTimebaseNumerator: 1,
            machTimebaseDenominator: 1,
            processes: []
        )
        var atExactLimit = try SnapshotWireCodec.encode(baseSnapshot)
        let paddingCount = InspectorProtocol.maximumMessageDataByteCount - atExactLimit.count
        expect(paddingCount > 0, "base snapshot must fit below the 2 MiB ceiling")
        atExactLimit.append(Data(repeating: 0x20, count: paddingCount))
        expect(atExactLimit.count == InspectorProtocol.maximumMessageDataByteCount, "exact boundary payload size check")
        let decodedExact = try SnapshotWireCodec.decode(atExactLimit)
        expect(decodedExact == baseSnapshot, "payload at exact 2 MiB limit must decode cleanly")

        var oneByteOver = atExactLimit
        oneByteOver.append(0x20)
        do {
            _ = try SnapshotWireCodec.decode(oneByteOver)
            expect(false, "payload 1 byte over 2 MiB limit must be rejected with invalidSize")
        } catch SnapshotWireCodec.CodecError.invalidSize {
        }
    }

    private static func testSnapshotReduction() {
        var reducer = ProcessSnapshotReducer()
        var firstProcess = ProcessRecord(pid: 7)
        firstProcess.startTime = 10
        firstProcess.userTime = 100
        firstProcess.systemTime = 50
        firstProcess.diskBytesRead = 1_000
        firstProcess.timerWakeups = 10
        firstProcess.networkBytesReceived = 500

        let first = ProcessSnapshot(
            generation: 1,
            sampleUptimeNanoseconds: 1_000,
            machTimebaseNumerator: 2,
            machTimebaseDenominator: 1,
            processes: [firstProcess]
        )
        let initial = reducer.consume(first)
        expect(initial.started == [firstProcess.identity], "first frame reports existing processes as started")
        expect(initial.intervals.isEmpty, "first frame has no deltas")

        var secondProcess = firstProcess
        secondProcess.userTime = 140
        secondProcess.systemTime = 60
        secondProcess.diskBytesRead = 1_250
        secondProcess.timerWakeups = 13
        secondProcess.networkBytesReceived = 560
        var addedProcess = ProcessRecord(pid: 8)
        addedProcess.startTime = 11
        let second = ProcessSnapshot(
            generation: 2,
            sampleUptimeNanoseconds: 1_500,
            machTimebaseNumerator: 2,
            machTimebaseDenominator: 1,
            processes: [secondProcess, addedProcess]
        )
        let update = reducer.consume(second)
        expect(update.intervals.count == 1, "only stable process identities receive deltas")
        expect(update.intervals[0].cpuTimeNanoseconds == 100, "Mach timebase is applied to CPU deltas")
        expect(update.intervals[0].diskBytesRead == 250, "monotonic counters are differenced")
        expect(update.intervals[0].timerWakeups == 3, "timer wakeups are differenced")
        expect(update.intervals[0].networkBytesReceived == 60, "network counters are differenced")
        expect(update.started == [addedProcess.identity], "new identities are reported")
        expect(update.exited.isEmpty, "live identities are not reported as exited")

        var reusedPID = ProcessRecord(pid: 7)
        reusedPID.startTime = 99
        let third = ProcessSnapshot(
            generation: 3,
            sampleUptimeNanoseconds: 2_000,
            machTimebaseNumerator: 2,
            machTimebaseDenominator: 1,
            processes: [reusedPID, addedProcess]
        )
        let reuseUpdate = reducer.consume(third)
        expect(reuseUpdate.started.contains(reusedPID.identity), "PID reuse is a new process identity")
        expect(reuseUpdate.exited.contains(secondProcess.identity), "the old PID identity exits")

        var rolledBack = secondProcess
        rolledBack.userTime = 10
        rolledBack.systemTime = 5
        rolledBack.diskBytesRead = 0
        rolledBack.timerWakeups = 0
        rolledBack.networkBytesReceived = 0
        var edgeReducer = ProcessSnapshotReducer()
        _ = edgeReducer.consume(second)
        let rollbackUpdate = edgeReducer.consume(ProcessSnapshot(
            generation: 3,
            sampleUptimeNanoseconds: 1_500,
            machTimebaseNumerator: 2,
            machTimebaseDenominator: 0,
            processes: [rolledBack]
        ))
        expect(rollbackUpdate.intervals.count == 1, "rollback frame still matches stable identity")
        expect(rollbackUpdate.intervals[0].cpuTimeNanoseconds == 0, "counter rollback and zero denominator must clamp safely to 0")
        expect(rollbackUpdate.intervals[0].diskBytesRead == 0, "disk counter rollback must clamp to 0")
        expect(rollbackUpdate.intervals[0].cpuCoreFraction == 0, "zero elapsed nanoseconds must yield 0 core fraction, not NaN")

        var saturated = ProcessRecord(pid: 9)
        saturated.startTime = 1
        saturated.userTime = .max - 5
        saturated.systemTime = 20
        expect(saturated.totalCPUTime == .max, "totalCPUTime must saturate on UInt64 overflow")

        var overflowReducer = ProcessSnapshotReducer()
        var zeroCPU = ProcessRecord(pid: 9)
        zeroCPU.startTime = 1
        _ = overflowReducer.consume(ProcessSnapshot(
            generation: 1,
            sampleUptimeNanoseconds: 100,
            machTimebaseNumerator: 10,
            machTimebaseDenominator: 1,
            processes: [zeroCPU]
        ))
        let overflowUpdate = overflowReducer.consume(ProcessSnapshot(
            generation: 2,
            sampleUptimeNanoseconds: 200,
            machTimebaseNumerator: 10,
            machTimebaseDenominator: 1,
            processes: [saturated]
        ))
        expect(overflowUpdate.intervals[0].cpuTimeNanoseconds == .max, "Mach timebase multiplication must saturate instead of trapping")

        overflowReducer.reset()
        let postReset = overflowReducer.consume(first)
        expect(postReset.intervals.isEmpty && postReset.started == [firstProcess.identity], "reset must clear prior snapshot state")
    }

    private static func expectThrows(
        _ message: String,
        _ body: () throws -> Void
    ) {
        do {
            try body()
            expect(false, message)
        } catch {
            return
        }
    }

    private static func expect(
        _ condition: @autoclosure () -> Bool,
        _ message: String
    ) {
        guard condition() else {
            fputs("DataLayerHarness failure: \(message)\n", stderr)
            exit(EXIT_FAILURE)
        }
    }
}
