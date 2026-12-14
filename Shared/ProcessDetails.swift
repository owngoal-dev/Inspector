enum ProcessDetailKind: UInt64, Codable, CaseIterable, Sendable { case summary = 1, threads, files, ports, modules }
enum CollectorStatus: String, Codable, Sendable { case available, partial, unsupported, permissionDenied, processExited, failed }
enum FileDescriptorKind: UInt32, Codable, Sendable { case vnode = 1, socket = 2, kqueue = 5, pipe = 6 }

struct ThreadRecord: Codable, Equatable, Sendable {
    let id, userTime, systemTime: UInt64
    let cpuUsage, policy, runState, flags, sleepTime, currentPriority, basePriority, maximumPriority: Int32
    let name: String
}

struct FileDescriptorRecord: Codable, Equatable, Sendable {
    let descriptor: Int32
    let kind: FileDescriptorKind
    var openFlags: UInt32 = 0, status: UInt32 = 0
    var object: UInt64 = 0, peer: UInt64 = 0
    var path = "", localAddress = "", remoteAddress = "", detail = ""
}

struct MachPortRecord: Codable, Equatable, Sendable {
    let name, rights, userReferences, object, objectType: UInt32
    let setMembers: [UInt32]
}

struct ModuleRecord: Codable, Equatable, Sendable {
    let path, identifier: String
    let address, size: UInt64
    let referenceCount: UInt32
}

struct BundleMetadata: Codable, Equatable, Sendable {
    let identifier, name, displayName, version, minimumOSVersion, SDKName, platformVersion, compiler: String
}

struct ProcessDetailSnapshot: Codable, Equatable, Sendable {
    let identity: ProcessIdentity
    let kind: ProcessDetailKind
    let status: CollectorStatus
    let errorCode: Int32
    var process: ProcessRecord?
    var threads: [ThreadRecord] = [], files: [FileDescriptorRecord] = []
    var ports: [MachPortRecord] = [], modules: [ModuleRecord] = []
    var bundle: BundleMetadata?
}
