import Foundation
import ObjectiveC.runtime
import UIKit

actor ApplicationIconProvider {
    static let shared = ApplicationIconProvider()
    private var cachedIcons: [String: UIImage] = [:]
    private var pendingLoads: [String: Task<UIImage?, Never>] = [:]

    nonisolated static func hostApplicationPath(for executablePath: String) -> String? {
        let path = (executablePath as NSString).standardizingPath
        guard path.range(of: "/Bundle/Application/", options: .caseInsensitive) != nil || path.range(of: "/Applications/", options: .caseInsensitive) != nil,
              let boundary = path.range(of: ".app/", options: .caseInsensitive) else { return nil }
        return String(path[..<path.index(before: boundary.upperBound)])
    }

    func icon(for executablePath: String, scale: CGFloat) async -> UIImage? {
        guard let appPath = Self.hostApplicationPath(for: executablePath) else { return nil }
        let key = "\(appPath)#\(scale)"
        if let cached = cachedIcons[key] { return cached }
        if let pending = pendingLoads[key] { return await pending.value }
        let load = Task.detached(priority: .utility) { Self.loadIcon(applicationPath: appPath, scale: scale) }
        pendingLoads[key] = load
        let icon = await load.value
        pendingLoads[key] = nil
        cachedIcons[key] = icon
        return icon
    }

    private nonisolated static func loadIcon(applicationPath: String, scale: CGFloat) -> UIImage? {
        autoreleasepool {
            let bundle = Bundle(path: applicationPath)
            return bundle?.bundleIdentifier.flatMap { iconServicesImage($0, scale: scale) }
                ?? bundle.flatMap(bundledIcon)
                ?? iconServicesImage("com.apple.WebSheet", scale: scale)
        }
    }

    private nonisolated static func iconServicesImage(_ bundleIdentifier: String, scale: CGFloat) -> UIImage? {
        let selector = NSSelectorFromString("_applicationIconImageForBundleIdentifier:format:scale:")
        guard let method = class_getClassMethod(UIImage.self, selector) else { return nil }
        let fn = unsafeBitCast(method_getImplementation(method), to: (@convention(c) (AnyObject, Selector, NSString, Int32, CGFloat) -> Unmanaged<UIImage>?).self)
        return fn(UIImage.self, selector, bundleIdentifier as NSString, 1, scale)?.takeUnretainedValue()
    }

    private nonisolated static func bundledIcon(in bundle: Bundle) -> UIImage? {
        let info = bundle.infoDictionary ?? [:]
        let names = (info["CFBundleIconFiles"] as? [String] ?? []) + ["CFBundleIcons", "CFBundleIcons~ipad"].flatMap {
            ((info[$0] as? [String: Any])?["CFBundlePrimaryIcon"] as? [String: Any])?["CFBundleIconFiles"] as? [String] ?? []
        }
        let files = (try? FileManager.default.contentsOfDirectory(atPath: bundle.bundlePath)) ?? []
        for name in names.reversed() {
            let stem = (name as NSString).deletingPathExtension
            for file in files.filter({ $0.hasPrefix(stem) && $0.lowercased().hasSuffix(".png") }).sorted(by: { $0.count > $1.count }) {
                if let image = UIImage(contentsOfFile: bundle.bundlePath + "/" + file) { return image }
            }
        }
        return nil
    }
}
