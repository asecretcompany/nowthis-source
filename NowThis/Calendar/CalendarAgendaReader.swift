import EventKit
import Foundation
import SwiftData

struct CalendarAppointment: Identifiable, Sendable {
    struct ID: Hashable, Sendable {
        var item: String
        var calendar: String
        var occurrence: Date
    }
    var id: ID
    var title: String
    var start: Date
    var end: Date
    var allDay: Bool
    var eventID = ""
    var sourceID = ""
    var sourceType = -1
    var externalID: String?
    var recurring = false

    /// A bare UID can also belong to an imported copy; the provider's resource or collection must match.
    func resource(in collection: URL) -> URL? {
        guard !recurring, sourceType == EKSourceType.calDAV.rawValue, let externalID else { return nil }
        if let url = URL(string: externalID), url.scheme != nil,
           url.deletingLastPathComponent().absoluteString == collection.absoluteString {
            return url
        }
        guard let provider = URL(string: id.calendar), provider.scheme != nil,
              CalDAVDiscovery.sameCollection(provider, collection) else { return nil }
        return try? NextcloudCalendarAddress.child(externalID + ".ics", of: collection, collection: false)
    }

    func matches(_ event: AppleEventIdentity) -> Bool {
        !recurring && !event.id.isEmpty && eventID == event.id && id.item == event.itemID &&
            id.calendar == event.calendar.id && sourceID == event.calendar.sourceID && sourceType == event.calendar.sourceType
    }
}

/// A result belongs to one day, calendar selection, and set of displayed task identities.
struct CalendarAgendaRequest: Equatable {
    var date: Date
    var calendar: Calendar
    var selection: Set<String>
    var revision: Int
    struct DisplayedTask: Equatable {
        var id: String
        var created: Date
        var modified: Date?
    }
    var tasks: [DisplayedTask]
}

struct CalendarAgendaResult {
    var request: CalendarAgendaRequest
    var rows: [CalendarAppointment]

    func appointments(for current: CalendarAgendaRequest) -> [CalendarAppointment] {
        request == current ? rows : []
    }
}

struct CalendarAgendaReader {
    var fetch: (DateInterval, Set<String>) -> [CalendarAppointment]

    func appointments(on date: Date, calendar: Calendar, selected: Set<String>) -> [CalendarAppointment] {
        guard !selected.isEmpty, let day = calendar.dateInterval(of: .day, for: date) else { return [] }
        return fetch(day, selected).filter {
            selected.contains($0.id.calendar) && $0.start < day.end &&
                ($0.end > day.start || ($0.start == $0.end && $0.start == day.start))
        }.sorted {
            if $0.allDay != $1.allDay { return $0.allDay }
            if $0.start != $1.start { return $0.start < $1.start }
            if $0.title != $1.title { return $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            if $0.id.calendar != $1.id.calendar { return $0.id.calendar < $1.id.calendar }
            return $0.id.item < $1.id.item
        }
    }
}

/// Each read owns its EventKit objects on this actor. Only value snapshots cross to SwiftUI.
actor DeviceAgendaReader {
    func appointments(date: Date, calendar: Calendar, selected: Set<String>) -> (String, [CalendarAppointment]) {
        guard !selected.isEmpty else { return ("", []) }
        let store = EKEventStore()
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return ("", []) }
        let reader = CalendarAgendaReader { interval, identifiers in
            let calendars = store.calendars(for: .event).filter { identifiers.contains($0.calendarIdentifier) }
            guard !calendars.isEmpty else { return [] }
            let query = store.predicateForEvents(withStart: interval.start, end: interval.end, calendars: calendars)
            return store.events(matching: query).compactMap { event in
                guard let start = event.startDate, let end = event.endDate, let source = event.calendar?.source else { return nil }
                let external = event.calendarItemExternalIdentifier
                // An imported or shared copy can expose the same UID even in a different, unselected calendar.
                var uniqueMirrorIdentifier: String?
                if source.sourceType == .calDAV, let external,
                   (external.hasPrefix("nowthis-") && external.hasSuffix("@nowthis.app")) ||
                    URL(string: external)?.lastPathComponent.hasSuffix("@nowthis.app.ics") == true {
                    let matches = store.calendarItems(withExternalIdentifier: external)
                    if matches.count == 1, matches.first?.calendarItemIdentifier == event.calendarItemIdentifier {
                        uniqueMirrorIdentifier = external
                    }
                }
                return CalendarAppointment(id: .init(item: event.calendarItemIdentifier, calendar: event.calendar.calendarIdentifier,
                                                      occurrence: event.occurrenceDate ?? start),
                                           title: event.title.flatMap { $0.isEmpty ? nil : $0 } ?? String(localized: "Untitled Appointment"),
                                           start: start, end: end, allDay: event.isAllDay,
                                           eventID: event.eventIdentifier ?? "", sourceID: source.sourceIdentifier,
                                           sourceType: source.sourceType.rawValue, externalID: uniqueMirrorIdentifier,
                                           recurring: event.hasRecurrenceRules || event.isDetached)
            }
        }
        return (store.eventStoreIdentifier, reader.appointments(on: date, calendar: calendar, selected: selected))
    }
}

@MainActor
enum CalendarAgendaMirrors {
    static func visible(_ rows: [CalendarAppointment], storeID: String, tasks: [TaskItem], context: ModelContext) -> [CalendarAppointment] {
        guard !rows.isEmpty, !tasks.isEmpty else { return rows }
        let journal = AppleCalendarOwnershipJournal(container: context.container)
        let appleDestination = (try? journal.hasOwnershipEvidence()) == true ? try? journal.loadDestination() : nil
        var destinations: [CalendarDestinationReceipt] = []
        if rows.contains(where: { $0.externalID != nil }),
           let inventory = try? CalendarReceiptStore.destinationInventory(in: context), !inventory.held {
            destinations = inventory.scopes.compactMap { try? CalendarReceiptStore.destination(for: $0, in: context) }
        }
        guard appleDestination?.eventStoreID == storeID || !destinations.isEmpty else { return rows }
        let displayed = Dictionary(grouping: tasks, by: \.id)
        return rows.filter { row in
            if let destination = appleDestination, destination.eventStoreID == storeID,
               let binding = destination.binding, binding.id == row.id.calendar, binding.sourceID == row.sourceID,
               binding.sourceType == row.sourceType, !row.recurring,
               let link = try? journal.agendaLink(item: row.id.item, destination: destination),
               link.pending == nil, let event = link.event, row.matches(event),
               let owners = displayed[link.taskID], owners.count == 1,
               link.taskIdentity == CalendarMirrorState.Identity(owners[0]) { return false }
            for destination in destinations {
                guard let resource = row.resource(in: destination.collection),
                      let receipt = try? CalendarReceiptStore.agendaReceipt(href: resource.absoluteString, destination: destination, in: context),
                      receipt.pending == nil, !receipt.wasRemoved, let owners = displayed[receipt.taskID], owners.count == 1,
                      let snapshot = try? CalendarTaskSnapshot(owners[0], account: destination.scope, role: .managedMirror),
                      receipt.lifecycleOrigin?.mirrorIdentity == snapshot.mirrorIdentity,
                      receipt.acknowledged?.contentProof == snapshot.contentProof else { continue }
                return false
            }
            return true
        }
    }
}
