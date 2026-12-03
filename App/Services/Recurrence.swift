import EventKit
import Foundation
import JSONSchema

/// Repetition rules as the Reminders and Calendar tools accept and return them.
///
/// A rule arrives as a short spec string ("weekly mon,wed,fri"), as an object with the fields of
/// `EKRecurrenceRule`, or as `null` to stop repeating. `value(for:)` returns the object form,
/// which `change(from:)` accepts back unchanged.
enum Recurrence {
    /// A recurrence argument that can't become a rule.
    struct InputError: LocalizedError, CustomStringConvertible, Equatable {
        let message: String

        var errorDescription: String? { message }
        var description: String { message }
    }

    /// What a recurrence argument asks for.
    enum Change {
        case set(EKRecurrenceRule)
        case clear
    }

    /// Day names as the tools accept and emit them: bare names for every week,
    /// ordinal-prefixed names for one weekday of the month.
    private static let dayNames = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]
    private static let dayValues =
        dayNames
        + [
            "first", "second", "third", "fourth", "fifth", "last",
            "second-to-last", "third-to-last", "fourth-to-last", "fifth-to-last",
        ].flatMap { ordinal in
            dayNames.map { "\(ordinal) \($0)" }
        }

    private static let monthNames = [
        "january", "february", "march", "april", "may", "june", "july", "august",
        "september", "october", "november", "december",
    ]

    private static let objectKeys: Set<String> = [
        "frequency", "interval", "daysOfTheWeek", "daysOfTheMonth",
        "monthsOfTheYear", "weeksOfTheYear", "daysOfTheYear", "setPositions",
        "end",
    ]

    // MARK: - Schema

    /// The schema of a recurrence parameter.
    /// - Parameters:
    ///   - subject: What repeats, such as "reminder" or "event".
    ///   - note: A sentence appended to the spec string's description, such as a precondition.
    static func schema(subject: String, note: String) -> JSONSchema {
        .anyOf([
            .string(
                description:
                    "Recurrence spec: daily, weekly, monthly, or yearly, then optionally an interval xN and details. Examples: \"weekly mon,wed,fri\", \"monthly 1,15\", \"monthly 4th-fri\", \"monthly last-fri\", \"daily x2\", \"monthly x2 last-fri\". \"clear\", \"none\", or \"never\" stops repeating. \(note)"
            ),
            .object(
                description: "Recurrence rule for a repeating \(subject). Pass null to stop repeating.",
                properties: [
                    "frequency": .string(
                        description: "How often the \(subject) repeats",
                        enum: [
                            .string("daily"), .string("weekly"), .string("monthly"),
                            .string("yearly"),
                        ]
                    ),
                    "interval": .integer(
                        description: "Repeat every N units of the frequency",
                        default: .int(1),
                        minimum: 1
                    ),
                    "daysOfTheWeek": .array(
                        description:
                            "Days of the week the \(subject) repeats on; prefix an ordinal (first through fifth, last, or second-to-last through fifth-to-last) to repeat on one weekday of the month, e.g. \"second tuesday\"",
                        items: .string(enum: dayValues.map { .string($0) })
                    ),
                    "daysOfTheMonth": .array(
                        description:
                            "Days of the month the \(subject) repeats on; nonzero, with negatives counting from the end (-1 is the last day)",
                        items: .integer(minimum: -31, maximum: 31)
                    ),
                    "monthsOfTheYear": .array(
                        description: "Months the \(subject) repeats in",
                        items: .string(enum: monthNames.map { .string($0) })
                    ),
                    "weeksOfTheYear": .array(
                        description:
                            "Weeks of the year the \(subject) repeats in; nonzero, with negatives counting from the end",
                        items: .integer(minimum: -53, maximum: 53)
                    ),
                    "daysOfTheYear": .array(
                        description:
                            "Days of the year the \(subject) repeats on; nonzero, with negatives counting from the end",
                        items: .integer(minimum: -366, maximum: 366)
                    ),
                    "setPositions": .array(
                        description:
                            "Which of the matched occurrences to keep; nonzero, e.g. -1 for the last one of each period",
                        items: .integer(minimum: -366, maximum: 366)
                    ),
                    "end": .object(
                        description:
                            "End condition; omit to repeat indefinitely. Pass date or count, not both.",
                        properties: [
                            "date": .string(
                                description:
                                    "Date of the last occurrence (inclusive; a date-only value includes that whole day)",
                                format: .dateTime
                            ),
                            "count": .integer(
                                description: "Total number of occurrences",
                                minimum: 1
                            ),
                        ],
                        additionalProperties: false
                    ),
                ],
                required: ["frequency"],
                additionalProperties: false
            ),
            .null,
        ])
    }

    // MARK: - Parsing

    /// Reads a recurrence argument: a spec string, a rule object, or `null`.
    ///
    /// inputSchema is advertised, not enforced: a value of any other shape is an error,
    /// not a silently non-repeating item.
    static func change(from value: Value) throws -> Change {
        switch value {
        case .null:
            return .clear
        case .string(let spec):
            switch try parseSpec(spec) {
            case .clear: return .clear
            case .rule(let spec): return .set(rule(from: spec))
            }
        case .object(let config):
            return .set(try rule(from: config))
        default:
            throw InputError(message: "Recurrence must be a spec string, an object, or null.")
        }
    }

    struct WeekdaySpec: Equatable {
        /// 1 is Sunday through 7 is Saturday, as in `Calendar`.
        var weekday: Int
        /// 0 for every week; 1 through 5 for the nth of the month; -1
        /// through -5 counting from the end.
        var ordinal: Int
    }

    struct Spec: Equatable {
        enum Frequency: String, Equatable { case daily, weekly, monthly, yearly }
        var frequency: Frequency
        var interval: Int = 1
        var weekdays: [WeekdaySpec] = []
        var monthDays: [Int] = []
    }

    enum SpecInput: Equatable {
        case clear
        case rule(Spec)
    }

    private static let weekdayTokens: [String: Int] = [
        "sun": 1, "sunday": 1, "mon": 2, "monday": 2, "tue": 3, "tues": 3, "tuesday": 3,
        "wed": 4, "wednesday": 4, "thu": 5, "thur": 5, "thurs": 5, "thursday": 5,
        "fri": 6, "friday": 6, "sat": 7, "saturday": 7,
    ]

    private static let ordinalTokens: [String: Int] = [
        "1st": 1, "2nd": 2, "3rd": 3, "4th": 4, "5th": 5, "last": -1,
    ]

    /// Parses specs such as `daily`, `weekly mon,wed,fri`, `monthly 1,15`,
    /// `monthly 4th-fri`, `monthly last-fri`, `daily x2`, or
    /// `monthly x2 last-fri`. `clear`, `none`, and `never` stop repeating.
    static func parseSpec(_ string: String) throws -> SpecInput {
        func fail(_ message: String) -> InputError {
            InputError(message: "Invalid recurrence \"\(string)\": \(message)")
        }

        let tokens =
            string
            .lowercased()
            .split(whereSeparator: { $0 == " " || $0 == "\t" })
            .map(String.init)
        guard let first = tokens.first else { throw fail("it is empty.") }
        if tokens.count == 1, ["clear", "none", "never"].contains(first) { return .clear }
        guard let frequency = Spec.Frequency(rawValue: first) else {
            throw fail("start with daily, weekly, monthly, or yearly (or clear, none, never).")
        }

        var spec = Spec(frequency: frequency)
        var sawInterval = false
        var sawDetail = false
        for token in tokens.dropFirst() {
            if token.hasPrefix("x"), let interval = Int(token.dropFirst()) {
                guard !sawInterval else { throw fail("the interval appears twice.") }
                guard (1 ... 999).contains(interval) else {
                    throw fail("the interval must be 1 to 999.")
                }
                spec.interval = interval
                sawInterval = true
                continue
            }
            guard !sawDetail else { throw fail("unexpected extra text \"\(token)\".") }
            sawDetail = true
            let parts = token.split(separator: ",", omittingEmptySubsequences: false).map(
                String.init
            )
            switch frequency {
            case .daily, .yearly:
                throw fail("\(frequency.rawValue) takes only an optional interval such as x2.")
            case .weekly:
                for part in parts {
                    guard let weekday = weekdayTokens[part] else {
                        throw fail("\"\(part)\" is not a weekday (use mon, tue, ... or sunday ...).")
                    }
                    spec.weekdays.append(WeekdaySpec(weekday: weekday, ordinal: 0))
                }
            case .monthly:
                for part in parts {
                    if let day = Int(part) {
                        guard day != 0, (-31 ... 31).contains(day) else {
                            throw fail("day numbers run 1 to 31 (or -1 for the last day).")
                        }
                        spec.monthDays.append(day)
                    } else if let weekday = try ordinalWeekday(part, fail: fail) {
                        spec.weekdays.append(weekday)
                    } else {
                        throw fail("\"\(part)\" is not a day number or an ordinal weekday.")
                    }
                }
                guard spec.weekdays.isEmpty || spec.monthDays.isEmpty else {
                    throw fail("ordinal weekdays cannot be mixed with day numbers.")
                }
            }
        }
        return .rule(spec)
    }

    /// `4th-fri`, `last-fri`, `-1-fri`. Returns nil when the text is not
    /// shaped like an ordinal weekday at all.
    private static func ordinalWeekday(
        _ text: String,
        fail: (String) -> InputError
    ) throws -> WeekdaySpec? {
        guard let dash = text.lastIndex(of: "-"), dash != text.startIndex else { return nil }
        let ordinalText = String(text[..<dash])
        let dayText = String(text[text.index(after: dash)...])
        guard let weekday = weekdayTokens[dayText] else { return nil }

        if let ordinal = ordinalTokens[ordinalText] {
            return WeekdaySpec(weekday: weekday, ordinal: ordinal)
        }
        if let number = Int(ordinalText) {
            guard (-5 ... -1).contains(number) else {
                throw fail("a negative ordinal runs -1 to -5.")
            }
            return WeekdaySpec(weekday: weekday, ordinal: number)
        }
        // A bare number plus a wrong suffix, such as 4st, is rejected rather
        // than guessed at.
        if let digits = ordinalText.firstIndex(where: { !$0.isNumber }),
            let number = Int(ordinalText[..<digits])
        {
            throw fail(
                "the suffix of \"\(ordinalText)\" does not match \(number) (use 1st, 2nd, 3rd, 4th, 5th)."
            )
        }
        return nil
    }

    /// Builds an EventKit rule from a parsed spec string.
    static func rule(from spec: Spec) -> EKRecurrenceRule {
        let frequency: EKRecurrenceFrequency
        switch spec.frequency {
        case .daily: frequency = .daily
        case .weekly: frequency = .weekly
        case .monthly: frequency = .monthly
        case .yearly: frequency = .yearly
        }
        let days = spec.weekdays.compactMap { day -> EKRecurrenceDayOfWeek? in
            guard let weekday = EKWeekday(rawValue: day.weekday) else { return nil }
            return EKRecurrenceDayOfWeek(weekday, weekNumber: day.ordinal)
        }
        return EKRecurrenceRule(
            recurrenceWith: frequency,
            interval: spec.interval,
            daysOfTheWeek: days.isEmpty ? nil : days,
            daysOfTheMonth: spec.monthDays.isEmpty ? nil : spec.monthDays.map { NSNumber(value: $0) },
            monthsOfTheYear: nil,
            weeksOfTheYear: nil,
            daysOfTheYear: nil,
            setPositions: nil,
            end: nil
        )
    }

    /// Builds an EventKit rule from a rule object.
    static func rule(from config: [String: Value]) throws -> EKRecurrenceRule {
        // The object declares `additionalProperties: false`: a typo like `interva`
        // must not parse as its absent sibling and silently build a different rule.
        if let unknownKey = config.keys.filter({ !objectKeys.contains($0) }).sorted().first {
            throw InputError(message: "Unknown recurrence property \"\(unknownKey)\".")
        }

        guard let frequencyValue = config["frequency"] else {
            throw InputError(message: "Recurrence frequency is required.")
        }
        guard case .string(let frequencyString) = frequencyValue else {
            throw InputError(message: "Recurrence frequency must be a string.")
        }
        let frequency: EKRecurrenceFrequency
        switch frequencyString {
        case "daily": frequency = .daily
        case "weekly": frequency = .weekly
        case "monthly": frequency = .monthly
        case "yearly": frequency = .yearly
        default:
            throw InputError(
                message:
                    "Unknown recurrence frequency \"\(frequencyString)\". Expected daily, weekly, monthly, or yearly."
            )
        }

        var interval = 1
        if let intervalValue = config["interval"] {
            interval = try integer(intervalValue, description: "Recurrence interval")
            guard interval >= 1 else {
                throw InputError(message: "Recurrence interval must be at least 1.")
            }
        }

        var daysOfTheWeek: [EKRecurrenceDayOfWeek]?
        if let dayValues = try array(config["daysOfTheWeek"], named: "daysOfTheWeek") {
            daysOfTheWeek = try dayValues.map { dayValue in
                guard case .string(let dayName) = dayValue,
                    let day = EKRecurrenceDayOfWeek.day(named: dayName)
                else {
                    throw InputError(
                        message:
                            "Unknown day of the week. Expected sunday through saturday, optionally prefixed with first through fifth, last, or second-to-last through fifth-to-last."
                    )
                }
                return day
            }
        }

        let daysOfTheMonth = try integers(config["daysOfTheMonth"], named: "days of the month", in: -31 ... 31)
        var monthsOfTheYear: [NSNumber]?
        if let monthValues = try array(config["monthsOfTheYear"], named: "monthsOfTheYear") {
            monthsOfTheYear = try monthValues.map { monthValue in
                guard case .string(let monthName) = monthValue,
                    let index = monthNames.firstIndex(of: monthName.lowercased())
                else {
                    throw InputError(message: "Unknown month. Expected january through december.")
                }
                return NSNumber(value: index + 1)
            }
        }
        let weeksOfTheYear = try integers(config["weeksOfTheYear"], named: "weeks of the year", in: -53 ... 53)
        let daysOfTheYear = try integers(config["daysOfTheYear"], named: "days of the year", in: -366 ... 366)
        let setPositions = try integers(config["setPositions"], named: "set positions", in: -366 ... 366)

        var end: EKRecurrenceEnd?
        if let endValue = config["end"] {
            end = try self.end(from: endValue)
        }

        return EKRecurrenceRule(
            recurrenceWith: frequency,
            interval: interval,
            daysOfTheWeek: daysOfTheWeek,
            daysOfTheMonth: daysOfTheMonth,
            monthsOfTheYear: monthsOfTheYear,
            weeksOfTheYear: weeksOfTheYear,
            daysOfTheYear: daysOfTheYear,
            setPositions: setPositions,
            end: end
        )
    }

    private static func end(from value: Value) throws -> EKRecurrenceEnd {
        guard case .object(let config) = value else {
            throw InputError(message: "Recurrence end must be an object.")
        }
        // The end object also declares additionalProperties: false.
        if let unknownKey = config.keys.filter({ !["date", "count"].contains($0) }).sorted().first {
            throw InputError(message: "Unknown recurrence end property \"\(unknownKey)\".")
        }
        switch (config["date"], config["count"]) {
        case (let dateValue?, nil):
            guard case .string(let dateString) = dateValue,
                let parsedDate = ISO8601DateFormatter.parsedLenientISO8601Date(fromISO8601String: dateString)
            else {
                throw InputError(message: "Recurrence end date is not a valid ISO 8601 date.")
            }
            // EKRecurrenceEnd's date is the last instant a recurrence may
            // start on (inclusive, like RFC 5545 UNTIL), so a date-only
            // value covers that whole day instead of stopping at midnight.
            guard parsedDate.isDateOnly else { return EKRecurrenceEnd(end: parsedDate.date) }
            let calendar = Calendar.current
            let lastSecond =
                calendar.date(
                    byAdding: DateComponents(day: 1, second: -1),
                    to: calendar.startOfDay(for: parsedDate.date)
                ) ?? parsedDate.date
            return EKRecurrenceEnd(end: lastSecond)
        case (nil, let countValue?):
            let count = try integer(countValue, description: "Recurrence end count")
            guard count >= 1 else {
                throw InputError(message: "Recurrence end count must be an integer of at least 1.")
            }
            return EKRecurrenceEnd(occurrenceCount: count)
        default:
            throw InputError(message: "Recurrence end requires either date or count, not both.")
        }
    }

    /// The integer a JSON Schema "integer" accepts: an Int, or a double with
    /// a zero fraction (2.0).
    private static func integer(_ value: Value, description: String) throws -> Int {
        switch value {
        case .int(let int):
            return int
        case .double(let double) where double.rounded() == double:
            // Int(exactly:) instead of Int(_:): an out-of-range integral
            // double is a recoverable error, not a trap.
            guard let int = Int(exactly: double) else {
                throw InputError(message: "\(description) \(double) is out of range.")
            }
            return int
        default:
            throw InputError(message: "\(description) must be an integer.")
        }
    }

    /// The nonzero integers of an array parameter, rejecting anything else.
    /// EventKit silently ignores out-of-range recurrence values, so the
    /// bounds the schema advertises are enforced here too.
    private static func integers(
        _ value: Value?,
        named description: String,
        in bounds: ClosedRange<Int>
    ) throws -> [NSNumber]? {
        guard let values = try array(value, named: description) else { return nil }
        return try values.map { item in
            let number = try integer(item, description: "Recurrence \(description)")
            guard number != 0, bounds.contains(number) else {
                throw InputError(
                    message:
                        "Recurrence \(description) takes nonzero integers from \(bounds.lowerBound) to \(bounds.upperBound); \(number) is not allowed."
                )
            }
            return NSNumber(value: number)
        }
    }

    /// The values of a present array parameter, or nil when it is absent.
    private static func array(_ value: Value?, named description: String) throws -> [Value]? {
        guard let value else { return nil }
        guard case .array(let values) = value else {
            throw InputError(message: "Recurrence \(description) must be an array.")
        }
        return values
    }

    // MARK: - Output

    /// Maps a rule onto the object form of the recurrence parameter.
    ///
    /// The result round-trips through `change(from:)` unchanged
    /// when the parameter can represent every value in the rule.
    /// A value outside the parameter's vocabulary,
    /// such as a month outside 1-12 or a weekday ordinal beyond ±5,
    /// comes out as "unknown", which `rule(from:)` rejects.
    static func value(for rule: EKRecurrenceRule) -> Value {
        var fields: [String: Value] = [
            "frequency": .string(rule.frequency.stringValue),
            "interval": .int(rule.interval),
        ]

        if let end = rule.recurrenceEnd {
            if let endDate = end.endDate {
                fields["end"] = .object(["date": .string(iso8601String(endDate))])
            } else if end.occurrenceCount > 0 {
                fields["end"] = .object(["count": .int(end.occurrenceCount)])
            }
        }

        if let daysOfTheWeek = rule.daysOfTheWeek, !daysOfTheWeek.isEmpty {
            fields["daysOfTheWeek"] = .array(daysOfTheWeek.map { .string($0.namedValue) })
        }
        if let daysOfTheMonth = rule.daysOfTheMonth, !daysOfTheMonth.isEmpty {
            fields["daysOfTheMonth"] = .array(daysOfTheMonth.map { .int($0.intValue) })
        }
        if let monthsOfTheYear = rule.monthsOfTheYear, !monthsOfTheYear.isEmpty {
            fields["monthsOfTheYear"] = .array(
                monthsOfTheYear.map { month in
                    // Rules synced from foreign calendars can carry values
                    // outside 1-12; degrade instead of trapping the service.
                    guard (1 ... 12).contains(month.intValue) else { return .string("unknown") }
                    return .string(monthNames[month.intValue - 1])
                }
            )
        }
        if let weeksOfTheYear = rule.weeksOfTheYear, !weeksOfTheYear.isEmpty {
            fields["weeksOfTheYear"] = .array(weeksOfTheYear.map { .int($0.intValue) })
        }
        if let daysOfTheYear = rule.daysOfTheYear, !daysOfTheYear.isEmpty {
            fields["daysOfTheYear"] = .array(daysOfTheYear.map { .int($0.intValue) })
        }
        if let setPositions = rule.setPositions, !setPositions.isEmpty {
            fields["setPositions"] = .array(setPositions.map { .int($0.intValue) })
        }

        return .object(fields)
    }

    /// A bare ISO 8601 string in the Mac's time zone, as the date parameters accept.
    private static func iso8601String(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone.current
        return formatter.string(from: date)
    }
}
