import Foundation

/// Validates resource completeness before allowing import or checkpoint accounting.
enum SyncBodyValidation {
    /// Classify only a body whose transport and collection scope have already been checked.
    /// Use the same decision for a multiget, a conditional-write conflict and a legacy read.
    static func classify(_ body: CalDAVClient.RemoteTask, using cache: ICalendarParser.FormatterCache,
                         preservesNextcloudOriginalsAsOpaque: Bool = false) throws -> ParsedRemoteTask {
        do {
            return try parse(body, using: cache, preservesNextcloudOriginalsAsOpaque: preservesNextcloudOriginalsAsOpaque)
        } catch VTODOOpaqueState.StateError.unsupportedTimeZone {
            return ParsedRemoteTask(href: body.href, etag: body.etag, todo: nil, shape: .unsupported, originalBody: body.icsData)
        } catch is ParserError, CalDAVError.invalidResponse, VTODOOpaqueState.StateError.malformed {
            return ParsedRemoteTask(href: body.href, etag: body.etag, todo: nil, shape: .malformed)
        }
    }

    /// Non-task calendars return a nil todo while preserving their accounting metadata.
    /// A VTODO that cannot be parsed is an invalid response, never a non-task receipt.
    static func parse(
        _ resource: CalDAVClient.RemoteTask,
        using formatterCache: ICalendarParser.FormatterCache,
        preservesNextcloudOriginalsAsOpaque: Bool = false
    ) throws -> ParsedRemoteTask {
        let unfolded = ICalendarParser.unfoldLines(resource.icsData)
        var components: [String] = []
        var root: String?
        var hasCalendarComponent = false
        var todoCount = 0
        var hasDetachedOccurrence = false
        var otherContent = false
        var otherCalendarProperties = false
        var calendarProperties: [String] = []
        var calendarPropertyBytes = 0

        for rawLine in unfolded.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }

            let upperLine = line.uppercased()
            if upperLine.hasPrefix("BEGIN:") {
                let component = String(line.dropFirst("BEGIN:".count)).uppercased()
                guard isName(component) else { throw CalDAVError.invalidResponse }
                if components.isEmpty {
                    // Bare VTODOs are supported by the parser and existing fixtures.
                    guard root == nil, component == "VCALENDAR" || component == "VTODO" else {
                        throw CalDAVError.invalidResponse
                    }
                    root = component
                } else {
                    guard component != "VCALENDAR",
                          component != "VTODO" || components == ["VCALENDAR"] else {
                        throw CalDAVError.invalidResponse
                    }
                    if components == ["VCALENDAR"] {
                        hasCalendarComponent = true
                    }
                }
                if component == "VTODO" { todoCount += 1 }
                if components == ["VCALENDAR"], component != "VTODO", component != "VTIMEZONE" { otherContent = true }
                components.append(component)
            } else if upperLine.hasPrefix("END:") {
                let component = String(line.dropFirst("END:".count)).uppercased()
                guard components.last == component else { throw CalDAVError.invalidResponse }
                components.removeLast()
            } else {
                let (name, _) = ICalendarParser.splitProperty(line)
                guard !components.isEmpty, isName(name), name != "BEGIN", name != "END" else {
                    throw CalDAVError.invalidResponse
                }
                if name == "RECURRENCE-ID", components == ["VTODO"] || components == ["VCALENDAR", "VTODO"] {
                    hasDetachedOccurrence = true
                }
                if components == ["VCALENDAR"] {
                    if name.hasPrefix("X-") {
                        calendarPropertyBytes += line.utf8.count
                        guard calendarPropertyBytes <= ICalendarParser.WorkLimits.default.maxOpaqueBytes else {
                            throw ICalendarParser.WorkLimitExceeded(kind: .opaqueBytes)
                        }
                        calendarProperties.append(line)
                    } else if name == "CALSCALE" {
                        if ICalendarParser.splitProperty(line).value.uppercased() != "GREGORIAN" { otherCalendarProperties = true }
                    } else if name != "VERSION" && name != "PRODID" { otherCalendarProperties = true }
                }
            }
        }

        guard components.isEmpty, root != nil,
              root == "VTODO" || hasCalendarComponent else {
            throw CalDAVError.invalidResponse
        }

        let series = todoCount > 1 && !otherContent && !otherCalendarProperties
            ? CalDAVTaskSeries.parse(resource.icsData) : nil
        if (todoCount > 1 && series == nil)
            || (todoCount == 1 && (hasDetachedOccurrence || otherContent || otherCalendarProperties)) {
            return ParsedRemoteTask(href: resource.href, etag: resource.etag, todo: nil,
                shape: .unsupported, originalBody: resource.icsData)
        }
        // The structural scan does not parse UIDs, dates or task properties. Parse
        // only the master with the worker's cache after checking every component end.
        var todo = try ICalendarParser.parseSingleVTODO(from: series?.masterBody ?? unfolded, using: formatterCache,
            preservesNextcloudOriginalsAsOpaque: preservesNextcloudOriginalsAsOpaque)
        guard todoCount == 0 || todo != nil else { throw CalDAVError.invalidResponse }
        if todo?.hasUnsupportedTextParameters == true {
            return ParsedRemoteTask(href: resource.href, etag: resource.etag, todo: nil,
                shape: .unsupported, originalBody: resource.icsData)
        }
        todo?.calendarProperties = calendarProperties
        let shape: SyncResourceState.Shape = series != nil ? .recurringSeries : (todo == nil ? .nonTask : .singleTask)
        return ParsedRemoteTask(href: resource.href, etag: resource.etag, todo: todo, shape: shape, originalBody: resource.icsData)
    }

    private static func isName(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45
        }
    }
}
