import UIKit

struct InspectorMenuItem {
    var title: String
    var value: String?
    var symbolName: String?
    var isOn = false, isDestructive = false, isDisabled = false
    var children: [InspectorMenuItem] = []
    var handler: () -> Void = {}
}

struct InspectorMenu {
    var sections: [[InspectorMenuItem]]

    fileprivate var elements: [UIMenuElement] {
        sections.count == 1
            ? sections[0].map(Self.element)
            : sections.map { UIMenu(title: "", options: .displayInline, children: $0.map(Self.element)) }
    }

    private static func element(_ item: InspectorMenuItem) -> UIMenuElement {
        let image = item.symbolName.flatMap(UIImage.init(systemName:))
        let attributes: UIMenuElement.Attributes = [item.isDestructive ? .destructive : [], item.isDisabled ? .disabled : []]
        let element: UIMenuElement = item.children.isEmpty
            ? UIAction(title: item.title, image: image, attributes: attributes, state: item.isOn ? .on : .off) { _ in item.handler() }
            : UIMenu(title: item.title, image: image, children: item.children.map(element))
        element.subtitle = item.value
        return element
    }
}

extension UIBarButtonItem {
    convenience init(menuTitle title: String, symbolName: String, provider: @escaping () -> InspectorMenu) {
        self.init(title: title, image: UIImage(systemName: symbolName), primaryAction: nil, menu: UIMenu(children: [UIDeferredMenuElement.uncached { $0(provider().elements) }]))
        accessibilityLabel = title
        accessibilityHint = String(localized: "Opens a menu")
    }

    @discardableResult
    func preferringVerticalBar() -> UIBarButtonItem {
        #if canImport(UIKit, _version: 9127.0.85)
        if #available(iOS 27.1, *) { axisBehavior = .verticalPreferred }
        #endif
        return self
    }
}
