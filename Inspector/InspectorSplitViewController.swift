import UIKit

final class InspectorSplitViewController: UISplitViewController, UISplitViewControllerDelegate {
    private let model: ProcessListModel
    private let listNavigation: UINavigationController

    init(model: ProcessListModel) {
        self.model = model
        let list = ProcessListViewController(model: model)
        listNavigation = UINavigationController(rootViewController: list)
        super.init(nibName: nil, bundle: nil)
        list.openProcess = { [weak self] row in await self?.open(row) }
        delegate = self
        viewControllers = [listNavigation, makePlaceholder()]
        preferredDisplayMode = .oneBesideSecondary
        minimumPrimaryColumnWidth = 320
        maximumPrimaryColumnWidth = 380
        preferredPrimaryColumnWidthFraction = 0.4
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
    }

    func closeDetail() {
        if isCollapsed { listNavigation.popToRootViewController(animated: true) }
    }

    private func open(_ row: ProcessRow) async {
        let detail = ProcessDetailViewController(row: row, model: model, prepared: await model.prepare(.summary, for: row.record.identity))
        showDetailViewController(UINavigationController(rootViewController: detail), sender: self)
    }

    private func makePlaceholder() -> UINavigationController {
        let controller = UIViewController()
        let view = InspectorUnavailableView(.message(symbolName: "square.stack.3d.up", title: String(localized: "Select a Process"), description: String(localized: "Choose a process on the left to see what it’s up to."), actionTitle: nil))
        view.backgroundColor = .systemGroupedBackground
        controller.view = view
        return UINavigationController(rootViewController: controller)
    }

    func splitViewController(_ splitViewController: UISplitViewController, collapseSecondary secondary: UIViewController, onto primary: UIViewController) -> Bool {
        (secondary as? UINavigationController)?.viewControllers.first?.viewIfLoaded is InspectorUnavailableView
    }

    func splitViewController(_ splitViewController: UISplitViewController, separateSecondaryFrom primary: UIViewController) -> UIViewController? {
        listNavigation.topViewController is UINavigationController ? nil : makePlaceholder()
    }
}
