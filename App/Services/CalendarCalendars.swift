import EventKit
import Foundation

/// The Calendar service's tools for calendars themselves, rather than their events.
///
/// Creating, changing, and deleting a calendar are writes,
/// so they run only while "Allow writes" is on for Calendar (see `ServiceWrites`).
/// Deleting takes the calendar's identifier and asks for nothing else, like `reminders_lists_delete`.
extension CalendarService {
    @ToolBuilder var calendarTools: [Tool] {
        Tool(
            name: "calendars_list",
            description:
                "List available calendars. Pass a calendar's identifier to calendars_update or calendars_delete.",
            inputSchema: .object(
                properties: [:],
                additionalProperties: false
            ),
            annotations: .init(
                title: "List Calendars",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { _ in
            try await self.requireAccess()
            return self.eventStore.calendars(for: .event).map { calendar in
                var fields = Self.fields(of: calendar)
                fields["isEditable"] = .bool(calendar.allowsContentModifications)
                fields["isSubscribed"] = .bool(calendar.isSubscribed)
                return Value.object(fields)
            }
        }

        Tool(
            name: "calendars_create",
            description:
                "Create an event calendar. It goes in the account of the default calendar unless source names another account.",
            inputSchema: .object(
                properties: [
                    "title": .string(description: "Title of the new calendar"),
                    "color": .string(description: CalendarColor.parameterDescription),
                    "source": .string(
                        description:
                            "Account for the calendar, by the source name that calendars_list reports, such as iCloud"
                    ),
                ],
                required: ["title"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Create Calendar",
                readOnlyHint: false,
                destructiveHint: false,
                openWorldHint: false
            )
        ) { arguments in
            try await self.requireAccess()
            let title = try Self.title(arguments["title"])
            guard let title else { throw CalendarInputError(message: "title is required.") }
            let color = try CalendarColor.cgColor(from: arguments["color"])
            let source = try self.source(arguments["source"])

            let calendar = EKCalendar(for: .event, eventStore: self.eventStore)
            calendar.title = title
            calendar.source = source
            if let color { calendar.cgColor = color }
            try self.eventStore.saveCalendar(calendar, commit: true)

            return Value.object(Self.fields(of: calendar))
        }

        Tool(
            name: "calendars_update",
            description: "Change an event calendar's title or color. Pass title, color, or both.",
            inputSchema: .object(
                properties: [
                    "identifier": .string(description: "Identifier of the calendar, as calendars_list returns it"),
                    "title": .string(description: "New title"),
                    "color": .string(description: CalendarColor.parameterDescription),
                ],
                required: ["identifier"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Update Calendar",
                readOnlyHint: false,
                destructiveHint: true,
                idempotentHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try await self.requireAccess()
            let calendar = try self.modifiableCalendar(arguments["identifier"])
            let newTitle = try Self.title(arguments["title"])
            let newColor = try CalendarColor.cgColor(from: arguments["color"])
            guard newTitle != nil || newColor != nil else {
                throw CalendarInputError(message: "Pass title, color, or both.")
            }

            if let newTitle { calendar.title = newTitle }
            if let newColor { calendar.cgColor = newColor }
            // EventKit can still reject the change when it saves.
            // Roll back so that the shared store doesn't keep it for a later save.
            do {
                try self.eventStore.saveCalendar(calendar, commit: true)
            } catch {
                calendar.rollback()
                throw error
            }

            return Value.object(Self.fields(of: calendar))
        }

        Tool(
            name: "calendars_delete",
            description:
                "Delete an event calendar and every event in it. This cannot be undone. The account may also delete the calendar on its server and on the person's other devices.",
            inputSchema: .object(
                properties: [
                    "identifier": .string(
                        description: "Identifier of the calendar to delete, as calendars_list returns it"
                    )
                ],
                required: ["identifier"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Delete Calendar",
                readOnlyHint: false,
                destructiveHint: true,
                idempotentHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try await self.requireAccess()
            let calendar = try self.modifiableCalendar(arguments["identifier"])
            try self.eventStore.removeCalendar(calendar, commit: true)

            return Value.object([
                "deleted": .bool(true),
                "identifier": .string(calendar.calendarIdentifier),
            ])
        }
    }

    private static func fields(of calendar: EKCalendar) -> [String: Value] {
        [
            "identifier": .string(calendar.calendarIdentifier),
            "title": .string(calendar.title),
            "source": .string(calendar.source.title),
            "color": .string(calendar.color.accessibilityName),
            "colorHex": CalendarColor.hex(of: calendar).map { .string($0) } ?? .null,
        ]
    }

    /// A present title argument, which must be a non-empty string.
    private static func title(_ value: Value?) throws -> String? {
        switch value {
        case nil: return nil
        case .string(let title) where !title.isEmpty: return title
        default: throw CalendarInputError(message: "title must be a non-empty string.")
        }
    }

    /// The event calendar with an identifier, if it allows changes.
    private func modifiableCalendar(_ value: Value?) throws -> EKCalendar {
        guard case .string(let identifier) = value else {
            throw CalendarInputError(message: "identifier must be a calendar identifier from calendars_list.")
        }
        // `calendar(withIdentifier:)` also finds reminder lists, which the Reminders tools own.
        guard let calendar = eventStore.calendar(withIdentifier: identifier),
            calendar.allowedEntityTypes.contains(.event)
        else {
            throw CalendarInputError(message: "No calendar has the identifier \(identifier).")
        }
        guard calendar.allowsContentModifications, !calendar.isImmutable else {
            throw CalendarInputError(message: "Calendar \"\(calendar.title)\" does not allow modifications.")
        }
        return calendar
    }

    /// The account for a new calendar: the named source, or the default calendar's.
    private func source(_ value: Value?) throws -> EKSource {
        switch value {
        case nil:
            guard let source = eventStore.defaultCalendarForNewEvents?.source else {
                throw CalendarInputError(message: "There is no default calendar. Pass source.")
            }
            return source
        case .string(let name):
            let matches = eventStore.sources.filter {
                $0.title.localizedCaseInsensitiveCompare(name) == .orderedSame
                    && !$0.calendars(for: .event).isEmpty
            }
            switch matches.count {
            case 1: return matches[0]
            case 0:
                let names = Set(eventStore.calendars(for: .event).map(\.source.title)).sorted()
                throw CalendarInputError(
                    message:
                        "No account named \"\(name)\" holds event calendars. Accounts: \(names.joined(separator: ", "))."
                )
            default:
                throw CalendarInputError(
                    message: "\(matches.count) accounts are named \"\(name)\". Leave source out to use the default."
                )
            }
        default:
            throw CalendarInputError(message: "source must be a string.")
        }
    }
}

/// A calendar argument that the tools can't use. Nothing was changed.
struct CalendarInputError: LocalizedError, CustomStringConvertible, Equatable {
    let message: String

    var errorDescription: String? { message }
    var description: String { message }
}
