import UIKit

extension UILabel {
    convenience init(_ text: String? = nil, font: UIFont, color: UIColor = .label, alignment: NSTextAlignment = .natural, lines: Int = 1) {
        self.init(frame: .zero)
        self.text = text
        self.font = font
        textColor = color
        textAlignment = alignment
        numberOfLines = lines
        adjustsFontForContentSizeCategory = true
    }
}

extension UIStackView {
    convenience init(axis: NSLayoutConstraint.Axis = .vertical, alignment: Alignment = .center, spacing: CGFloat = 0, views: [UIView]) {
        self.init(arrangedSubviews: views)
        self.axis = axis
        self.alignment = alignment
        self.spacing = spacing
    }
}

final class InspectorUnavailableView: UIView {
    enum Content: Equatable {
        case loading(String?)
        case message(symbolName: String, title: String, description: String?, actionTitle: String?)
    }

    let content: Content

    init(_ content: Content, action: @escaping () -> Void = {}) {
        self.content = content
        super.init(frame: .zero)
        backgroundColor = .systemBackground

        var views: [UIView] = []
        switch content {
        case .loading(let text):
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.startAnimating()
            spinner.isAccessibilityElement = text == nil
            if let text {
                views = [spinner, UILabel(text, font: .preferredFont(forTextStyle: .subheadline), color: .secondaryLabel, alignment: .center, lines: 0)]
            } else {
                spinner.accessibilityLabel = String(localized: "Loading…")
                views = [spinner]
            }
        case .message(let symbolName, let title, let description, let actionTitle):
            let titleFont = UIFont.inspector(.title3, weight: .semibold)
            let symbol = UIImageView(image: UIImage(systemName: symbolName, withConfiguration: UIImage.SymbolConfiguration(font: titleFont)))
            symbol.tintColor = .label
            symbol.isAccessibilityElement = false
            let titleLabel = UILabel(title, font: titleFont, alignment: .center, lines: 0)
            titleLabel.accessibilityTraits.insert(.header)
            views = [UIStackView(axis: .horizontal, spacing: 6, views: [symbol, titleLabel])]
            if let description { views.append(UILabel(description, font: .preferredFont(forTextStyle: .body), color: .secondaryLabel, alignment: .center, lines: 0)) }
            if let actionTitle {
                let button = UIButton(type: .system)
                button.setTitle(actionTitle, for: .normal)
                button.titleLabel?.font = .preferredFont(forTextStyle: .body)
                button.titleLabel?.adjustsFontForContentSizeCategory = true
                button.addAction(UIAction { _ in action() }, for: .touchUpInside)
                views.append(button)
            }
        }

        let stack = UIStackView(spacing: 12, views: views)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        let width = stack.widthAnchor.constraint(equalToConstant: 420)
        width.priority = .defaultHigh
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: safeAreaLayoutGuide.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: safeAreaLayoutGuide.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: safeAreaLayoutGuide.leadingAnchor, constant: 24),
            width,
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}

extension UITableView {
    func setUnavailableContent(_ content: InspectorUnavailableView.Content?, action: @escaping () -> Void = {}) {
        guard (backgroundView as? InspectorUnavailableView)?.content != content else { return }
        backgroundView = content.map { InspectorUnavailableView($0, action: action) }
        if case .loading = content, window != nil { UIAccessibility.post(notification: .layoutChanged, argument: backgroundView) }
    }
}
