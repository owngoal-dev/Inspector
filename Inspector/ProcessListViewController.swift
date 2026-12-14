import Combine
import UIKit

final class ProcessListViewController: UITableViewController, UISearchResultsUpdating {
    var openProcess: (ProcessRow) async -> Void = { _ in }

    private let model: ProcessListModel
    private let creditsView = ProcessListCreditsView()
    private let connectingIndicator = DelayedLoadingIndicator()
    private var observation: AnyCancellable?
    private var dataSource: ProcessListDataSource!
    private var shownIdentities: [ProcessIdentity] = []
    private var selectedIdentity: ProcessIdentity?
    private var isOpeningProcess = false
    private lazy var metrics = ProcessListMetrics.metrics(for: traitCollection.preferredContentSizeCategory)
    private lazy var titleView = NavigationTitleView(title: title ?? "")
    private var columnInsets: UIEdgeInsets?
    private var appliedSidebarAppearance, renderedPausedState: Bool?

    init(model: ProcessListModel) {
        self.model = model
        super.init(style: .plain)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Inspector")
        navigationItem.largeTitleDisplayMode = .never
        if #unavailable(iOS 26.0) { navigationItem.titleView = titleView }
        navigationItem.leftBarButtonItem = statsItem
        navigationItem.rightBarButtonItems = [liveUpdatesItem, actionsItem]

        let search = UISearchController(searchResultsController: nil)
        search.searchResultsUpdater = self
        search.obscuresBackgroundDuringPresentation = false
        search.searchBar.placeholder = String(localized: "Search by name or PID")
        navigationItem.searchController = search
        definesPresentationContext = true

        clearsSelectionOnViewWillAppear = false
        tableView.register(ProcessRowCell.self, forCellReuseIdentifier: ProcessRowCell.reuseIdentifier)
        tableView.estimatedRowHeight = metrics.rowHeight
        tableView.sectionHeaderTopPadding = 0
        dataSource = ProcessListDataSource(tableView: tableView) { [weak self] tableView, indexPath, identity in
            let cell = tableView.dequeueReusableCell(withIdentifier: ProcessRowCell.reuseIdentifier, for: indexPath) as! ProcessRowCell
            if let self {
                cell.didLayout = { [weak self] in self?.alignColumnHeadings(with: $0) }
                if let row = model.row(for: identity) { cell.configure(with: row, metrics: metrics) }
            }
            return cell
        }
        observation = model.changes.sink { [weak self] in self?.render() }
        connectingIndicator.onChange = { [weak self] in self?.render() }
        render()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        guard splitViewController?.isCollapsed ?? true else { return }
        selectedIdentity = nil
        if let selected = tableView.indexPathForSelectedRow { tableView.deselectRow(at: selected, animated: animated) }
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        let isSidebar = usesSidebarAppearance
        guard isSidebar != appliedSidebarAppearance else { return }
        appliedSidebarAppearance = isSidebar
        tableView.backgroundColor = isSidebar ? .clear : .systemBackground
        tableView.visibleCells.forEach { style($0, isSidebar: isSidebar) }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard tableView.tableFooterView === creditsView else { return }
        let last = tableView.numberOfSections - 1
        let gap = last < 0 ? 0 : tableView.rectForFooter(inSection: last).height
        if creditsView.fit(width: tableView.bounds.width, sectionGap: gap) { tableView.tableFooterView = creditsView }
    }

    private var usesSidebarAppearance: Bool {
        guard #available(iOS 26.0, *) else { return false }
        return splitViewController?.isCollapsed == false
    }

    private func style(_ cell: UITableViewCell, isSidebar: Bool) {
        cell.backgroundColor = isSidebar ? .clear : .systemBackground
        guard isSidebar != (cell.selectedBackgroundView?.tag == 1) else { return }
        let view = isSidebar ? UIView() : nil
        view?.tag = 1
        view?.backgroundColor = .tertiarySystemFill
        view?.layer.cornerRadius = 12
        view?.layer.cornerCurve = .continuous
        cell.selectedBackgroundView = view
    }

    override func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        style(cell, isSidebar: usesSidebarAppearance)
    }

    func updateSearchResults(for searchController: UISearchController) { model.searchText = searchController.searchBar.text ?? "" }

    private func render() {
        if connectingIndicator.holdsContent, !model.visibleRows.isEmpty { return }
        let identities = model.visibleRows.map(\.id)
        if identities != shownIdentities {
            shownIdentities = identities
            var snapshot = NSDiffableDataSourceSnapshot<Int, ProcessIdentity>()
            if !identities.isEmpty {
                snapshot.appendSections([0])
                snapshot.appendItems(identities)
            }
            dataSource.apply(snapshot, animatingDifferences: false)
            if let selectedIdentity, let indexPath = dataSource.indexPath(for: selectedIdentity), tableView.indexPathForSelectedRow != indexPath {
                tableView.selectRow(at: indexPath, animated: false, scrollPosition: .none)
            }
        }
        for case let cell as ProcessRowCell in tableView.visibleCells {
            if let ip = tableView.indexPath(for: cell), let id = dataSource.itemIdentifier(for: ip), let row = model.row(for: id) {
                cell.configure(with: row, metrics: metrics)
            }
        }
        if let header = tableView.headerView(forSection: 0) as? ProcessListHeaderView { configure(header) }
        renderSubtitle()
        statsItem.isEnabled = !model.rows.isEmpty
        renderLiveUpdatesItem()
        tableView.tableFooterView = model.rows.isEmpty ? UIView() : creditsView
        renderOverlay()
    }

    private func renderOverlay() {
        let showsConnecting = connectingIndicator.update(isLoading: model.rows.isEmpty && (model.phase == .connecting || model.phase == .active))
        switch model.phase {
        case .connecting where model.rows.isEmpty, .active where model.rows.isEmpty:
            tableView.setUnavailableContent(showsConnecting ? .loading(String(localized: "Connecting to the inspector service…")) : nil)
        case .failed(let message):
            tableView.setUnavailableContent(.message(symbolName: "bolt.slash", title: String(localized: "Can’t Connect"), description: message, actionTitle: String(localized: "Try Again"))) { [weak self] in self?.model.start() }
        case .active where !model.rows.isEmpty && model.visibleRows.isEmpty:
            tableView.setUnavailableContent(model.searchText.isEmpty
                ? .message(symbolName: "line.3.horizontal.decrease.circle", title: String(localized: "Nothing to Show"), description: String(localized: "No process matches the “\(model.scopeFilter.label)” filter right now."), actionTitle: nil)
                : .message(symbolName: "magnifyingglass", title: String(localized: "No Results"), description: String(localized: "No processes match “\(model.searchText)”."), actionTitle: nil))
        default:
            tableView.setUnavailableContent(nil)
        }
    }

    private func renderSubtitle() {
        let total = model.rows.count, visible = model.visibleRows.count
        let subtitle: String? = total == 0 ? nil : [
            visible == total ? String(localized: "\(total) processes") : String(localized: "\(visible) of \(total) processes"),
            model.scopeFilter != .all ? model.scopeFilter.label : nil,
            model.isPaused ? String(localized: "Paused") : nil,
        ].compactMap { $0 }.joined(separator: " · ")
        if #available(iOS 26.0, *) {
            if navigationItem.subtitle != subtitle { navigationItem.subtitle = subtitle }
        } else {
            titleView.setSubtitle(subtitle)
        }
    }

    override func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        let id = ProcessListHeaderView.reuseIdentifier
        let header = tableView.dequeueReusableHeaderFooterView(withIdentifier: id) as? ProcessListHeaderView ?? ProcessListHeaderView(reuseIdentifier: id)
        header.sort = { [weak self] in self?.model.sortOrder = $0 }
        configure(header)
        return header
    }

    override func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat { metrics.isStacked ? .leastNonzeroMagnitude : UITableView.automaticDimension }
    override func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat { metrics.rowHeight }

    private func configure(_ header: ProcessListHeaderView) {
        header.configure(sortOrder: model.sortOrder, metrics: metrics)
        header.isHidden = metrics.isStacked
        if let columnInsets { header.alignColumns(to: columnInsets, in: tableView) }
    }

    private func alignColumnHeadings(with cell: ProcessRowCell) {
        guard !tableView.isEditing, cell.window != nil else { return }
        let content = cell.contentView.convert(cell.columnsRect, to: tableView)
        let insets = UIEdgeInsets(top: 0, left: content.minX - tableView.bounds.minX, bottom: 0, right: tableView.bounds.maxX - content.maxX)
        guard insets != columnInsets else { return }
        columnInsets = insets
        (tableView.headerView(forSection: 0) as? ProcessListHeaderView)?.alignColumns(to: insets, in: tableView)
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        let category = traitCollection.preferredContentSizeCategory
        guard isViewLoaded, category != previousTraitCollection?.preferredContentSizeCategory else { return }
        let next = ProcessListMetrics.metrics(for: category)
        guard next !== metrics else { return }
        metrics = next
        tableView.estimatedRowHeight = next.rowHeight
        render()
        tableView.beginUpdates()
        tableView.endUpdates()
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        guard let identity = dataSource.itemIdentifier(for: indexPath), let row = model.row(for: identity) else { return }
        guard !isOpeningProcess else {
            if identity != selectedIdentity { tableView.deselectRow(at: indexPath, animated: false) }
            return
        }
        isOpeningProcess = true
        selectedIdentity = identity
        Task {
            await openProcess(row)
            isOpeningProcess = false
        }
    }

    override func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard let id = dataSource.itemIdentifier(for: indexPath), let row = model.row(for: id), row.record.pid > 1 else { return nil }
        return UISwipeActionsConfiguration(actions: [UIContextualAction(style: .destructive, title: String(localized: "Stop")) { [weak self] _, view, done in
            self?.confirmSignal(for: row, from: view)
            done(false)
        }])
    }

    private func confirmSignal(for target: ProcessRow, from sourceView: UIView) {
        let sheet = UIAlertController(
            title: String(localized: "Stop \(target.displayName)?"),
            message: String(localized: "“Ask It to Quit” lets the process shut down on its own. “Force Quit” ends it right away, so unsaved work can be lost."),
            preferredStyle: .actionSheet
        )
        for (title, signal) in [(String(localized: "Ask It to Quit (SIGTERM)"), InspectorSignal.terminate), (String(localized: "Force Quit (SIGKILL)"), .forceKill)] {
            sheet.addAction(UIAlertAction(title: title, style: .destructive) { [weak self] _ in
                Task {
                    do { try await self?.model.sendSignal(signal, to: target.id) } catch {
                        self?.presentFailure(title: String(localized: "Couldn’t Send the Signal"), message: InspectorErrorText.describe(error))
                    }
                }
            })
        }
        sheet.addAction(UIAlertAction(title: String(systemLocalized: "Cancel"), style: .cancel))
        sheet.popoverPresentationController?.sourceView = sourceView
        sheet.popoverPresentationController?.sourceRect = sourceView.bounds
        present(sheet, animated: true)
    }

    private lazy var statsItem = UIBarButtonItem(
        menuTitle: String(localized: "System Stats"),
        symbolName: {
            if #available(iOS 17.0, *) { return "gauge.with.needle" }
            return "gauge"
        }()
    ) { [weak self] in
        guard let self else { return InspectorMenu(sections: []) }
        let cores = Int(model.system.activeProcessorCount), totalMem = model.system.physicalMemory, freeMem = model.system.freeMemory
        let usedMem = totalMem > freeMem ? totalMem - freeMem : 0
        func stat(_ title: String, _ value: String, _ symbol: String) -> InspectorMenuItem {
            InspectorMenuItem(title: title, value: value, symbolName: symbol) { UIPasteboard.general.string = "\(title): \(value)" }
        }
        return InspectorMenu(sections: [[
            stat(cores > 0 ? "\(String(localized: "CPU")) (\(String(localized: "\(cores) cores")))" : String(localized: "CPU"), InspectorFormat.percent(model.totalCPUFraction), "cpu"),
            stat(String(localized: "Memory"), String(localized: "\(InspectorFormat.memoryBytes(usedMem)) of \(InspectorFormat.memoryBytes(totalMem))"), "memorychip"),
            stat(String(localized: "Processes"), String(localized: "\(model.rows.count) processes, \(Int(model.system.totalThreadCount)) threads"), "square.stack.3d.up"),
            stat(String(localized: "Up and Running"), InspectorFormat.duration(model.uptimeNanoseconds), "clock"),
        ]])
    }

    private lazy var liveUpdatesButton: UIButton = {
        let button = UIButton(type: .system)
        button.frame = CGRect(x: 0, y: 0, width: 36, height: 36)
        button.widthAnchor.constraint(equalToConstant: 36).isActive = true
        button.addAction(UIAction { [weak self] _ in self?.model.isPaused.toggle() }, for: .touchUpInside)
        return button
    }()

    private lazy var liveUpdatesItem: UIBarButtonItem = {
        let item = UIBarButtonItem(customView: liveUpdatesButton).preferringVerticalBar()
        if #available(iOS 27.0, *) { item.visibilityPriority = .high }
        return item
    }()

    private lazy var actionsItem = UIBarButtonItem(menuTitle: String(localized: "Sort and Filter"), symbolName: "line.3.horizontal.decrease") { [weak self] in
        guard let self else { return InspectorMenu(sections: []) }
        let model = model
        func choice<T: CaseIterable & Equatable>(_ title: String, symbol: String, current: T, label: (T) -> String, select: @escaping (T) -> Void) -> InspectorMenuItem {
            InspectorMenuItem(title: title, value: label(current), symbolName: symbol, children: T.allCases.map { option in InspectorMenuItem(title: label(option), isOn: option == current) { select(option) } })
        }
        return InspectorMenu(sections: [[
            choice(String(localized: "Sort By"), symbol: "arrow.up.arrow.down", current: model.sortOrder, label: \.label) { model.sortOrder = $0 },
            choice(String(localized: "Show"), symbol: "line.3.horizontal.decrease.circle", current: model.scopeFilter, label: \.label) { model.scopeFilter = $0 },
            choice(String(localized: "Refresh Interval"), symbol: "timer", current: model.refreshInterval, label: \.label) { model.refreshInterval = $0 },
        ]])
    }

    private func renderLiveUpdatesItem() {
        let isPaused = model.isPaused
        guard isPaused != renderedPausedState else { return }
        renderedPausedState = isPaused
        let image = UIImage(systemName: isPaused ? "pause.fill" : "dot.radiowaves.left.and.right")
        let title = isPaused ? String(localized: "Resume Live Updates") : String(localized: "Pause Live Updates")
        liveUpdatesButton.setImage(image, for: .normal)
        liveUpdatesButton.tintColor = isPaused ? .systemYellow : .systemGreen
        liveUpdatesButton.accessibilityLabel = title
        liveUpdatesButton.accessibilityTraits = isPaused ? [.button, .selected] : .button
        liveUpdatesItem.title = title
        if #available(iOS 16.0, *) {
            liveUpdatesItem.menuRepresentation = UIAction(title: title, image: image) { [weak self] _ in self?.model.isPaused.toggle() }
        }
    }
}

extension UIViewController {
    func presentFailure(title: String, message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "OK"), style: .cancel))
        present(alert, animated: true)
    }
}

private final class NavigationTitleView: UIStackView {
    private let titleLabel: UILabel
    private let subtitleLabel = UILabel(font: .systemFont(ofSize: 12), color: .secondaryLabel, alignment: .center)

    func setSubtitle(_ text: String?) {
        guard text != subtitleLabel.text else { return }
        subtitleLabel.text = text
        subtitleLabel.isHidden = text == nil
        accessibilityLabel = [titleLabel.text, text].compactMap { $0 }.joined(separator: ", ")
    }

    init(title: String) {
        titleLabel = UILabel(title, font: .systemFont(ofSize: 17, weight: .semibold), alignment: .center)
        super.init(frame: .zero)
        axis = .vertical
        alignment = .center
        subtitleLabel.isHidden = true
        for label in [titleLabel, subtitleLabel] {
            label.lineBreakMode = .byTruncatingTail
            addArrangedSubview(label)
        }
        isAccessibilityElement = true
        accessibilityTraits = .header
        accessibilityLabel = title
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}

private final class ProcessListDataSource: UITableViewDiffableDataSource<Int, ProcessIdentity> {
    override func tableView(_ tableView: UITableView, canEditRowAt indexPath: IndexPath) -> Bool { true }
}

private final class ProcessListCreditsView: UIView {
    private static let padding: CGFloat = 12
    private var bottomPadding: NSLayoutConstraint!
    private var lastFit: (CGFloat, CGFloat, UIContentSizeCategory)?

    init() {
        super.init(frame: .zero)
        let credit = UIButton(type: .system)
        credit.setTitle(String(localized: "Made with ❤️ by OwnGoal Studio"), for: .normal)
        credit.setTitleColor(.label, for: .normal)
        credit.titleLabel?.font = .preferredFont(forTextStyle: .footnote)
        credit.titleLabel?.adjustsFontForContentSizeCategory = true
        credit.addAction(UIAction { _ in if let url = URL(string: "https://owngoal.dev") { UIApplication.shared.open(url) } }, for: .touchUpInside)
        credit.accessibilityHint = String(localized: "Opens the OwnGoal Studio website")

        let version = UILabel(InspectorFormat.appVersion, font: .inspector(.footnote, design: .monospacedDigit), color: .secondaryLabel)
        let stack = UIStackView(spacing: 2, views: [credit, version])
        stack.alpha = 0.5
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        bottomPadding = bottomAnchor.constraint(equalTo: stack.bottomAnchor, constant: Self.padding)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: safeAreaLayoutGuide.centerXAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: safeAreaLayoutGuide.leadingAnchor, constant: Self.padding),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: Self.padding),
            bottomPadding,
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func fit(width: CGFloat, sectionGap: CGFloat) -> Bool {
        let size = traitCollection.preferredContentSizeCategory
        guard width > 0, lastFit.map({ $0 != (width, sectionGap, size) }) ?? true else { return false }
        lastFit = (width, sectionGap, size)
        bottomPadding.constant = Self.padding + sectionGap
        let height = systemLayoutSizeFitting(CGSize(width: width, height: UIView.layoutFittingCompressedSize.height), withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel).height
        guard height != frame.height || width != frame.width else { return false }
        frame.size = CGSize(width: width, height: height)
        return true
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.preferredContentSizeCategory != previousTraitCollection?.preferredContentSizeCategory { superview?.setNeedsLayout() }
    }
}
