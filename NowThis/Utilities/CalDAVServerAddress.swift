import Foundation

/// The supplied CalDAV discovery endpoint, including its complete path.
struct CalDAVServerAddress: Sendable {
    let url: URL
    enum ParseError: Error, Equatable { case invalid }

    static func parse(_ input: String) throws -> Self {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              input.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
            throw ParseError.invalid
        }

        let value = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard let url = URL(string: value, encodingInvalidCharacters: false),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.port.map({ (1...65535).contains($0) }) ?? true,
              NextcloudServerAddress.sameOrigin(url, url),
              hasValidPath(components.percentEncodedPath) else {
            throw ParseError.invalid
        }
        return Self(url: url)
    }

    static func hasValidPath(_ encodedPath: String) -> Bool {
        encodedPath.split(separator: "/").allSatisfy { segment in
            guard let decoded = segment.removingPercentEncoding, decoded != ".", decoded != ".." else {
                return false
            }
            return decoded.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
        }
    }
}
