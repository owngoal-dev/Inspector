import UIKit

final class ProcessDetailListViewController: UITableViewController, UISearchResultsUpdating {
    private var kind: ProcessDetailKind!, identity: ProcessIdentity!, model: ProcessListModel!
    private var processName = "", searchText = ""
    private var columns: [DetailColumn] = [], rows: [DetailRow] = [], rowsByID: [String: DetailRow] = [:]
    private var dataSource: UITableViewDiffableDataSource<Int, String>!
    private var detail: ProcessDetailSnapshot?, failure: String?
    private let loadingIndicator = DelayedLoadingIndicator()
    private var sortOrder: ProcessDetailSortOrder = .name
    private var measuredFooterSpan: (CGFloat, CGFloat, CGFloat) = (0, 0, 0)

    private var sortOrderKey: String { "processDetail.sortOrder.\(kind.rawValue)" }

    convenience init(kind: ProcessDetailKind, identity: ProcessIdentity, processName: String, model: ProcessListModel, prepared: PreparedDetail) {
        self.init(style: .plain)
        (self.kind, self.identity, self.processName, self.model) = (kind, identity, processName, model)
        (detail, failure) = prepared
        columns = ProcessDetailTable.columns(for: kind)
        sortOrder = UserDefaults.standard.string(forKey: sortOrderKey).flatMap(ProcessDetailSortOrder.init(rawValue:)) ?? kind.listSpec.defaultSort
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = kind.listSpec.title
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.rightBarButtonItem = optionsItem

        let search = UISearchController(searchResultsController: nil)
        search.searchResultsUpdater = self
        search.obscuresBackgroundDuringPresentation = false
        search.searchBar.placeholder = kind.listSpec.prompt
        navigationItem.searchController = search
        definesPresentationContext = true

        installRefresh { [weak self] in await self?.load() }
        tableView.register(DetailTableCell.self, forCellReuseIdentifier: "detailRow")
        tableView.register(DetailTableHeaderView.self, forHeaderFooterViewReuseIdentifier: "detailHeader")
        tableView.rowHeight = 44
        tableView.separatorInset = UIEdgeInsets(top: 0, left: ProcessDetailTable.horizontalInset, bottom: 0, right: 0)
        tableView.sectionHeaderTopPadding = 0
        dataSource = UITableViewDiffableDataSource(tableView: tableView) { [weak self] tableView, indexPath, id in
            let cell = tableView.dequeueReusableCell(withIdentifier: "detailRow", for: indexPath)
            if let self, let row = self.rowsByID[id] { (cell as? DetailTableCell)?.configure(columns: self.columns, row: row) }
            cell.accessibilityHint = String(localized: "Shows the full record")
            return cell
        }
        loadingIndicator.onChange = { [weak self] in self?.render() }
        rebuildVisible()
        if detail == nil, failure == nil { Task { await load() } }
    }

    func updateSearchResults(for searchController: UISearchController) {
        let text = searchController.searchBar.text ?? ""
        guard text != searchText else { return }
        searchText = text
        rebuildVisible()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        guard isViewLoaded, traitCollection.preferredContentSizeCategory != previousTraitCollection?.preferredContentSizeCategory else { return }
        columns = ProcessDetailTable.columns(for: kind)
        render()
        tableView.beginUpdates()
        tableView.endUpdates()
    }

    private func selectSort(_ order: ProcessDetailSortOrder) {
        guard order != sortOrder else { return }
        sortOrder = order
        UserDefaults.standard.set(order.rawValue, forKey: sortOrderKey)
        rebuildVisible()
    }

    private func render() {
        if loadingIndicator.holdsContent, !rows.isEmpty { return }
        let showsLoading = loadingIndicator.update(isLoading: failure == nil && detail == nil)
        optionsItem.isEnabled = detail != nil
        var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
        if !rows.isEmpty {
            snapshot.appendSections([0])
            snapshot.appendItems(rows.map(\.id))
        }
        dataSource.apply(snapshot, animatingDifferences: false)
        for case let cell as DetailTableCell in tableView.visibleCells {
            if let id = tableView.indexPath(for: cell).flatMap(dataSource.itemIdentifier(for:)), let row = rowsByID[id] {
                cell.configure(columns: columns, row: row)
            }
        }
        (tableView.headerView(forSection: 0) as? DetailTableHeaderView)?.configure(columns: columns, sort: sortOrder)
        renderFooter()
        if let failure {
            tableView.setUnavailableContent(.message(symbolName: "exclamationmark.triangle", title: String(localized: "Couldn’t Load This"), description: failure, actionTitle: String(localized: "Try Again"))) { [weak self] in
                Task { await self?.load() }
            }
        } else if let detail {
            tableView.setUnavailableContent(
                ProcessDetailRecords.total(in: detail, kind: kind) == 0
                    ? .message(symbolName: "tray", title: String(localized: "Nothing Here Yet"), description: nil, actionTitle: nil)
                    : rows.isEmpty
                        ? .message(symbolName: "magnifyingglass", title: String(localized: "No Results"), description: String(localized: "Nothing matches “\(searchText)”."), actionTitle: nil)
                        : nil
            )
        } else {
            tableView.setUnavailableContent(showsLoading ? .loading(nil) : nil)
        }
    }

    private func rebuildVisible() {
        rows = detail.map { ProcessDetailRecords.rows(in: $0, kind: kind, order: sortOrder, query: searchText) } ?? []
        rowsByID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        render()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if (tableView.bounds.width, tableView.safeAreaInsets.left, tableView.safeAreaInsets.right) != measuredFooterSpan { renderFooter() }
    }

    private func renderFooter() {
        let (totalWidth, left, right) = (tableView.bounds.width, tableView.safeAreaInsets.left, tableView.safeAreaInsets.right)
        measuredFooterSpan = (totalWidth, left, right)
        let inset = ProcessDetailTable.horizontalInset, width = totalWidth - left - right - inset * 2
        let lines: [String] = detail.map { d in
            let total = ProcessDetailRecords.total(in: d, kind: kind)
            return [
                total > 0 ? (rows.count == total ? String(localized: "\(total) in total") : String(localized: "\(rows.count) of \(total) shown")) : nil,
                d.status == .partial ? String(localized: "Some of this couldn’t be read (error \(d.errorCode)).") : nil,
            ].compactMap { $0 }
        } ?? []
        guard width > 0, !lines.isEmpty, !rows.isEmpty else {
            tableView.tableFooterView = nil
            return
        }
        let label = UILabel()
        label.text = lines.joined(separator: "\n")
        label.font = .preferredFont(forTextStyle: .footnote)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .secondaryLabel
        label.numberOfLines = 0
        let height = label.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        let footer = UIView(frame: CGRect(x: 0, y: 0, width: totalWidth, height: height + 24))
        label.frame = CGRect(x: left + inset, y: 12, width: width, height: height)
        label.autoresizingMask = [.flexibleWidth]
        footer.addSubview(label)
        tableView.tableFooterView = footer
    }

    override func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        let header = tableView.dequeueReusableHeaderFooterView(withIdentifier: "detailHeader") as? DetailTableHeaderView
        header?.configure(columns: columns, sort: sortOrder)
        header?.selectOrder = { [weak self] in self?.selectSort($0) }
        return header
    }

    override func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat {
        ceil(UIFont.inspector(.caption1, weight: .semibold).lineHeight) + 16
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        guard let row = dataSource.itemIdentifier(for: indexPath).flatMap({ rowsByID[$0] }) else { return }
        let sheet = UINavigationController(rootViewController: RowInspectionViewController(row: row) { [weak self] in
            if let ip = self?.tableView.indexPathForSelectedRow { self?.tableView.deselectRow(at: ip, animated: true) }
        })
        sheet.sheetPresentationController?.detents = [.medium(), .large()]
        present(sheet, animated: true)
    }

    private func load() async {
        failure = nil
        (detail, failure) = await model.prepare(kind, for: identity)
        rebuildVisible()
    }

    private lazy var optionsItem = UIBarButtonItem(menuTitle: String(localized: "More Options"), symbolName: "ellipsis") { [weak self] in
        InspectorMenu(sections: [[
            InspectorMenuItem(title: String(localized: "Share"), symbolName: "square.and.arrow.up", isDisabled: self?.rows.isEmpty ?? true) { self?.share() },
        ]])
    }

    private func share() {
        let title = kind.listSpec.title
        let item = DetailShareItem(ProcessDetailRecords.exportText(title: title, process: processName, rows: rows), subject: "\(title) — \(processName)")
        let share = UIActivityViewController(activityItems: [item], applicationActivities: nil)
        share.popoverPresentationController?.barButtonItem = optionsItem
        present(share, animated: true)
    }
}

private final class RowInspectionViewController: UITableViewController {
    private var row: DetailRow!
    private var onDismiss: (() -> Void)?

    convenience init(row: DetailRow, onDismiss: @escaping () -> Void) {
        self.init(style: .insetGrouped)
        (self.row, self.onDismiss) = (row, onDismiss)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = row.title
        navigationItem.largeTitleDisplayMode = .never
        let copy = UIBarButtonItem(primaryAction: UIAction(title: String(localized: "Copy"), image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in
            UIPasteboard.general.string = self?.row.inspectionText
        })
        copy.accessibilityLabel = copy.title
        navigationItem.leftBarButtonItem = copy
        navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in self?.dismiss(animated: true) })
        tableView.allowsSelection = false
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard isBeingDismissed || navigationController?.isBeingDismissed == true || navigationController?.presentingViewController == nil,
              let onDismiss else { return }
        self.onDismiss = nil
        onDismiss()
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { row.fields.count }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "field") ?? UITableViewCell(style: .subtitle, reuseIdentifier: "field")
        let field = row.fields[indexPath.row]
        cell.textLabel?.text = field.label
        cell.textLabel?.font = .preferredFont(forTextStyle: .caption1)
        cell.textLabel?.textColor = .secondaryLabel
        cell.textLabel?.adjustsFontForContentSizeCategory = true
        cell.detailTextLabel?.text = field.value
        cell.detailTextLabel?.font = field.isMonospaced ? .inspector(.callout, design: .monospaced) : .preferredFont(forTextStyle: .callout)
        cell.detailTextLabel?.textColor = .label
        cell.detailTextLabel?.numberOfLines = 0
        cell.detailTextLabel?.adjustsFontForContentSizeCategory = true
        cell.isAccessibilityElement = true
        cell.accessibilityLabel = field.label
        cell.accessibilityValue = field.value
        return cell
    }

    override func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
        .copy(row.fields[indexPath.row].value)
    }
}

private final class DetailShareItem: NSObject, UIActivityItemSource {
    let text: String, subject: String
    init(_ text: String, subject: String) { (self.text, self.subject) = (text, subject) }
    func activityViewControllerPlaceholderItem(_ c: UIActivityViewController) -> Any { text }
    func activityViewController(_ c: UIActivityViewController, itemForActivityType t: UIActivity.ActivityType?) -> Any? { text }
    func activityViewController(_ c: UIActivityViewController, subjectForActivityType t: UIActivity.ActivityType?) -> String { subject }
}
