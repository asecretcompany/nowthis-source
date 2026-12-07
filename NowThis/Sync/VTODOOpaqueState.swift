import Foundation
import SwiftData

/// Durable raw VTODO data without adding attributes to the shipping model schema.
struct VTODOOpaqueState: Codable, Sendable, Equatable {
    var version = 1
    var opaqueProperties: [String] = []
    var alarmBlocks: [[String]] = []
    var parameterizedTextLines: [String: [String]]?
    var calendarProperties: [String]?
    var baselineReminderOffset: Int?
    /// An older client landed a stripped destination; retain the source until a
    /// matching recovered payload is accepted. Optional for existing V1 rows.
    var destinationRepairPending: Bool?

    struct DateBaseline: Codable, Sendable, Equatable {
        var dueLine: String?
        var dueDate: Date?
        var dueDateOnly: Bool
        var startLine: String?
        var startDate: Date?
        var startDateOnly: Bool
        var timeZoneBlocks: [[String]]
    }
    /// Nil identifies rows written before date preservation was introduced.
    var dateBaseline: DateBaseline?

    static let empty: VTODOOpaqueState = {
        var state = VTODOOpaqueState()
        state.dateBaseline = DateBaseline(dueLine: nil, dueDate: nil, dueDateOnly: false,
            startLine: nil, startDate: nil, startDateOnly: false, timeZoneBlocks: [])
        return state
    }()
    static let prefix = "vtodo-opaque-v1:"
    enum StateError: Error { case malformed, unsupportedVersion, missingRemoteState, unsupportedTimeZone }

    init() {}
    init(_ data: ICalendarParser.VTODOData) throws {
        guard !data.hasUnsupportedTextParameters else { throw StateError.malformed }
        opaqueProperties = data.opaqueProperties
        parameterizedTextLines = data.parameterizedTextLines.isEmpty ? nil : data.parameterizedTextLines
        alarmBlocks = data.alarmBlocks
        calendarProperties = data.calendarProperties.isEmpty ? nil : data.calendarProperties
        baselineReminderOffset = data.alarmTriggerSeconds
        dateBaseline = DateBaseline(dueLine: data.dueLine, dueDate: data.dueDate, dueDateOnly: data.isDueDateOnly,
            startLine: data.startLine, startDate: data.startDate, startDateOnly: data.isStartDateOnly,
            timeZoneBlocks: data.timeZoneBlocks)
        try validate()
    }

    /// Only unknown, single content lines may be replayed outside alarm components.
    static func safeProperty(_ line: String) -> Bool {
        guard safeContentLine(line) else { return false }
        let name = ICalendarParser.splitProperty(line).name
        if name == "RELATED-TO" { return !isParentRelationship(line) }
        return !owned.contains(name) && name != "BEGIN" && name != "END"
    }

    static func isParentRelationship(_ line: String) -> Bool {
        // Only parameters before the value count; parameter names and values are case insensitive.
        var quoted = false
        var parameters: [String] = []
        var current = ""
        for character in line {
            if character == "\"" { quoted.toggle() }
            if !quoted && character == ":" { break }
            if !quoted && character == ";" { parameters.append(current); current = "" }
            else { current.append(character) }
        }
        parameters.append(current)
        let relation = parameters.dropFirst().first {
            $0.uppercased().hasPrefix("RELTYPE=")
        }?.dropFirst("RELTYPE=".count)
        return relation == nil || relation?.trimmingCharacters(in: CharacterSet(charactersIn: "\"")).uppercased() == "PARENT"
    }

    private static let owned: Set<String> = ["UID", "DTSTAMP", "SUMMARY", "DESCRIPTION", "STATUS",
        "PRIORITY", "PERCENT-COMPLETE", "DUE", "DTSTART", "COMPLETED", "CREATED", "LAST-MODIFIED",
        "CATEGORIES", "LOCATION", "GEO", "URL", "RRULE", "X-APPLE-SORT-ORDER", "ATTACH"]

    private static func safeContentLine(_ line: String) -> Bool {
        guard !line.unicodeScalars.contains(where: { $0.value == 0 || CharacterSet.newlines.contains($0) }) else { return false }
        let name = ICalendarParser.splitProperty(line).name
        return !name.isEmpty && name.utf8.allSatisfy { (65...90).contains($0) || (48...57).contains($0) || $0 == 45 }
    }

    static func safeParameterizedText(_ line: String, name: String) -> Bool {
        safeContentLine(line) && ICalendarParser.splitProperty(line).name == name
            && ICalendarParser.textParameters(in: line, name: name) != nil
    }

    static func safeTimeZone(_ block: [String]) -> Bool {
        guard block.first?.uppercased() == "BEGIN:VTIMEZONE", block.last?.uppercased() == "END:VTIMEZONE" else { return false }
        var nested: String?
        for line in block.dropFirst().dropLast() {
            let marker = line.uppercased()
            if marker == "BEGIN:STANDARD" || marker == "BEGIN:DAYLIGHT" {
                guard nested == nil else { return false }; nested = String(marker.dropFirst(6))
            } else if marker.hasPrefix("END:") {
                guard let component = nested, marker == "END:" + component else { return false }; nested = nil
            } else if marker.hasPrefix("BEGIN:") || !safeContentLine(line) { return false }
        }
        return nested == nil
    }

    static func safeAlarm(_ block: [String]) -> Bool {
        block.count >= 2 && block.first == "BEGIN:VALARM" && block.last == "END:VALARM"
            && block.dropFirst().dropLast().allSatisfy {
                safeContentLine($0) && !["BEGIN", "END"].contains(ICalendarParser.splitProperty($0).name)
            }
    }

    func validate() throws {
        guard version == 1 else { throw StateError.unsupportedVersion }
        guard opaqueProperties.allSatisfy(Self.safeProperty), alarmBlocks.allSatisfy(Self.safeAlarm),
              parameterizedTextLines?.allSatisfy({ name, lines in
                  !lines.isEmpty && (name == "CATEGORIES" || lines.count == 1)
                      && lines.allSatisfy { Self.safeParameterizedText($0, name: name) }
              }) != false,
              calendarProperties?.allSatisfy({ Self.safeContentLine($0) && ICalendarParser.splitProperty($0).name.hasPrefix("X-") }) != false,
              dateBaseline?.timeZoneBlocks.allSatisfy(Self.safeTimeZone) != false,
              dateBaseline?.dueLine.map({ Self.safeContentLine($0) && ICalendarParser.splitProperty($0).name == "DUE" }) != false,
              dateBaseline?.startLine.map({ Self.safeContentLine($0) && ICalendarParser.splitProperty($0).name == "DTSTART" }) != false else {
            throw StateError.malformed
        }
    }

    private struct VersionEnvelope: Decodable { let version: Int }

    static func load(taskID: String, in context: ModelContext) throws -> Self? {
        let id = prefix + taskID
        guard let row = try context.fetch(FetchDescriptor<SyncMetadata>(predicate: #Predicate { $0.id == id })).first else { return nil }
        return try decode(row)
    }

    private static func decode(_ row: SyncMetadata) throws -> Self {
        guard row.collectionPath.isEmpty, let json = row.syncToken, let bytes = json.data(using: .utf8) else { throw StateError.malformed }
        let decoder = JSONDecoder()
        let envelope: VersionEnvelope
        do { envelope = try decoder.decode(VersionEnvelope.self, from: bytes) }
        catch { throw StateError.malformed }
        guard envelope.version == 1 else { throw StateError.unsupportedVersion }
        let state: Self
        do { state = try decoder.decode(Self.self, from: bytes) }
        catch { throw StateError.malformed }
        try state.validate()
        return state
    }
    static func outbound(for task: TaskItem, in context: ModelContext) throws -> Self {
        if let state = try load(taskID: task.id, in: context) {
            guard state.dateBaseline != nil || (task.isLocalOnly && task.remoteHref?.isEmpty != false && task.pendingMoveFromHref == nil) else {
                throw StateError.missingRemoteState
            }
            return state
        }
        guard task.isLocalOnly, task.remoteHref?.isEmpty != false && task.pendingMoveFromHref == nil else { throw StateError.missingRemoteState }
        return .empty
    }

    func store(taskID: String, in context: ModelContext) throws {
        try validate()
        let json = String(decoding: try JSONEncoder().encode(self), as: UTF8.self)
        let id = Self.prefix + taskID
        let row = try context.fetch(FetchDescriptor<SyncMetadata>(predicate: #Predicate { $0.id == id })).first
            ?? SyncMetadata(id: id, collectionPath: "")
        if row.modelContext == nil { context.insert(row) }
        row.syncToken = json
    }

    /// One fresh, non-suspending import transaction. No row or decoded value escapes it.
    final class Batch {
        private let context: ModelContext
        private var rows: [String: SyncMetadata]
        private var decoded: [String: VTODOOpaqueState] = [:]
        let fetchCount: Int

        init(taskIDs: [String], in context: ModelContext) throws {
            self.context = context
            let keys = taskIDs.map { VTODOOpaqueState.prefix + $0 }
            let found = keys.isEmpty ? [] : try context.fetch(FetchDescriptor<SyncMetadata>(
                predicate: #Predicate { keys.contains($0.id) }))
            rows = Dictionary(found.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            fetchCount = keys.isEmpty ? 0 : 1
        }

        func load(taskID: String) throws -> VTODOOpaqueState? {
            let key = VTODOOpaqueState.prefix + taskID
            if let state = decoded[key] { return state }
            guard let row = rows[key] else { return nil }
            let state = try VTODOOpaqueState.decode(row)
            decoded[key] = state
            return state
        }

        func store(_ state: VTODOOpaqueState, taskID: String) throws {
            try state.validate()
            let key = VTODOOpaqueState.prefix + taskID
            let row = rows[key] ?? SyncMetadata(id: key, collectionPath: "")
            if row.modelContext == nil { context.insert(row) }
            row.syncToken = String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
            rows[key] = row
            decoded[key] = state
        }
    }

    /// Resolve all rows before deleting any, so a failed read cannot leave partial cleanup.
    static func putRejectionKey(_ taskID: String) -> String { "task-put-rejection:" + taskID }

    static func remove(tasks: [TaskItem], in context: ModelContext) throws {
        var pending = tasks
        var ids = Set<String>()
        while let task = pending.popLast() {
            if ids.insert(prefix + task.id).inserted {
                ids.insert(putRejectionKey(task.id))
                pending.append(contentsOf: task.subtasks)
            }
        }
        let keys = Array(ids)
        let rows = try context.fetch(FetchDescriptor<SyncMetadata>(predicate: #Predicate { keys.contains($0.id) }))
        for row in rows { context.delete(row) }
    }
}
