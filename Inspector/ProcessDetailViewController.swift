import Combine
import UIKit

typealias PreparedDetail = (snapshot: ProcessDetailSnapshot?, failure: String?)

extension ProcessListModel {
    func prepare(_ kind: ProcessDetailKind, for identity: ProcessIdentity) async -> PreparedDetail {
        do {
            let result = try await details(kind, for: identity)
            let failure: String? = switch result.status {
            case .available, .partial: nil
            case .processExited: String(localized: "This process has ended.")
            case .permissionDenied: String(localized: "This app isn’t allowed to read that (error \(Int(result.errorCode))).")
            case .unsupported: String(localized: "This isn’t available on this device.")
            case .failed: String(localized: "Couldn’t read this data (error \(Int(result.errorCode))).")
            }
            return failure == nil ? (result, nil) : (nil, failure)
        } catch {
            return (nil, InspectorErrorText.describe(error))
        }
    }
}

final class ProcessDetailViewController: UITableViewController {
    private struct Section {
        var title: String?, footer: String? = nil, rows: [Row]
    }

    private enum Row {
        case value(String, String), link(ProcessDetailKind, Int?), text(String)

        var shape: String {
            switch self {
            case .value(let label, _): "v:\(label)"
            case .link(let kind, _): "l:\(kind.rawValue)"
            case .text: "t"
            }
        }
    }

    private var row: ProcessRow!, model: ProcessListModel!
    private var observation: AnyCancellable?
    private var sections: [Section] = []
    private var summary: ProcessDetailSnapshot?, summaryFailure: String?
    private var isSendingSignal = false, isOpeningDetail = false
    private var isExporting = false { didSet { updateOptionsItem() } }

    private var identity: ProcessIdentity { row.record.identity }
    private var liveRow: ProcessRow? { model.row(for: identity) }
    private var record: ProcessRecord { summary?.process ?? row.record }
    private var stats: ProcessRecord { liveRow?.record ?? record }
    private var hasExited: Bool { model.phase == .active && !model.rows.isEmpty && liveRow == nil }

    convenience init(row: ProcessRow, model: ProcessListModel, prepared: PreparedDetail) {
        self.init(style: .insetGrouped)
        (self.row, self.model) = (row, model)
        (summary, summaryFailure) = prepared
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = row.displayName
        navigationItem.largeTitleDisplayMode = .never
        updateOptionsItem()
        tableView.register(DetailLinkCell.self, forCellReuseIdentifier: "link")
        installRefresh { [weak self] in await self?.loadSummary() }
        clearsSelectionOnViewWillAppear = true
        observation = model.changes.sink { [weak self] in self?.render() }
        render()
        if summary == nil, summaryFailure == nil { Task { await loadSummary() } }
    }

    private func render() {
        let next = makeSections()
        let sameShape = next.count == sections.count && zip(next, sections).allSatisfy {
            $0.title == $1.title && $0.footer == $1.footer && $0.rows.map(\.shape) == $1.rows.map(\.shape)
        }
        sections = next
        guard isViewLoaded else { return }
        if sameShape {
            for cell in tableView.visibleCells {
                if let ip = tableView.indexPath(for: cell) { configure(cell, with: sections[ip.section].rows[ip.row]) }
            }
        } else {
            tableView.reloadData()
        }
    }

    private func makeSections() -> [Section] {
        let overviewFooter = hasExited
            ? String(localized: "This process is no longer running.")
            : summaryFailure.map { String(localized: "Couldn’t refresh the details: \($0)") }
        var resourceRows: [Row] = [
            .value(String(localized: "CPU"), InspectorFormat.percent(liveRow?.cpuFraction ?? 0)),
            .value(String(localized: "CPU Time"), InspectorFormat.cpuTime(stats.totalCPUTime, numerator: model.machTimebaseNumerator, denominator: model.machTimebaseDenominator)),
            .value(String(localized: "Memory Footprint"), InspectorFormat.memoryBytes(stats.physicalFootprint)),
            .value(String(localized: "Resident Memory"), InspectorFormat.memoryBytes(stats.residentSize)),
            .value(String(localized: "Virtual Memory"), InspectorFormat.memoryBytes(stats.virtualSize)),
            .value(String(localized: "Disk Reads"), InspectorFormat.dataBytes(stats.diskBytesRead)),
            .value(String(localized: "Disk Writes"), InspectorFormat.dataBytes(stats.diskBytesWritten)),
        ]
        if record.availability.contains(.network) {
            resourceRows += [
                .value(String(localized: "Downloaded"), InspectorFormat.dataBytes(record.networkBytesReceived)),
                .value(String(localized: "Uploaded"), InspectorFormat.dataBytes(record.networkBytesSent)),
            ]
        }
        var result = [
            Section(title: String(localized: "Overview"), footer: overviewFooter, rows: [
                .value(String(localized: "PID"), String(record.pid)),
                .value(String(localized: "PPID"), String(record.parentPID)),
                .value(String(localized: "User"), InspectorFormat.user(record.userID)),
                .value(String(localized: "Priority"), String(record.priority)),
                .value(String(localized: "Sandbox"), InspectorFormat.sandbox(record.sandboxStatus)),
            ]),
            Section(title: String(localized: "More Details"), rows: [
                .link(.threads, stats.availability.contains(.task) ? Int(stats.threadCount) : nil),
                .link(.files, record.availability.contains(.fileDescriptors) ? Int(record.fileDescriptorCount) : nil),
                .link(.ports, record.availability.contains(.ports) ? Int(record.portCount) : nil),
                .link(.modules, nil),
            ]),
            Section(title: String(localized: "Resource Use"), rows: resourceRows),
        ]
        if !record.executablePath.isEmpty { result.append(Section(title: String(localized: "Executable"), rows: [.text(record.executablePath)])) }
        if !record.arguments.isEmpty { result.append(Section(title: String(localized: "Command Line"), rows: [.text(record.arguments.joined(separator: " "))])) }
        if let b = summary?.bundle {
            let rows = [
                (String(localized: "Bundle ID"), b.identifier),
                (String(localized: "Display Name"), b.displayName),
                (String(localized: "Version"), b.version),
                (String(localized: "Requires iOS"), b.minimumOSVersion),
                (String(localized: "SDK"), b.SDKName),
            ].enumerated().compactMap { $0 == 0 || !$1.1.isEmpty ? Row.value($1.0, $1.1) : nil }
            result.append(Section(title: String(localized: "App Bundle"), rows: rows))
        }
        return result
    }

    override func numberOfSections(in tableView: UITableView) -> Int { sections.count }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { sections[section].rows.count }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? { sections[section].title }
    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? { sections[section].footer }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let row = sections[indexPath.section].rows[indexPath.row]
        let cell: UITableViewCell = switch row {
        case .link: tableView.dequeueReusableCell(withIdentifier: "link", for: indexPath)
        case .value: tableView.dequeueReusableCell(withIdentifier: "value") ?? UITableViewCell(style: .value1, reuseIdentifier: "value")
        case .text: tableView.dequeueReusableCell(withIdentifier: "text") ?? UITableViewCell(style: .default, reuseIdentifier: "text")
        }
        configure(cell, with: row)
        return cell
    }

    private func configure(_ cell: UITableViewCell, with row: Row) {
        cell.isAccessibilityElement = true
        switch row {
        case .value(let label, let value):
            cell.selectionStyle = .none
            cell.textLabel?.text = label
            cell.detailTextLabel?.text = value
            cell.detailTextLabel?.textColor = .secondaryLabel
            cell.detailTextLabel?.lineBreakMode = .byTruncatingMiddle
            cell.accessibilityLabel = label
            cell.accessibilityValue = value
            cell.accessibilityHint = String(localized: "Touch and hold to copy")
        case .link(let kind, let count):
            let title = kind.listSpec.title
            (cell as! DetailLinkCell).configure(title: title, count: count)
            cell.accessoryType = .disclosureIndicator
            cell.accessibilityLabel = title
            cell.accessibilityValue = count.map(String.init)
            cell.accessibilityTraits = .button
        case .text(let text):
            cell.selectionStyle = .none
            cell.textLabel?.text = text
            cell.textLabel?.numberOfLines = 0
            cell.textLabel?.font = .inspector(.footnote, design: .monospaced)
            cell.textLabel?.adjustsFontForContentSizeCategory = true
            cell.accessibilityLabel = text
            cell.accessibilityHint = String(localized: "Touch and hold to copy")
        }
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        guard case .link(let kind, _) = sections[indexPath.section].rows[indexPath.row], !isOpeningDetail else { return }
        isOpeningDetail = true
        Task {
            let prepared = await model.prepare(kind, for: identity)
            isOpeningDetail = false
            navigationController?.pushViewController(
                ProcessDetailListViewController(kind: kind, identity: identity, processName: row.displayName, model: model, prepared: prepared),
                animated: true
            )
        }
    }

    override func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
        switch sections[indexPath.section].rows[indexPath.row] {
        case .value(_, let text), .text(let text): .copy(text)
        case .link: nil
        }
    }

    private func loadSummary() async {
        (summary, summaryFailure) = await model.prepare(.summary, for: identity)
        render()
    }

    private lazy var optionsItem = UIBarButtonItem(menuTitle: String(localized: "More Options"), symbolName: "ellipsis") { [weak self] in
        InspectorMenu(sections: self?.optionSections() ?? [])
    }

    private func updateOptionsItem() {
        guard isExporting else {
            navigationItem.rightBarButtonItem = optionsItem
            return
        }
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.startAnimating()
        spinner.isAccessibilityElement = true
        spinner.accessibilityLabel = String(localized: "Exporting…")
        navigationItem.rightBarButtonItem = UIBarButtonItem(customView: spinner).preferringVerticalBar()
    }

    private func optionSections() -> [[InspectorMenuItem]] {
        var result = [[InspectorMenuItem(title: String(localized: "Export as Property List"), symbolName: "square.and.arrow.up") { [weak self] in
            Task { await self?.exportDetails() }
        }]]
        if record.pid > 1 && !hasExited {
            result.append([
                InspectorMenuItem(title: String(localized: "Ask It to Quit"), symbolName: "stop.circle", isDestructive: true, isDisabled: isSendingSignal) { [weak self] in self?.confirm(.terminate) },
                InspectorMenuItem(title: String(localized: "Force Quit"), symbolName: "xmark.octagon", isDestructive: true, isDisabled: isSendingSignal) { [weak self] in self?.confirm(.forceKill) },
            ])
        }
        return result
    }

    private func exportDetails() async {
        isExporting = true
        do {
            let url = try await ProcessExport.export(for: identity, named: "\(row.displayName)-\(record.pid)", using: model)
            isExporting = false
            let share = UIActivityViewController(activityItems: [url], applicationActivities: nil)
            share.completionWithItemsHandler = { _, _, _, _ in ProcessExport.removeExports() }
            share.popoverPresentationController?.barButtonItem = optionsItem
            present(share, animated: true)
        } catch {
            isExporting = false
            presentFailure(title: String(localized: "Couldn’t Export the Details"), message: error.localizedDescription)
        }
    }

    private func confirm(_ signal: InspectorSignal) {
        let kill = signal == .forceKill
        let msg = kill ? String(localized: "This ends the process immediately. Unsaved work can be lost.") : String(localized: "This asks the process to shut down on its own.")
        let action = kill ? String(localized: "Force Quit (SIGKILL)") : String(localized: "Ask It to Quit (SIGTERM)")
        let sheet = UIAlertController(title: String(localized: "Stop \(row.displayName)?"), message: msg, preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: action, style: .destructive) { [weak self] _ in Task { await self?.send(signal) } })
        sheet.addAction(UIAlertAction(title: String(systemLocalized: "Cancel"), style: .cancel))
        sheet.popoverPresentationController?.barButtonItem = optionsItem
        present(sheet, animated: true)
    }

    private func send(_ signal: InspectorSignal) async {
        isSendingSignal = true
        defer { isSendingSignal = false }
        do {
            try await model.sendSignal(signal, to: identity)
            (splitViewController as? InspectorSplitViewController)?.closeDetail()
        } catch {
            presentFailure(title: String(localized: "Couldn’t Send the Signal"), message: InspectorErrorText.describe(error))
        }
    }
}

private final class DetailLinkCell: UITableViewCell {
    private let titleLabel = UILabel()
    private let countLabel = CapsuleLabel()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        titleLabel.font = .preferredFont(forTextStyle: .body)
        titleLabel.numberOfLines = 0
        titleLabel.adjustsFontForContentSizeCategory = true
        countLabel.font = .inspector(.footnote, weight: .semibold, design: .monospacedDigit)
        countLabel.textColor = .secondaryLabel
        countLabel.backgroundColor = .tertiarySystemFill
        countLabel.textAlignment = .center
        countLabel.clipsToBounds = true
        countLabel.adjustsFontForContentSizeCategory = true
        countLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        countLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        let content = UIStackView(arrangedSubviews: [titleLabel, countLabel])
        content.alignment = .center
        content.spacing = 10
        content.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
            content.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 11),
            content.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -11),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(title: String, count: Int?) {
        titleLabel.text = title
        countLabel.text = count.map { NumberFormatter.localizedString(from: NSNumber(value: $0), number: .decimal) }
        countLabel.isHidden = count == nil
    }
}

private final class CapsuleLabel: UILabel {
    override var intrinsicContentSize: CGSize {
        let s = super.intrinsicContentSize
        return CGSize(width: max(s.width, 12) + 16, height: s.height + 4)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.height / 2
    }
}

extension UITableViewController {
    func installRefresh(_ action: @escaping @MainActor () async -> Void) {
        let refresh = UIRefreshControl()
        refresh.addAction(UIAction { [weak refresh] _ in
            Task {
                await action()
                refresh?.endRefreshing()
            }
        }, for: .valueChanged)
        refreshControl = refresh
    }
}

extension UIContextMenuConfiguration {
    static func copy(_ text: String) -> UIContextMenuConfiguration {
        .init(identifier: nil, previewProvider: nil) { _ in
            UIMenu(children: [UIAction(title: String(localized: "Copy"), image: UIImage(systemName: "doc.on.doc")) { _ in UIPasteboard.general.string = text }])
        }
    }
}
