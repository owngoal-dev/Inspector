import UIKit

final class ProcessRowCell: UITableViewCell {
    static let reuseIdentifier = "process"

    var didLayout: (ProcessRowCell) -> Void = { _ in }
    var columnsRect: CGRect { contentView.bounds.inset(by: contentView.layoutMargins) }

    private let iconView = ProcessApplicationIconView()
    private let nameLabel = UILabel()
    private let labels: [ProcessColumn: UILabel] = Dictionary(uniqueKeysWithValues: ProcessColumn.allCases.map { column in
        let label = UILabel()
        if column == .user {
            label.lineBreakMode = .byTruncatingTail
        } else {
            label.adjustsFontSizeToFitWidth = true
            label.minimumScaleFactor = 0.7
            label.baselineAdjustment = .alignBaselines
        }
        if column == .pid || column == .threads || column == .user { label.textColor = .secondaryLabel }
        return (column, label)
    })
    private var metrics: ProcessListMetrics?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        isAccessibilityElement = true
        nameLabel.lineBreakMode = .byTruncatingMiddle
        ([iconView, nameLabel] + ProcessColumn.allCases.map { labels[$0]! }).forEach(contentView.addSubview)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(with row: ProcessRow, metrics: ProcessListMetrics) {
        if metrics !== self.metrics {
            self.metrics = metrics
            nameLabel.font = metrics.nameFont
            labels.values.forEach { $0.font = metrics.valueFont }
            setNeedsLayout()
        }
        iconView.executablePath = row.isApp ? row.record.executablePath : nil
        nameLabel.text = row.displayName
        let pid = "PID \(row.record.pid)", threads = String(localized: "\(Int(row.record.threadCount)) threads")
        let cpu = InspectorFormat.percent(row.cpuFraction), user = InspectorFormat.userName(row.record.userID)
        labels[.pid]!.text = metrics.isStacked ? pid : "\(row.record.pid)"
        labels[.threads]!.text = metrics.isStacked ? threads : "\(row.record.threadCount)"
        labels[.cpu]!.text = metrics.isStacked ? cpu : String(cpu.dropLast())
        labels[.cpu]!.textColor = row.cpuFraction >= 0.9 ? .systemRed : row.cpuFraction >= 0.5 ? .systemOrange : row.cpuFraction >= 0.005 ? .label : .secondaryLabel
        labels[.memory]!.text = InspectorFormat.memoryColumn(row.record.physicalFootprint)
        labels[.user]!.text = user
        if metrics.isStacked { setNeedsLayout() }

        accessibilityLabel = [row.displayName, pid, user, threads].joined(separator: ", ")
        accessibilityValue = ["\(String(localized: "CPU")) \(cpu)", "\(String(localized: "Memory")) \(InspectorFormat.memoryBytes(row.record.physicalFootprint))"].joined(separator: ", ")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let metrics else { return }
        if metrics.isStacked { layoutStacked(metrics) } else { layoutColumns(metrics) }
        didLayout(self)
    }

    private func layoutColumns(_ metrics: ProcessListMetrics) {
        let content = CGRect(x: columnsRect.minX, y: contentView.bounds.minY, width: columnsRect.width, height: contentView.bounds.height)
        let isRTL = effectiveUserInterfaceLayoutDirection == .rightToLeft
        let layout = metrics.columnLayout(in: content, isRightToLeft: isRTL)
        iconView.frame = CGRect(x: layout.icon.minX, y: align(layout.icon.midY - metrics.iconSize / 2), width: layout.icon.width, height: metrics.iconSize)
        let nameHeight = ceil(metrics.nameFont.lineHeight)
        nameLabel.frame = CGRect(x: layout.name.minX, y: align(layout.name.midY - nameHeight / 2), width: layout.name.width, height: nameHeight)
        let valueY = align(nameLabel.frame.minY + metrics.nameFont.ascender - metrics.valueFont.ascender)
        let valueHeight = ceil(metrics.valueFont.lineHeight), alignment: NSTextAlignment = isRTL ? .left : .right
        for (column, label) in labels {
            let frame = layout.columns[column]
            label.isHidden = frame == nil
            if let frame {
                label.frame = CGRect(x: frame.minX, y: valueY, width: frame.width, height: valueHeight)
                label.textAlignment = alignment
            }
        }
    }

    private func layoutStacked(_ metrics: ProcessListMetrics) {
        labels[.user]!.isHidden = true
        let content = columnsRect, isRTL = effectiveUserInterfaceLayoutDirection == .rightToLeft
        let iconX = isRTL ? content.maxX - metrics.iconSize : content.minX
        let textWidth = max(0, content.width - metrics.iconSize - metrics.iconSpacing)
        let textMinX = isRTL ? content.minX : content.minX + metrics.iconSize + metrics.iconSpacing
        iconView.frame = CGRect(x: iconX, y: align(contentView.bounds.midY - metrics.iconSize / 2), width: metrics.iconSize, height: metrics.iconSize)
        var y = contentView.bounds.minY + ProcessListMetrics.stackedPadding
        let nameHeight = ceil(metrics.nameFont.lineHeight), valueHeight = ceil(metrics.valueFont.lineHeight)
        nameLabel.frame = CGRect(x: textMinX, y: y, width: textWidth, height: nameHeight)
        nameLabel.textAlignment = .natural
        y += nameHeight
        for line: [ProcessColumn] in [[.cpu, .memory], [.pid, .threads]] {
            y += ProcessListMetrics.lineSpacing
            var offset: CGFloat = 0
            for column in line {
                let label = labels[column]!
                let width = min(ceil(label.intrinsicContentSize.width), max(0, textWidth - offset))
                label.frame = CGRect(x: isRTL ? textMinX + textWidth - offset - width : textMinX + offset, y: y, width: width, height: valueHeight)
                label.textAlignment = .natural
                label.isHidden = false
                offset += width + metrics.columnSpacing
            }
            y += valueHeight
        }
    }

    private func align(_ value: CGFloat) -> CGFloat {
        let scale = max(traitCollection.displayScale, 1)
        return (value * scale).rounded() / scale
    }
}

private final class ProcessApplicationIconView: UIImageView {
    private var loadTask: Task<Void, Never>?

    var executablePath: String? {
        didSet { if executablePath != oldValue { reload() } }
    }

    init() {
        super.init(frame: .zero)
        backgroundColor = .tertiarySystemFill
        layer.cornerRadius = 8
        layer.cornerCurve = .continuous
        clipsToBounds = true
        isAccessibilityElement = false
        image = UIImage(named: "TerminalIcon")
        contentMode = .scaleAspectFill
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func reload() {
        loadTask?.cancel()
        loadTask = nil
        guard let executablePath else {
            image = UIImage(named: "TerminalIcon")
            contentMode = .scaleAspectFill
            return
        }
        image = UIImage(systemName: "app.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 17))
        tintColor = .secondaryLabel
        contentMode = .center
        let scale = traitCollection.displayScale
        loadTask = Task { [weak self] in
            let icon = await ApplicationIconProvider.shared.icon(for: executablePath, scale: scale)
            guard !Task.isCancelled, let self, self.executablePath == executablePath, let icon else { return }
            image = icon
            contentMode = .scaleAspectFill
        }
    }
}
