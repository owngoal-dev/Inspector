import Combine
import UIKit

final class AppDelegate: UIResponder, UIApplicationDelegate {
    private var isUpdatePending = false

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        watchExecutable()
        return true
    }

    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: nil, sessionRole: session.role)
        config.delegateClass = SceneDelegate.self
        return config
    }

    private func watchExecutable() {
        guard let path = Bundle.main.executablePath else { return }
        let fd = open(path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.delete, .link], queue: .main)
        let check = { [weak self] in
            var status = stat()
            guard !source.isCancelled, fstat(fd, &status) == 0, status.st_nlink == 0 else { return }
            source.cancel()
            guard let self else { return }
            self.isUpdatePending = true
            let window = UIApplication.shared.connectedScenes.first { $0.activationState == .foregroundActive }
                .flatMap { ($0.delegate as? SceneDelegate)?.window }
            self.presentUpdateNoticeIfPending(in: window)
        }
        source.setEventHandler(handler: check)
        source.setRegistrationHandler(handler: check)
        source.setCancelHandler { close(fd) }
        source.resume()
    }

    func presentUpdateNoticeIfPending(in window: UIWindow?) {
        guard isUpdatePending, var presenter = window?.rootViewController else { return }
        while let presented = presenter.presentedViewController { presenter = presented }
        isUpdatePending = false
        let alert = UIAlertController(
            title: String(localized: "Inspector Was Updated or Removed"),
            message: String(localized: "This copy is no longer installed. Quit it and open Inspector again to continue."),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: String(localized: "Later"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Quit Inspector"), style: .default) { _ in
            let app = UIApplication.shared, task = app.beginBackgroundTask()
            app.perform(#selector(NSXPCConnection.suspend))
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                app.endBackgroundTask(task)
                exit(EXIT_SUCCESS)
            }
        })
        presenter.present(alert, animated: true)
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private let model = ProcessListModel()
    private var contentObservation: AnyCancellable?
    private var revealDeadline: Task<Void, Never>?
    private var hasRevealed = false

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let placeholder = UIViewController()
        placeholder.view.backgroundColor = .systemBackground
        let mark = UIImageView(image: UIImage(named: "LaunchIcon"))
        mark.contentMode = .scaleAspectFit
        mark.translatesAutoresizingMaskIntoConstraints = false
        placeholder.view.addSubview(mark)
        NSLayoutConstraint.activate([
            mark.centerXAnchor.constraint(equalTo: placeholder.view.centerXAnchor),
            mark.centerYAnchor.constraint(equalTo: placeholder.view.centerYAnchor),
            mark.widthAnchor.constraint(equalToConstant: 96),
            mark.heightAnchor.constraint(equalToConstant: 96),
        ])
        let window = UIWindow(windowScene: windowScene)
        window.rootViewController = placeholder
        window.makeKeyAndVisible()
        self.window = window
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        model.start()
        guard !hasRevealed else { return }
        contentObservation = model.changes.sink { [weak self] in
            guard let self else { return }
            if !model.rows.isEmpty { reveal() } else if case .failed = model.phase { reveal() }
        }
        revealDeadline = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if !Task.isCancelled { self?.reveal() }
        }
    }

    func sceneDidEnterBackground(_ scene: UIScene) { model.stop() }

    private func reveal() {
        guard !hasRevealed, let window else { return }
        hasRevealed = true
        contentObservation = nil
        revealDeadline?.cancel()
        revealDeadline = nil
        let list = InspectorSplitViewController(model: model)
        let finish = { (UIApplication.shared.delegate as? AppDelegate)?.presentUpdateNoticeIfPending(in: window) }
        if UIAccessibility.isReduceMotionEnabled {
            window.rootViewController = list
            finish()
        } else {
            UIView.transition(with: window, duration: 0.3, options: .transitionCrossDissolve, animations: {
                window.rootViewController = list
            }, completion: { _ in finish() })
        }
    }
}
