import UIKit

do {
    if let bundleIdentifier = Bundle.main.bundleIdentifier,
       let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first {
        try SceneRestorationReset.removeSavedState(in: library, bundleIdentifier: bundleIdentifier)
    }
} catch {
    NSLog("Could not clear Inspector scene restoration: %@", String(describing: error))
}

UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, NSStringFromClass(AppDelegate.self))
