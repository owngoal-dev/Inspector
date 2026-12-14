import Darwin
import Foundation

final class UserAccountResolver: @unchecked Sendable {
    static let shared = UserAccountResolver()
    private let lock = NSLock()
    private var namesByID: [uid_t: String?] = [:]
    private var idsByName: [String: uid_t?] = [:]

    func name(for uid: uid_t) -> String? {
        if let cached = synced({ namesByID[uid] }) { return cached }
        let name: String? = lookupPasswd({ getpwuid_r(uid, &$0, $1, $2, &$3) }) {
            $0.pw_name.map { String(cString: $0) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        return synced {
            namesByID.updateValue(name, forKey: uid)
            if let name { idsByName.updateValue(uid, forKey: name) }
            return name
        }
    }

    func id(for name: String) -> uid_t? {
        if let cached = synced({ idsByName[name] }) { return cached }
        let id: uid_t? = lookupPasswd({ r, buf, n, out in name.withCString { getpwnam_r($0, &r, buf, n, &out) } }, extract: \.pw_uid)
        return synced {
            idsByName.updateValue(id, forKey: name)
            if let id { namesByID.updateValue(name, forKey: id) }
            return id
        }
    }

    private func synced<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private func lookupPasswd<T>(_ call: (inout passwd, UnsafeMutablePointer<CChar>, Int, inout UnsafeMutablePointer<passwd>?) -> Int32, extract: (passwd) -> T?) -> T? {
        var size = 1_024
        while size <= 1_048_576 {
            var record = passwd(), result: UnsafeMutablePointer<passwd>?, buffer = [CChar](repeating: 0, count: size)
            let status = buffer.withUnsafeMutableBufferPointer { call(&record, $0.baseAddress!, $0.count, &result) }
            if status != ERANGE { return status == 0 && result != nil ? extract(record) : nil }
            size *= 2
        }
        return nil
    }
}
