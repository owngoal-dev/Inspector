import UIKit

final class ProcessListHeaderView: UITableViewHeaderFooterView {
    static let reuseIdentifier = "header"

    var sort: (ProcessSortOrder) -> Void = { _ in }
    private let headings: [(order: ProcessSortOrder, column: ProcessColumn?, button: UIButton)] =
        ([(ProcessSortOrder.name, nil as ProcessColumn?)] + ProcessColumn.allCases.map { ($0.sortOrder, Optional($0)) })
            .map { ($0.0, $0.1, UIButton(type: .system)) }
    private var heightConstraint: NSLayoutConstraint!
    private var metrics: ProcessListMetrics?
    private var sortOrder: ProcessSortOrder?
    private var rowInsets: UIEdgeInsets?
    private weak var table: UIView?

    override init(reuseIdentifier: String?) {
        super.init(reuseIdentifier: reuseIdentifier)
        heightConstraint = contentView.layoutMarginsGuide.heightAnchor.constraint(equalToConstant: 0)
        heightConstraint.priority = UILayoutPriority(999)
        heightConstraint.isActive = true
        for (order, column, button) in headings {
            let title = column?.title ?? String(localized: "Name")
            button.setPreferredSymbolConfiguration(ProcessListMetrics.arrowConfiguration, forImageIn: .normal)
            button.setTitle(title, for: .normal)
            button.titleLabel?.lineBreakMode = .byClipping
            button.addAction(UIAction { [weak self] _ in self?.sort(order) }, for: .touchUpInside)
            button.accessibilityLabel = order.label
            button.accessibilityUserInputLabels = [title, order.label]
            contentView.addSubview(button)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(sortOrder: ProcessSortOrder, metrics: ProcessListMetrics) {
        if metrics !== self.metrics {
            self.metrics = metrics
            headings.forEach { $0.button.titleLabel?.font = metrics.titleFont }
            heightConstraint.constant = metrics.titleRowHeight
            setNeedsLayout()
        }
        guard sortOrder != self.sortOrder else { return }
        self.sortOrder = sortOrder
        applySortOrder()
    }

    func alignColumns(to insets: UIEdgeInsets, in table: UIView) {
        guard insets != rowInsets || table !== self.table else { return }
        rowInsets = insets
        self.table = table
        setNeedsLayout()
    }

    override func tintColorDidChange() {
        super.tintColorDidChange()
        applySortOrder()
    }

    private func applySortOrder() {
        for (order, _, button) in headings {
            let isSorted = order == sortOrder
            let isAscending = order == .pid || order == .name || order == .user
            button.setImage(isSorted ? UIImage(systemName: isAscending ? "chevron.up" : "chevron.down", withConfiguration: ProcessListMetrics.arrowConfiguration) : nil, for: .normal)
            button.tintColor = isSorted ? tintColor : .secondaryLabel
            button.accessibilityValue = isSorted ? (isAscending ? String(localized: "Sorted ascending") : String(localized: "Sorted descending")) : nil
            button.accessibilityHint = isSorted ? nil : String(localized: "Sorts the list by this column")
            button.accessibilityTraits = isSorted ? [.button, .selected] : .button
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let metrics else { return }
        var content = contentView.bounds.inset(by: contentView.layoutMargins)
        if let table, let rowInsets {
            let tableBounds = table.convert(table.bounds, to: contentView)
            content.origin.x = tableBounds.minX + rowInsets.left
            content.size.width = max(0, tableBounds.width - rowInsets.left - rowInsets.right)
        }
        let isRTL = effectiveUserInterfaceLayoutDirection == .rightToLeft
        let layout = metrics.columnLayout(in: content, isRightToLeft: isRTL)
        for (_, column, button) in headings {
            let frame = column == nil ? layout.nameColumn : layout.columns[column!]
            button.isHidden = frame == nil
            guard let frame else { continue }
            button.frame = frame
            let isLeading = column == nil
            button.contentHorizontalAlignment = isLeading == isRTL ? .right : .left
            button.semanticContentAttribute = isLeading == isRTL ? .forceLeftToRight : .forceRightToLeft
        }
    }
}
