import UIKit

struct DetailColumn {
    let order: ProcessDetailSortOrder
    let title: String
    var width: CGFloat? = nil
    var isTrailing = false
    var font: UIFont = .preferredFont(forTextStyle: .footnote)
    var lineBreakMode: NSLineBreakMode = .byTruncatingTail
}

enum ProcessDetailTable {
    static let columnSpacing: CGFloat = 8
    static let horizontalInset: CGFloat = 16

    static func columns(for kind: ProcessDetailKind) -> [DetailColumn] {
        let mono = UIFont.inspector(.footnote, design: .monospaced)
        let num = UIFont.inspector(.footnote, design: .monospacedDigit)
        let headingFont = UIFont.inspector(.caption1, weight: .semibold)
        let defs: [DetailColumn] = switch kind {
        case .summary: []
        case .threads: [
            .init(order: .name, title: String(localized: "Thread")),
            .init(order: .state, title: String(localized: "State"), width: 80),
            .init(order: .priority, title: String(localized: "Pri"), width: 34, isTrailing: true, font: num),
            .init(order: .cpu, title: String(localized: "CPU") + "%", width: ProcessListMetrics.metrics(for: .unspecified).width(of: .cpu), isTrailing: true, font: num),
        ]
        case .files: [
            .init(order: .name, title: String(localized: "File"), lineBreakMode: .byTruncatingHead),
            .init(order: .fileKind, title: String(localized: "Kind"), width: 56),
            .init(order: .descriptor, title: String(localized: "FD"), width: 34, isTrailing: true, font: num),
        ]
        case .ports: [
            .init(order: .port, title: String(localized: "Port"), width: 66, font: mono),
            .init(order: .rights, title: String(localized: "Rights")),
            .init(order: .references, title: String(localized: "Refs"), width: 38, isTrailing: true, font: num),
        ]
        case .modules: [
            .init(order: .name, title: String(localized: "Module")),
            .init(order: .address, title: String(localized: "Address"), width: 92, font: mono),
            .init(order: .size, title: String(localized: "Size"), width: 58, isTrailing: true, font: num),
            .init(order: .references, title: String(localized: "Ref"), width: 38, isTrailing: true, font: num),
        ]
        }
        return defs.map { col in
            var col = col
            col.width = col.width.map { max($0, ProcessListMetrics.headingWidth(col.title, font: headingFont)) }
            return col
        }
    }

    static func sync<V: UIView>(_ views: inout [V], old: inout [DetailColumn], to new: [DetailColumn], in parent: UIView, make: (Int, DetailColumn) -> V) {
        if new.map(\.order) != old.map(\.order) {
            views.forEach { $0.removeFromSuperview() }
            views = new.enumerated().map { i, col in
                let view = make(i, col)
                parent.addSubview(view)
                return view
            }
        }
        old = new
    }

    static func layout<V: UIView>(_ views: [V], columns: [DetailColumn], in bounds: CGRect, direction: UIUserInterfaceLayoutDirection, apply: (V, Bool) -> Void) {
        let available = bounds.width - horizontalInset * 2 - columnSpacing * CGFloat(max(columns.count - 1, 0))
        let flexible = max(available - columns.reduce(0) { $0 + ($1.width ?? 0) }, 0)
        var x = bounds.minX + horizontalInset
        for (view, col) in zip(views, columns) {
            let width = col.width ?? flexible
            let origin = direction == .rightToLeft ? bounds.maxX - x - width + bounds.minX : x
            view.frame = CGRect(x: origin, y: bounds.minY, width: width, height: bounds.height)
            apply(view, col.isTrailing != (direction == .rightToLeft))
            x += width + columnSpacing
        }
    }
}

final class DetailTableHeaderView: UITableViewHeaderFooterView {
    var selectOrder: (ProcessDetailSortOrder) -> Void = { _ in }
    private var columns: [DetailColumn] = []
    private var buttons: [UIButton] = []

    func configure(columns: [DetailColumn], sort: ProcessDetailSortOrder) {
        ProcessDetailTable.sync(&buttons, old: &self.columns, to: columns, in: contentView) { _, col in
            let button = UIButton(type: .system)
            button.setPreferredSymbolConfiguration(ProcessListMetrics.arrowConfiguration, forImageIn: .normal)
            button.titleLabel?.font = .inspector(.caption1, weight: .semibold)
            button.titleLabel?.adjustsFontForContentSizeCategory = true
            button.titleLabel?.lineBreakMode = .byTruncatingTail
            button.addAction(UIAction { [weak self] _ in self?.selectOrder(col.order) }, for: .touchUpInside)
            return button
        }
        for (button, column) in zip(buttons, columns) {
            let isSorted = sort == column.order
            let arrow = isSorted ? UIImage(systemName: sort.isAscending ? "chevron.up" : "chevron.down", withConfiguration: ProcessListMetrics.arrowConfiguration) : nil
            button.setTitle(column.title, for: .normal)
            button.setImage(arrow, for: .normal)
            button.tintColor = isSorted ? tintColor : .secondaryLabel
            button.accessibilityLabel = column.order.label
            button.accessibilityUserInputLabels = [column.title, column.order.label]
            button.accessibilityValue = isSorted ? (sort.isAscending ? String(localized: "Sorted ascending") : String(localized: "Sorted descending")) : nil
            button.accessibilityHint = isSorted ? nil : String(localized: "Sorts the list by this column")
            button.accessibilityTraits = isSorted ? [.button, .selected] : .button
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        ProcessDetailTable.layout(buttons, columns: columns, in: contentView.bounds, direction: effectiveUserInterfaceLayoutDirection) { button, isRight in
            button.contentHorizontalAlignment = isRight ? .right : .left
            button.semanticContentAttribute = isRight ? .forceLeftToRight : .forceRightToLeft
        }
    }
}

final class DetailTableCell: UITableViewCell {
    private var columns: [DetailColumn] = []
    private var labels: [UILabel] = []

    func configure(columns: [DetailColumn], row: DetailRow) {
        ProcessDetailTable.sync(&labels, old: &self.columns, to: columns, in: contentView) { index, column in
            let label = UILabel()
            label.font = column.font
            label.adjustsFontForContentSizeCategory = true
            label.textColor = index == 0 ? .label : .secondaryLabel
            label.lineBreakMode = column.lineBreakMode
            return label
        }
        setNeedsLayout()
        for (index, label) in labels.enumerated() { label.text = index < row.cells.count ? row.cells[index] : "" }
        isAccessibilityElement = true
        accessibilityLabel = zip(columns, row.cells).compactMap { column, value in
            let full = column.order == .size ? (row.fields.first { $0.label == column.order.label }?.value ?? value) : value
            let spoken = column.order == .cpu && !full.isEmpty ? "\(full)%" : full
            return spoken.isEmpty ? nil : "\(column.order.label), \(spoken)"
        }.joined(separator: ", ")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        ProcessDetailTable.layout(labels, columns: columns, in: contentView.bounds, direction: effectiveUserInterfaceLayoutDirection) {
            $0.textAlignment = $1 ? .right : .left
        }
    }
}
