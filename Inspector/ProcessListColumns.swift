import UIKit

enum ProcessColumn: String, CaseIterable {
    case pid = "PID", cpu = "CPU", memory = "Memory", threads = "Threads", user = "User"
    static let byPriority: [ProcessColumn] = [.cpu, .memory, .pid, .threads, .user]

    var sortOrder: ProcessSortOrder { ProcessSortOrder(rawValue: rawValue)! }
    var title: String {
        switch self {
        case .pid: String(localized: "PID")
        case .cpu: String(localized: "CPU") + "%"
        case .memory: String(localized: "Mem")
        case .threads: String(localized: "Threads")
        case .user: String(localized: "User")
        }
    }
}

final class ProcessListMetrics {
    static let arrowConfiguration = UIImage.SymbolConfiguration(pointSize: 8, weight: .bold)
    static let rowPadding: CGFloat = 8, stackedPadding: CGFloat = 10, lineSpacing: CGFloat = 2

    let isStacked: Bool
    let nameFont, valueFont, titleFont: UIFont
    let iconSize, columnSpacing, rowHeight, titleRowHeight: CGFloat
    let iconSpacing: CGFloat = 10
    private let minimumNameWidth: CGFloat
    private let widths: [ProcessColumn: CGFloat]
    private static var cache: [UIContentSizeCategory: ProcessListMetrics] = [:]

    static func metrics(for category: UIContentSizeCategory) -> ProcessListMetrics {
        let key = category == .unspecified ? UIApplication.shared.preferredContentSizeCategory : category
        if let cached = cache[key] { return cached }
        let metrics = ProcessListMetrics(category: key)
        cache[key] = metrics
        return metrics
    }

    private init(category: UIContentSizeCategory) {
        let traits = UITraitCollection(preferredContentSizeCategory: category)
        isStacked = category.isAccessibilityCategory
        nameFont = .preferredFont(forTextStyle: isStacked ? .body : .subheadline, compatibleWith: traits)
        valueFont = .inspector(.footnote, design: .monospacedDigit, compatibleWith: traits)
        titleFont = .inspector(.caption1, weight: .semibold, compatibleWith: traits)
        iconSize = isStacked ? 36 : 28
        columnSpacing = (valueFont.pointSize * 0.75).rounded()
        minimumNameWidth = (nameFont.pointSize * 5.5).rounded()
        titleRowHeight = ceil(titleFont.lineHeight)
        let valueLine = ceil(valueFont.lineHeight), nameLine = ceil(nameFont.lineHeight)
        rowHeight = isStacked
            ? max(iconSize, nameLine + 2 * (Self.lineSpacing + valueLine)) + 2 * Self.stackedPadding
            : max(iconSize, nameLine, valueLine) + 2 * Self.rowPadding

        let samples: [ProcessColumn: [String]] = [
            .pid: ["88888"], .cpu: [InspectorFormat.percent(8.888)], .threads: ["888"],
            .memory: [(1000 << 20) - (100 << 10), (100 << 30) - (10 << 20), 999 << 10].map(InspectorFormat.memoryColumn),
            .user: ["mobile", "_accessoryd", "UID 8888888888"],
        ]
        let titleFont = self.titleFont, valueFont = self.valueFont
        widths = Dictionary(uniqueKeysWithValues: ProcessColumn.allCases.map { column in
            let heading = Self.headingWidth(column.title, font: titleFont)
            let widest = samples[column, default: []].reduce(heading) { max($0, ceil(($1 as NSString).size(withAttributes: [.font: valueFont]).width)) }
            return (column, column == .user ? max(heading, ceil(widest * 0.8)) : widest)
        })
    }

    static func headingWidth(_ title: String, font: UIFont) -> CGFloat {
        let button = UIButton(type: .system)
        button.titleLabel?.font = font
        button.setPreferredSymbolConfiguration(arrowConfiguration, forImageIn: .normal)
        button.setTitle(title, for: .normal)
        button.setImage(UIImage(systemName: "chevron.down"), for: .normal)
        return ceil(button.intrinsicContentSize.width)
    }

    func width(of column: ProcessColumn) -> CGFloat { widths[column, default: 0] }

    func columnLayout(in content: CGRect, isRightToLeft: Bool) -> (icon: CGRect, name: CGRect, nameColumn: CGRect, columns: [ProcessColumn: CGRect]) {
        func span(_ a: CGFloat, _ b: CGFloat) -> CGRect {
            let w = max(0, b - a)
            return CGRect(x: isRightToLeft ? content.minX + content.maxX - a - w : a, y: content.minY, width: w, height: content.height)
        }
        var remaining = content.width - iconSize - iconSpacing, shown: Set<ProcessColumn> = []
        for column in ProcessColumn.byPriority {
            let needed = width(of: column) + columnSpacing
            guard shown.isEmpty || remaining - needed >= minimumNameWidth else { break }
            remaining -= needed
            shown.insert(column)
        }
        var trailing = content.maxX, columns: [ProcessColumn: CGRect] = [:]
        for column in ProcessColumn.allCases.reversed() where shown.contains(column) {
            let leading = trailing - width(of: column)
            columns[column] = span(leading, trailing)
            trailing = leading - columnSpacing
        }
        return (span(content.minX, content.minX + iconSize), span(content.minX + iconSize + iconSpacing, trailing), span(content.minX, trailing), columns)
    }
}
