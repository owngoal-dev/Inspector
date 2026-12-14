import Darwin
import Dispatch
import Foundation

struct NetworkUsage {
    var bytesReceived: UInt64 = 0, bytesSent: UInt64 = 0, packetsReceived: UInt64 = 0, packetsSent: UInt64 = 0

    mutating func add(_ other: NetworkUsage) {
        bytesReceived = bytesReceived.saturatingAdd(other.bytesReceived)
        bytesSent = bytesSent.saturatingAdd(other.bytesSent)
        packetsReceived = packetsReceived.saturatingAdd(other.packetsReceived)
        packetsSent = packetsSent.saturatingAdd(other.packetsSent)
    }
}

final class NetworkSampler {
    private static let updateContext: UInt64 = 0x4343_5049, continuationFlag: UInt16 = 1 << 1
    private static let maximumSources = 4_096, maximumCachedProcesses = 2_048

    private var descriptor: Int32 = -1
    private var sources = [UInt64: (pid: Int32, usage: NetworkUsage)]()
    private var closedUsage = [Int32: NetworkUsage]()
    private var updatePending = false
    private(set) var errorCode: Int32 = 0

    func sample() -> [Int32: NetworkUsage]? {
        errorCode = 0
        if descriptor < 0, !open() { return nil }
        updatePending = true
        guard sendUpdate(), drainResponses() else {
            fail()
            return nil
        }
        var totals = closedUsage
        for source in sources.values { totals[source.pid, default: NetworkUsage()].add(source.usage) }
        return totals
    }

    func close() {
        if descriptor >= 0 { Darwin.close(descriptor) }
        descriptor = -1
        sources.removeAll(keepingCapacity: false)
        closedUsage.removeAll(keepingCapacity: false)
        updatePending = false
    }

    private func fail() {
        if errorCode == 0 { errorCode = errno == 0 ? EIO : errno }
        close()
    }

    private func recordErrno() -> Bool {
        errorCode = errno
        return false
    }

    private func open() -> Bool {
        let fd = socket(PF_SYSTEM, SOCK_DGRAM, 2)
        guard fd >= 0 else { return recordErrno() }
        descriptor = fd
        var receiveBufferSize: Int32 = 256 * 1_024
        let subscribed = setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &receiveBufferSize, socklen_t(MemoryLayout<Int32>.size)) == 0
            && connectControlSocket()
            && ([2, 3, 4, 5] as [UInt32]).allSatisfy { provider in
                sendNStat(type: 1_002, context: UInt64(provider), count: 56) {
                    store(UInt64(0x0051_FFFF), in: &$0, at: 16)
                    store(provider, in: &$0, at: 32)
                }
            }
        if !subscribed { fail() }
        return subscribed
    }

    private func connectControlSocket() -> Bool {
        var control = [UInt8](repeating: 0, count: 100)
        let name = Array("com.apple.network.statistics".utf8)
        control.replaceSubrange(4..<(4 + name.count), with: name)
        guard control.withUnsafeMutableBytes({ Darwin.ioctl(descriptor, 0xC0644E03, $0.baseAddress!) }) == 0 else { return recordErrno() }
        var address = [UInt8](repeating: 0, count: 32)
        (address[0], address[1]) = (32, UInt8(PF_SYSTEM))
        store(UInt16(2), in: &address, at: 2)
        store(control.withUnsafeBytes { $0.read(UInt32.self, at: 0) }, in: &address, at: 4)
        return address.withUnsafeBytes {
            Darwin.connect(descriptor, $0.baseAddress!.assumingMemoryBound(to: sockaddr.self), socklen_t(address.count)) == 0
        } || recordErrno()
    }

    private func sendUpdate() -> Bool {
        sendNStat(type: 1_007, context: Self.updateContext, count: 24, flags: Self.continuationFlag) {
            store(UInt64.max, in: &$0, at: 16)
        }
    }

    private func sendNStat(type: UInt32, context: UInt64, count: Int, flags: UInt16 = 0, setup: (inout [UInt8]) -> Void) -> Bool {
        var message = [UInt8](repeating: 0, count: count)
        store(context, in: &message, at: 0)
        store(type, in: &message, at: 8)
        store(UInt16(count), in: &message, at: 12)
        store(flags, in: &message, at: 14)
        setup(&message)
        return Darwin.write(descriptor, message, count) == count
    }

    private func drainResponses() -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds + 100_000_000
        var message = [UInt8](repeating: 0, count: 4_096)
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else { return !updatePending }
            var item = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&item, 1, Int32(max(1, min(100, (deadline - now) / 1_000_000))))
            if ready == 0 { return !updatePending }
            if ready < 0 {
                if errno == EINTR { continue }
                return false
            }
            let count = Darwin.read(descriptor, &message, message.count)
            guard count > 0 else { return false }
            autoreleasepool {
                message.withUnsafeBytes { raw in
                    let bytes = UnsafeRawBufferPointer(rebasing: raw[..<count])
                    var offset = 0
                    while offset + 16 <= bytes.count {
                        let size = Int(bytes.read(UInt16.self, at: offset + 12))
                        guard size >= 16, size <= bytes.count - offset else { return }
                        handle(UnsafeRawBufferPointer(rebasing: bytes[offset..<(offset + size)]))
                        offset += size
                    }
                }
            }
            if errorCode != 0 { return false }
            if !updatePending { return true }
        }
    }

    private func handle(_ bytes: UnsafeRawBufferPointer) {
        switch bytes.read(UInt32.self, at: 8) {
        case 0 where bytes.read(UInt64.self, at: 0) == Self.updateContext:
            if bytes.read(UInt16.self, at: 14) & Self.continuationFlag == 0 {
                updatePending = false
            } else if !sendUpdate() {
                errorCode = errno == 0 ? EIO : errno
            }
        case 1:
            errorCode = Int32(bitPattern: bytes.inspectorLoad(UInt32.self, at: 16) ?? UInt32(EIO))
        case 10_002:
            guard let ref: UInt64 = bytes.inspectorLoad(at: 16),
                  let source = sources.removeValue(forKey: ref),
                  closedUsage[source.pid] != nil || closedUsage.count < Self.maximumCachedProcesses else { return }
            closedUsage[source.pid, default: NetworkUsage()].add(source.usage)
        case 10_006, 10_007:
            guard let ref: UInt64 = bytes.inspectorLoad(at: 16),
                  sources[ref] != nil || sources.count < Self.maximumSources,
                  let provider: UInt32 = bytes.inspectorLoad(at: 144),
                  let pid = processID(provider: provider, bytes: bytes) else { return }
            sources[ref] = (pid, NetworkUsage(
                bytesReceived: bytes.read(at: 40), bytesSent: bytes.read(at: 56),
                packetsReceived: bytes.read(at: 32), packetsSent: bytes.read(at: 48)
            ))
        default:
            break
        }
    }

    private func processID(provider: UInt32, bytes: UnsafeRawBufferPointer) -> Int32? {
        let offsets: (Int, Int)? = provider == 2 || provider == 3 ? (272, 268) : provider == 4 || provider == 5 ? (348, 280) : nil
        guard let (effOff, pidOff) = offsets else { return nil }
        let effective = bytes.inspectorLoad(Int32.self, at: effOff) ?? 0
        let pid = effective > 0 ? effective : (bytes.inspectorLoad(Int32.self, at: pidOff) ?? 0)
        return pid > 0 ? pid : nil
    }

    private func store<T>(_ value: T, in bytes: inout [UInt8], at offset: Int) {
        var value = value
        withUnsafeBytes(of: &value) { bytes.replaceSubrange(offset..<(offset + $0.count), with: $0) }
    }
}
