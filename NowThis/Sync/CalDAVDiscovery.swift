import Foundation

struct DAVDiscoveryAddress: Sendable {
    let rawHref: String
    let requestURL: URL
}

struct CalDAVDiscoveryResult: Sendable {
    let principalURL: URL?
    let calendarHomeURL: URL
    let calendars: CalDAVClient.DiscoveredCalendars
    let collectionAddresses: [DAVDiscoveryAddress]
    var isDirectCollection = false
    var identityURL: URL { principalURL ?? calendarHomeURL }
}

struct CalDAVDiscovery {
    let client: CalDAVClient
    var validateAccount: @Sendable () async throws -> Void = {}
    var validateRequestAttempts = false
    private let caldav = "urn:ietf:params:xml:ns:caldav"
    private let principalProperty = "<d:current-user-principal/>"
    private let homeProperty = "<c:calendar-home-set xmlns:c=\"urn:ietf:params:xml:ns:caldav\"/>"
    private let collectionProperties = [
        "<d:displayname/>", "<d:resourcetype/>", "<cs:getctag xmlns:cs=\"http://calendarserver.org/ns/\"/>",
        "<d:sync-token/>", "<d:supported-report-set/>",
        "<c:supported-calendar-component-set xmlns:c=\"urn:ietf:params:xml:ns:caldav\"/>",
        "<x:calendar-color xmlns:x=\"http://apple.com/ns/ical/\"/>", "<d:current-user-privilege-set/>"
    ]

    private var attemptValidation: (@Sendable () async throws -> Void)? {
        validateRequestAttempts ? validateAccount : nil
    }

    func discover(address: CalDAVServerAddress, credentials: CalDAVClient.Credentials) async throws -> CalDAVDiscoveryResult {
        let limit = ContinuousClock.now.advanced(by: .seconds(45))
        let deadline = min(DAVDiscoveryContext.deadline ?? limit, limit)
        return try await DAVDiscoveryContext.$deadline.withValue(deadline) {
            try await discoverGeneric(endpoint: address.url, credentials: credentials)
        }
    }

    private func discoverGeneric(endpoint: URL, credentials: CalDAVClient.Credentials) async throws -> CalDAVDiscoveryResult {
        guard let wellKnown = URL(string: "/.well-known/caldav", relativeTo: endpoint)?.absoluteURL else {
            throw CalDAVError.invalidURL
        }
        let candidates = Self.sameResource(endpoint, wellKnown) ? [endpoint] : [endpoint, wellKnown]
        var lastMissing = DAVDiscoveryFailure(stage: .principal, method: .propfind, httpStatus: nil, reason: .metadataMissing)
        for candidate in candidates {
            do {
                let seed = try await genericProbe(candidate, origin: endpoint, credentials: credentials,
                    properties: [principalProperty, homeProperty] + collectionProperties, stage: .principal)
                var principal = try advertisedURL(seed.resource.currentUserPrincipal, responseURL: seed.address.requestURL,
                    allowedOrigin: endpoint, stage: .principal)
                var home = try advertisedURL(seed.resource.calendarHomeSet, responseURL: seed.address.requestURL,
                    allowedOrigin: endpoint, stage: .home)
                if seed.resource.isCalendar {
                    guard candidate == endpoint,
                          Self.sameDiscoveryResource(seed.address.requestURL, endpoint) else {
                        throw Self.ambiguousCollection
                    }
                    return try directCollection(seed.resource, address: seed.address, principalURL: principal)
                }
                if home == nil, let principalURL = principal {
                    let principalProbe = try await genericProbe(principalURL, origin: endpoint, credentials: credentials,
                        properties: [homeProperty], stage: .home)
                    guard Self.sameDiscoveryResource(principalURL, principalProbe.address.requestURL) else {
                        throw DAVDiscoveryFailure(stage: .home, method: .propfind, httpStatus: nil, reason: .ambiguousIdentity)
                    }
                    principal = principalProbe.address.requestURL
                    home = try advertisedURL(principalProbe.resource.calendarHomeSet,
                        responseURL: principalProbe.address.requestURL, allowedOrigin: endpoint, stage: .home)
                }
                guard let home else {
                    if principal != nil {
                        lastMissing = DAVDiscoveryFailure(stage: .home, method: .propfind, httpStatus: nil, reason: .metadataMissing)
                    }
                    continue
                }
                return try await refreshCalendars(homeURL: home, allowedOrigin: endpoint, credentials: credentials,
                    principalURL: principal, usesNextcloudConventions: false)
            } catch let failure as DAVDiscoveryFailure
                where failure.stage != .collections && (failure.reason == .metadataMissing || failure.reason == .methodNotAllowed) {
                if lastMissing.stage != .home || failure.stage == .home { lastMissing = failure }
            }
        }
        throw lastMissing
    }

    private func genericProbe(_ target: URL, origin: URL, credentials: CalDAVClient.Credentials, properties: [String],
                              stage: DAVDiscoveryFailure.Stage) async throws -> (resource: DAVXMLParser.DAVResource, address: DAVDiscoveryAddress) {
        let response: DAVDiscoveryResponse
        do {
            try await validateAccount()
            response = try await client.discoveryProperties(at: target, properties: properties, depth: "0",
                allowedOrigin: origin, credentials: credentials, stage: stage, strictPropertyEvidence: true,
                validateAttempt: attemptValidation)
        } catch CalDAVError.notFound {
            throw DAVDiscoveryFailure(stage: stage, method: .propfind, httpStatus: 404, reason: .metadataMissing)
        } catch CalDAVError.serverError(statusCode: 405) {
            throw DAVDiscoveryFailure(stage: stage, method: .propfind, httpStatus: 405, reason: .methodNotAllowed)
        }
        try await validateAccount()
        guard response.resources.count == 1, let resource = response.resources.first else {
            throw DAVDiscoveryFailure(stage: stage, method: .propfind, httpStatus: nil, reason: .unsupportedResponse)
        }
        let address = try genericHref(resource.href, responseURL: response.responseURL, allowedOrigin: origin, stage: stage)
        guard Self.sameDiscoveryResource(address.requestURL, response.responseURL) else {
            throw DAVDiscoveryFailure(stage: stage, method: .propfind, httpStatus: nil, reason: .ambiguousIdentity)
        }
        if let status = resource.responseStatusCode {
            switch status {
            case 404: throw DAVDiscoveryFailure(stage: stage, method: .propfind, httpStatus: status, reason: .metadataMissing)
            case 405: throw DAVDiscoveryFailure(stage: stage, method: .propfind, httpStatus: status, reason: .methodNotAllowed)
            default: try checkStatus(status)
            }
        }
        try checkGenericEvidence(resource, stage: stage)
        try checkProperty(resource, "current-user-principal", allowMissing: true)
        try checkProperty(resource, "calendar-home-set", namespace: caldav, allowMissing: true)
        return (resource, address)
    }

    private func directCollection(_ resource: DAVXMLParser.DAVResource, address: DAVDiscoveryAddress,
                                  principalURL: URL?) throws -> CalDAVDiscoveryResult {
        var resource = resource
        try checkStatus(resource.statusCode)
        for status in resource.propertyStatusCodes.values where status != 404 { try checkStatus(status) }
        try checkProperty(resource, "resourcetype", allowMissing: false)
        guard resource.isVTODOSupported || resource.usesDefaultCalendarComponents else {
            throw DAVDiscoveryFailure(stage: .collections, method: .propfind, httpStatus: nil, reason: .metadataMissing)
        }
        guard resource.propertyStatus("current-user-privilege-set") == 200,
              !resource.privileges.isDisjoint(with: ["read", "all"]) else {
            throw CalDAVError.forbidden
        }
        resource.href = address.requestURL.absoluteString
        let calendars = CalDAVClient.partitionTrashed([resource], usesNextcloudConventions: false)
        return CalDAVDiscoveryResult(principalURL: principalURL, calendarHomeURL: address.requestURL,
            calendars: calendars, collectionAddresses: [address], isDirectCollection: true)
    }

    private func advertisedURL(_ href: String, responseURL: URL, allowedOrigin: URL,
                               stage: DAVDiscoveryFailure.Stage) throws -> URL? {
        guard !href.isEmpty else { return nil }
        return try genericHref(href, responseURL: responseURL, allowedOrigin: allowedOrigin, stage: stage).requestURL
    }

    func discover(address: NextcloudServerAddress, credentials: CalDAVClient.Credentials) async throws -> CalDAVDiscoveryResult {
        let limit = ContinuousClock.now.advanced(by: .seconds(45))
        let deadline = min(DAVDiscoveryContext.deadline ?? limit, limit)
        return try await DAVDiscoveryContext.$deadline.withValue(deadline) {
            try await discoverInternal(address: address, credentials: credentials)
        }
    }

    private func discoverInternal(address: NextcloudServerAddress, credentials: CalDAVClient.Credentials) async throws -> CalDAVDiscoveryResult {
        let origin = address.baseURL
        let root = URL(string: address.baseURL.absoluteString + "/remote.php/dav/")!
        var components = URLComponents(url: origin, resolvingAgainstBaseURL: false)!
        components.percentEncodedPath = "/.well-known/caldav"
        let wellKnown = components.url!
        let fallback = URL(string: root.absoluteString + "principals/users/" + NextcloudServerAddress.encodePathSegment(credentials.username) + "/")!
        var candidates: [URL] = []
        for candidate in [address.discoverySeed, root, wellKnown, fallback].compactMap({ $0 }) where !candidates.contains(candidate) {
            candidates.append(candidate)
        }
        var lastStatus: Int?
        var deepestStage: DAVDiscoveryFailure.Stage = .principal
        for candidate in candidates {
            let response: DAVDiscoveryResponse
            do {
                try await validateAccount()
                response = try await client.discoveryProperties(at: candidate, properties: [principalProperty, homeProperty], depth: "0", allowedOrigin: origin, credentials: credentials, validateAttempt: attemptValidation)
            } catch CalDAVError.notFound { if deepestStage == .principal { lastStatus = 404 }; continue }
            catch CalDAVError.serverError(statusCode: 405) { if deepestStage == .principal { lastStatus = 405 }; continue }
            try await validateAccount()
            guard let resource = try matchingResource(response) else { continue }
            if let status = resource.responseStatusCode {
                // A server can return the candidate's status inside a DAV multistatus.
                if status == 404 || status == 405 {
                    if deepestStage == .principal { lastStatus = status }
                    continue
                }
                try checkStatus(status)
            }
            try checkProperty(resource, "current-user-principal", allowMissing: true)
            try checkProperty(resource, "calendar-home-set", namespace: caldav, allowMissing: true)
            var principal: URL?
            var home: URL?
            if !resource.currentUserPrincipal.isEmpty {
                principal = try Self.resolveHref(resource.currentUserPrincipal, responseURL: response.responseURL, allowedOrigin: origin).requestURL
            }
            if !resource.calendarHomeSet.isEmpty {
                home = try Self.resolveHref(resource.calendarHomeSet, responseURL: response.responseURL, allowedOrigin: origin).requestURL
            }
            if home == nil, let principal {
                deepestStage = .home
                lastStatus = nil
                let principalResponse: DAVDiscoveryResponse
                do {
                    try await validateAccount()
                    principalResponse = try await client.discoveryProperties(at: principal, properties: [homeProperty], depth: "0", allowedOrigin: origin, credentials: credentials, stage: .home, validateAttempt: attemptValidation)
                } catch CalDAVError.notFound { lastStatus = 404; continue }
                try await validateAccount()
                guard let principalResource = try matchingResource(principalResponse, stage: .home) else { continue }
                if let status = principalResource.responseStatusCode { try checkStatus(status) }
                try checkProperty(principalResource, "calendar-home-set", namespace: caldav, allowMissing: true)
                if !principalResource.calendarHomeSet.isEmpty {
                    home = try Self.resolveHref(principalResource.calendarHomeSet, responseURL: principalResponse.responseURL, allowedOrigin: origin, stage: .home).requestURL
                }
            }
            guard let home else { continue }
            return try await refreshCalendars(homeURL: home, allowedOrigin: origin, credentials: credentials, principalURL: principal)
        }
        throw DAVDiscoveryFailure(stage: deepestStage, method: .propfind, httpStatus: lastStatus, reason: lastStatus == 405 ? .methodNotAllowed : .metadataMissing)
    }

    func refreshCalendars(homeURL: URL, allowedOrigin: URL, credentials: CalDAVClient.Credentials, principalURL: URL? = nil,
                          usesNextcloudConventions: Bool = true) async throws -> CalDAVDiscoveryResult {
        let limit = ContinuousClock.now.advanced(by: .seconds(45))
        let deadline = min(DAVDiscoveryContext.deadline ?? limit, limit)
        return try await DAVDiscoveryContext.$deadline.withValue(deadline) {
            try await refreshCalendarsInternal(homeURL: homeURL, allowedOrigin: allowedOrigin, credentials: credentials,
                principalURL: principalURL, usesNextcloudConventions: usesNextcloudConventions)
        }
    }

    private func refreshCalendarsInternal(homeURL: URL, allowedOrigin: URL, credentials: CalDAVClient.Credentials,
                                          principalURL: URL?, usesNextcloudConventions: Bool) async throws -> CalDAVDiscoveryResult {
        var properties = collectionProperties
        if usesNextcloudConventions {
            properties.append("<nc:deleted-at xmlns:nc=\"http://nextcloud.com/ns\"/>")
        }
        let listing: DAVDiscoveryResponse
        do {
            try await validateAccount()
            listing = try await client.discoveryProperties(at: homeURL, properties: properties, depth: "1", allowedOrigin: allowedOrigin,
                credentials: credentials, stage: .collections, strictPropertyEvidence: !usesNextcloudConventions,
                validateAttempt: attemptValidation)
        } catch CalDAVError.notFound {
            throw DAVDiscoveryFailure(stage: .collections, method: .propfind, httpStatus: 404, reason: .metadataMissing)
        }
        try await validateAccount()
        let incomplete = DAVDiscoveryFailure(stage: .collections, method: .propfind, httpStatus: nil, reason: .incompleteListing)
        guard !listing.resources.isEmpty else { throw incomplete }
        var canonicalHomeAddress: DAVDiscoveryAddress?
        if !usesNextcloudConventions {
            guard Self.sameDiscoveryResource(homeURL, listing.responseURL) else {
                throw DAVDiscoveryFailure(stage: .collections, method: .propfind, httpStatus: nil, reason: .ambiguousIdentity)
            }
            // The server may advertise its collection with a trailing slash even if the request omitted it.
            let homes = try listing.resources.compactMap { resource -> DAVDiscoveryAddress? in
                let address = try genericHref(resource.href, responseURL: listing.responseURL,
                    allowedOrigin: allowedOrigin, stage: .collections)
                return Self.sameDiscoveryResource(address.requestURL, listing.responseURL) ? address : nil
            }
            guard homes.count == 1, let home = homes.first else { throw incomplete }
            canonicalHomeAddress = home
        }
        let canonicalHome = canonicalHomeAddress?.requestURL ?? listing.responseURL
        var resources: [DAVXMLParser.DAVResource] = []
        var addresses: [DAVDiscoveryAddress] = []
        var seen: [URL] = []
        var foundHome = false
        for var item in listing.resources {
            try checkStatus(item.statusCode)
            let resolved: DAVDiscoveryAddress
            if usesNextcloudConventions {
                resolved = try Self.resolveHref(item.href, responseURL: canonicalHome,
                    allowedOrigin: allowedOrigin, stage: .collections)
            } else if let home = canonicalHomeAddress, item.href == home.rawHref {
                resolved = home
            } else {
                resolved = try genericHref(item.href, responseURL: canonicalHome,
                    allowedOrigin: allowedOrigin, stage: .collections)
            }
            guard !seen.contains(where: { Self.sameResource($0, resolved.requestURL) }) else { throw incomplete }
            if !usesNextcloudConventions { try checkGenericEvidence(item, stage: .collections) }
            seen.append(resolved.requestURL)
            for status in item.propertyStatusCodes.values where status != 404 { try checkStatus(status) }
            if Self.sameResource(resolved.requestURL, canonicalHome) {
                guard item.propertyStatus("resourcetype") == 200,
                      usesNextcloudConventions || item.isCollection && !item.isCalendar else { throw incomplete }
                foundHome = true
                continue
            }
            guard Self.isDirectChild(resolved.requestURL, of: canonicalHome) else { throw incomplete }
            try checkProperty(item, "resourcetype", allowMissing: false)
            if item.isCalendar && !item.usesDefaultCalendarComponents {
                try checkProperty(item, "supported-calendar-component-set", namespace: caldav, allowMissing: false)
            }
            if !usesNextcloudConventions, item.isCalendar, item.isVTODOSupported || item.usesDefaultCalendarComponents,
               item.propertyStatus("current-user-privilege-set") == 200, item.privileges.isDisjoint(with: ["read", "all"]) {
                throw CalDAVError.forbidden
            }
            addresses.append(resolved)
            item.href = resolved.requestURL.absoluteString
            resources.append(item)
        }
        guard foundHome else { throw incomplete }
        let calendars = CalDAVClient.partitionTrashed(resources, calendarHomePath: canonicalHome.absoluteString,
            usesNextcloudConventions: usesNextcloudConventions)
        return CalDAVDiscoveryResult(principalURL: principalURL, calendarHomeURL: canonicalHome,
            calendars: calendars, collectionAddresses: addresses)
    }

    private func checkGenericEvidence(_ resource: DAVXMLParser.DAVResource, stage: DAVDiscoveryFailure.Stage) throws {
        guard resource.hrefOccurrences == 1, resource.propertyOccurrences.values.allSatisfy({ $0 == 1 }),
              resource.currentUserPrincipalHrefCount <= 1, resource.calendarHomeHrefCount <= 1 else {
            throw DAVDiscoveryFailure(stage: stage, method: .propfind, httpStatus: nil, reason: .ambiguousIdentity)
        }
    }

    private func genericHref(_ raw: String, responseURL: URL, allowedOrigin: URL,
                             stage: DAVDiscoveryFailure.Stage) throws -> DAVDiscoveryAddress {
        guard URL(string: raw, encodingInvalidCharacters: false) != nil else {
            throw DAVDiscoveryFailure(stage: stage, method: .propfind, httpStatus: nil, reason: .unsupportedResponse)
        }
        let address = try Self.resolveHref(raw, responseURL: responseURL, allowedOrigin: allowedOrigin, stage: stage)
        guard let path = URLComponents(url: address.requestURL, resolvingAgainstBaseURL: false)?.percentEncodedPath,
              CalDAVServerAddress.hasValidPath(path) else {
            throw DAVDiscoveryFailure(stage: stage, method: .propfind, httpStatus: nil, reason: .untrustedAddress)
        }
        return address
    }

    /// A DAV response can confirm the collection spelling with a slash. Stored list identity
    /// still uses the exact href advertised by the server.
    private static func sameDiscoveryResource(_ lhs: URL, _ rhs: URL) -> Bool {
        guard NextcloudServerAddress.sameOrigin(lhs, rhs),
              let left = URLComponents(url: lhs, resolvingAgainstBaseURL: false)?.percentEncodedPath,
              let right = URLComponents(url: rhs, resolvingAgainstBaseURL: false)?.percentEncodedPath else { return false }
        return left == right || (!left.hasSuffix("/") && left + "/" == right)
            || (!right.hasSuffix("/") && right + "/" == left)
    }

    private static func sameResource(_ lhs: URL, _ rhs: URL) -> Bool {
        guard NextcloudServerAddress.sameOrigin(lhs, rhs),
              let left = URLComponents(url: lhs, resolvingAgainstBaseURL: false),
              let right = URLComponents(url: rhs, resolvingAgainstBaseURL: false) else { return false }
        return left.percentEncodedPath == right.percentEncodedPath
    }

    private static func isDirectChild(_ child: URL, of home: URL) -> Bool {
        guard let childPath = URLComponents(url: child, resolvingAgainstBaseURL: false)?.percentEncodedPath,
              let homePath = URLComponents(url: home, resolvingAgainstBaseURL: false)?.percentEncodedPath else { return false }
        func segments(_ path: String) -> [String]? {
            guard path.hasPrefix("/") else { return nil }
            var parts = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            if parts.last == "" { parts.removeLast() }
            guard parts.allSatisfy({ part in
                guard !part.isEmpty, let decoded = part.removingPercentEncoding else { return false }
                return decoded != "." && decoded != ".."
            }) else { return nil }
            return parts
        }
        guard let parentSegments = segments(homePath), let childSegments = segments(childPath) else { return false }
        return childSegments.count == parentSegments.count + 1 && childSegments.starts(with: parentSegments)
    }

    private func matchingResource(_ response: DAVDiscoveryResponse, stage: DAVDiscoveryFailure.Stage = .principal) throws -> DAVXMLParser.DAVResource? {
        let matches = try response.resources.filter {
            try Self.sameResource(Self.resolveHref($0.href, responseURL: response.responseURL, allowedOrigin: response.responseURL, stage: stage).requestURL, response.responseURL)
        }
        guard matches.count <= 1 else { throw CalDAVError.invalidResponse }
        return matches.first
    }

    private func checkStatus(_ status: Int) throws {
        switch status {
        case 200..<300: return
        case 401: throw CalDAVError.unauthorized
        case 403: throw CalDAVError.forbidden
        case 404: throw CalDAVError.notFound
        case 429: throw CalDAVError.rateLimited(retryAfter: nil)
        case 500...599: throw CalDAVError.serverError(statusCode: status)
        default: throw CalDAVError.invalidResponse
        }
    }

    private func checkProperty(_ resource: DAVXMLParser.DAVResource, _ name: String, namespace: String = "DAV:", allowMissing: Bool) throws {
        guard let status = resource.propertyStatus(name, namespace: namespace) else {
            if allowMissing { return }; throw CalDAVError.invalidResponse
        }
        if status == 404 && allowMissing { return }
        try checkStatus(status)
    }

    static func resolveHref(_ raw: String, responseURL: URL, allowedOrigin: URL, stage: DAVDiscoveryFailure.Stage = .principal) throws -> DAVDiscoveryAddress {
        guard !raw.isEmpty, let url = URL(string: raw, relativeTo: responseURL)?.absoluteURL,
              NextcloudServerAddress.sameOrigin(url, allowedOrigin) else { throw DAVDiscoveryFailure(stage: stage, method: .propfind, httpStatus: nil, reason: .untrustedAddress) }
        return DAVDiscoveryAddress(rawHref: raw, requestURL: url)
    }
}
