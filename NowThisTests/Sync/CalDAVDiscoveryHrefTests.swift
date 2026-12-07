import Foundation
import Testing
@testable import NowThis

struct CalDAVDiscoveryHrefTests {
    @Test func genericEndpointPreservesItsEncodedPathAndPort() throws {
        let address = try CalDAVServerAddress.parse("  https://server.example:8443/remote.php/dav/a%2Fb/  ")
        #expect(address.url.absoluteString == "https://server.example:8443/remote.php/dav/a%2Fb/")
    }

    @Test(arguments: ["http://example.com/dav", "https://user@example.com/dav", "https://example.com/dav?q=1",
                      "https://example.com/dav#fragment", "https://example.com/invalid%zz", "https://example.com:0/dav",
                      "https://example.com/%2E%2E/dav", "https://example.com:65536/dav"])
    func genericEndpointRejectsUntrustedAddresses(_ address: String) {
        #expect(throws: CalDAVServerAddress.ParseError.self) {
            try CalDAVServerAddress.parse(address)
        }
    }

    @Test(arguments: [
        ("https://example.com/a%2Fb/", "https://example.com/a%2Fb/"),
        ("/a%25b/", "https://example.com/a%25b/"),
        ("child/a+b/", "https://example.com/nested/dav/child/a+b/"),
        ("child/a%20b/", "https://example.com/nested/dav/child/a%20b/"),
        ("child/%E2%98%83/", "https://example.com/nested/dav/child/%E2%98%83/")
    ])
    func resolvesReferences(raw: String, expected: String) throws {
        let result = try CalDAVDiscovery.resolveHref(raw, responseURL: URL(string: "https://example.com/nested/dav/")!, allowedOrigin: URL(string: "https://example.com")!)
        #expect(result.rawHref == raw)
        #expect(result.requestURL.absoluteString == expected)
    }

    @Test(arguments: ["//other.example/path", "http://example.com/path", "https://user:pass@example.com/path", "https://example.com:444/path"])
    func rejectsUnsafeReference(_ raw: String) {
        #expect(throws: (any Error).self) {
            try CalDAVDiscovery.resolveHref(raw, responseURL: URL(string: "https://example.com/nested/dav/")!, allowedOrigin: URL(string: "https://example.com")!)
        }
    }
}
