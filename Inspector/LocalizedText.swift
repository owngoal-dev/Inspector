import Foundation

struct LocalizedText: ExpressibleByStringInterpolation {
    let key: String
    let arguments: [CVarArg]

    init(stringLiteral value: String) {
        key = value
        arguments = []
    }

    init(stringInterpolation: StringInterpolation) {
        key = stringInterpolation.key
        arguments = stringInterpolation.arguments
    }

    struct StringInterpolation: StringInterpolationProtocol {
        var key = ""
        var arguments: [CVarArg] = []

        init(literalCapacity: Int, interpolationCount: Int) { key.reserveCapacity(literalCapacity + interpolationCount * 4) }
        mutating func appendLiteral(_ literal: String) { key += literal.replacingOccurrences(of: "%", with: "%%") }
        mutating func appendInterpolation(_ value: Int) { append("%lld", value) }
        mutating func appendInterpolation(_ value: Int32) { append("%d", value) }
        mutating func appendInterpolation(_ value: String) { append("%@", value) }
        private mutating func append(_ spec: String, _ value: CVarArg) {
            key += spec
            arguments.append(value)
        }
    }
}

extension String {
    init(localized text: LocalizedText) {
        let format = Bundle.main.localizedString(forKey: text.key, value: nil, table: nil)
        self = text.arguments.isEmpty ? format : String(format: format, locale: .current, arguments: text.arguments)
    }

    init(systemLocalized key: String) {
        self = Bundle(identifier: "com.apple.UIKit")?.localizedString(forKey: key, value: key, table: nil) ?? key
    }
}
