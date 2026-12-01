import Foundation
import OSLog
import SQLite3
import iMessage

private let log = Logger.service("messages")
private let messagesDirectoryPath = FileManager.userHomeDirectoryURL.appendingPathComponent("Library/Messages").path
private let messagesDatabasePath = messagesDirectoryPath + "/chat.db"
private let missingGrant = FullDiskAccess.MissingGrant(data: "the Messages database")
private let defaultLimit = 30
private let defaultAttachmentMaxBytes = 25 * 1024 * 1024

/// Files are served base64-encoded, so one read allocates several times the
/// file's size; the ceiling keeps a single call from taking the process down.
private let maxAttachmentMaxBytes = 100 * 1024 * 1024

final class MessageService: Service {
    static let shared = MessageService()

    func activate() async throws {
        guard canAccessDatabase else {
            await FullDiskAccess.showMissingGrantAlert(for: missingGrant)
            throw missingGrant
        }
    }

    var isActivated: Bool {
        get async { canAccessDatabase }
    }

    var tools: [Tool] {
        Tool(
            name: "messages_fetch",
            description:
                "Fetch messages from the Messages app. Each message names the conversation it belongs to (isPartOf). The first message from each conversation includes its name and participants; later messages give only its @id.",
            inputSchema: .object(
                properties: [
                    "participants": .array(
                        description:
                            "Participant handles (phone or email). Phone numbers should use E.164 format",
                        items: .string()
                    ),
                    "chatId": .string(
                        description:
                            "Conversation @id, as reported in a message's isPartOf. Fetches only messages in that conversation"
                    ),
                    "start": .string(
                        description:
                            "Start of the date range (inclusive). If timezone is omitted, local time is assumed. Date-only uses local midnight.",
                        format: .dateTime
                    ),
                    "end": .string(
                        description:
                            "End of the date range (exclusive). If timezone is omitted, local time is assumed. A date-only value includes that whole day.",
                        format: .dateTime
                    ),
                    "query": .string(
                        description: "Search term to filter messages by content"
                    ),
                    "isRead": .boolean(
                        description: "If true, fetch read messages; if false, unread incoming; if omitted, fetch all"
                    ),
                    "limit": .integer(
                        description: "Maximum messages to return",
                        default: .int(defaultLimit)
                    ),
                    "attachments": .boolean(
                        description:
                            "List each message's attachments (attachment: name, encodingFormat, contentSize, @id for messages_attachment_read) and include messages that carry attachments but no text",
                        default: false
                    ),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Fetch Messages",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            log.debug("Starting message fetch with arguments: \(arguments)")
            try self.checkDatabaseAccess()

            let participants =
                arguments["participants"]?.arrayValue?.compactMap({
                    $0.stringValue
                }) ?? []

            var requestedChatID: Chat.ID?
            if let value = arguments["chatId"], !value.isNull {
                guard let string = value.stringValue else {
                    throw ArgumentError.invalid("chatId has the wrong type")
                }
                requestedChatID = Chat.ID(rawValue: string)
            }

            // Either bound may be given alone; the other stays open.
            // chat.db stores dates as Int64 nanoseconds since 2001, so the open ends
            // use dates that fit, rather than Date.distantPast and Date.distantFuture.
            let calendar = Calendar.current
            func parsedDate(_ name: String) throws -> (date: Date, isDateOnly: Bool)? {
                guard let value = arguments[name], !value.isNull else { return nil }
                guard let string = value.stringValue else {
                    throw ArgumentError.invalid("\(name) has the wrong type")
                }
                guard let parsed = ISO8601DateFormatter.parsedLenientISO8601Date(fromISO8601String: string)
                else {
                    throw ArgumentError.invalid("\(name) must be an ISO 8601 date")
                }
                return parsed
            }
            let start = try parsedDate("start")
                .map { calendar.normalizedStartDate(from: $0.date, isDateOnly: $0.isDateOnly) }
            let end = try parsedDate("end")
                .map { calendar.normalizedEndDate(from: $0.date, isDateOnly: $0.isDateOnly) }
            var dateRange: Range<Date>?
            if start != nil || end != nil {
                let lowerBound = start ?? Date(timeIntervalSinceReferenceDate: -9_000_000_000)
                let upperBound = end ?? Date(timeIntervalSinceReferenceDate: 9_000_000_000)
                // An end before the start matches nothing.
                dateRange = lowerBound ..< max(lowerBound, upperBound)
            }

            let searchTerm = arguments["query"]?.stringValue
            let isReadFilter = arguments["isRead"]?.boolValue
            let limit = arguments["limit"]?.intValue
            let includeAttachments = arguments["attachments"]?.boolValue ?? false

            let access = try self.openDatabase()
            let db = access.database
            var messages: [[String: Value]] = []

            log.debug("Fetching handles for participants: \(participants)")
            let handles = try db.fetchParticipant(matching: participants)

            log.debug(
                "Fetching messages with date range: \(String(describing: dateRange)), limit: \(limit ?? -1)"
            )
            // Match the old fetchMessages(with:in:limit:) semantics:
            // no participant filter when no handles matched.
            var predicates: [MessagePredicate] = []
            if !handles.isEmpty {
                predicates.append(.participantHandles(Set(handles)))
            }
            if let requestedChatID {
                predicates.append(.chatID(requestedChatID))
            }
            if let dateRange {
                predicates.append(.dateRange(dateRange))
            }
            let request = FetchRequest<Message>(
                predicate: .and(predicates),
                limit: max(limit ?? defaultLimit, 1024)
            )

            let fetched = try db.fetch(request)
            // Attachments are listed in one query per page (chat.db joins them by message rowid).
            let attachmentsByMessage: [String: [[String: Value]]] =
                includeAttachments
                ? try self.attachments(ofMessages: fetched.map { $0.id.rawValue }, in: access)
                : [:]

            // Each chat is looked up once. The first message in a chat includes
            // the chat's details, and later messages refer to the chat by its @id.
            var conversations: Set<Chat.ID> = []

            for message in fetched {
                guard messages.count < (limit ?? defaultLimit) else { break }
                let attachments = attachmentsByMessage[message.id.rawValue] ?? []
                // An attachment-only message has no text, or just the U+FFFC placeholder
                // Messages stores where the attachment sits in the body.
                // Madrid also renders an attachment placeholder as its guid (`at_0_<UUID>`) on its
                // own line, alone or after the real text: those lines are dropped too.
                let attachmentIDs = Set(attachments.compactMap { $0["@id"]?.stringValue })
                let text =
                    includeAttachments
                    ? message.text.replacingOccurrences(of: "\u{FFFC}", with: "")
                        .split(separator: "\n", omittingEmptySubsequences: false)
                        .map { String($0) }
                        .filter { line in
                            let t = line.trimmingCharacters(in: .whitespaces)
                            return !(attachmentIDs.contains(t) || Self.isAttachmentGUID(t))
                        }
                        .joined(separator: "\n")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    : message.text
                guard !text.isEmpty || !attachments.isEmpty else { continue }

                if let isReadFilter {
                    if isReadFilter {
                        guard message.isRead else { continue }
                    } else {
                        guard !message.isFromMe, !message.isRead else { continue }
                    }
                }

                let sender: String
                if message.isFromMe {
                    sender = "me"
                } else if message.sender == nil {
                    sender = "unknown"
                } else {
                    sender = message.sender!.rawValue
                }

                if let searchTerm {
                    guard text.localizedCaseInsensitiveContains(searchTerm) else {
                        continue
                    }
                }

                var object: [String: Value] = [
                    "@id": .string(message.id.description),
                    "sender": [
                        "@id": .string(sender)
                    ],
                    "text": .string(text),
                    "createdAt": .string(message.date.formatted(.iso8601)),
                    "isRead": .bool(message.isRead),
                ]
                if let readAt = message.readAt {
                    object["dateRead"] = .string(readAt.formatted(.iso8601))
                }
                if !attachments.isEmpty {
                    object["attachment"] = .array(attachments.map { .object($0) })
                }

                if let chatID = message.chatID {
                    if conversations.insert(chatID).inserted {
                        object["isPartOf"] = .object(try self.conversation(for: chatID, in: db))
                    } else {
                        object["isPartOf"] = ["@id": .string(chatID.rawValue)]
                    }
                }

                messages.append(object)
            }

            log.debug("Successfully fetched \(messages.count) messages")
            return [
                "@context": "https://schema.org",
                "@type": "Conversation",
                "hasPart": Value.array(messages.map({ .object($0) })),
            ]
        }

        Tool(
            name: "messages_attachment_read",
            description:
                "Read one attachment of a message, by the @id messages_fetch lists with attachments=true: the file, base64-encoded, with its name, type and size",
            inputSchema: .object(
                properties: [
                    "id": .string(description: "The attachment @id"),
                    "maxBytes": .integer(
                        description: "Refuse files larger than this",
                        default: .int(defaultAttachmentMaxBytes),
                        minimum: 1,
                        maximum: maxAttachmentMaxBytes
                    ),
                ],
                required: ["id"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Read Message Attachment",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try self.checkDatabaseAccess()
            guard let id = arguments["id"]?.stringValue, !id.isEmpty else {
                throw AttachmentError.missingID
            }
            // inputSchema is advertised, not enforced: a present maxBytes
            // of the wrong shape is an error, not a silent default.
            let maxBytes: Int
            switch arguments["maxBytes"] {
            case nil:
                maxBytes = defaultAttachmentMaxBytes
            case .int(let value):
                maxBytes = value
            case .double(let value):
                // JSON Schema counts 30.0 as a valid integer.
                guard let asInt = Int(exactly: value), value.rounded() == value else {
                    throw AttachmentError.maxBytesNotAnInteger
                }
                maxBytes = asInt
            default:
                throw AttachmentError.maxBytesNotAnInteger
            }
            guard maxBytes >= 1, maxBytes <= maxAttachmentMaxBytes else {
                throw AttachmentError.invalidMaxBytes(maxBytes, maxAttachmentMaxBytes)
            }
            return try self.readAttachment(id: id, maxBytes: maxBytes)
        }
    }

    /// The attachments of the given messages (by guid), keyed by message guid, in chat.db
    /// order. Hidden attachments (Messages' own plug-in payloads) are left out.
    /// `at_<n>_<UUID>`: the attachment guid Madrid leaves in place of a placeholder.
    private static func isAttachmentGUID(_ s: String) -> Bool {
        s.range(of: #"^at_\d+_[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}$"#, options: .regularExpression) != nil
    }

    private func attachments(
        ofMessages guids: [String],
        in access: DatabaseAccess
    ) throws -> [String: [[String: Value]]] {
        var result: [String: [[String: Value]]] = [:]
        guard !guids.isEmpty else { return result }
        let raw = try RawDatabase(access)
        defer { raw.close() }
        let chunks = stride(from: 0, to: guids.count, by: 500)
            .map { Array(guids[$0 ..< min($0 + 500, guids.count)]) }
        for chunk in chunks {
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            let sql = """
                SELECT m.guid, a.guid, a.filename, a.transfer_name, a.mime_type, a.total_bytes, a.is_sticker
                FROM message m
                JOIN message_attachment_join j ON j.message_id = m.ROWID
                JOIN attachment a ON a.ROWID = j.attachment_id
                WHERE m.guid IN (\(placeholders)) AND a.hide_attachment = 0
                ORDER BY m.ROWID, a.ROWID
                """
            try raw.query(sql, bindings: chunk) { stmt in
                guard let messageGuid = RawDatabase.text(stmt, 0), let id = RawDatabase.text(stmt, 1)
                else { return }
                var part: [String: Value] = ["@id": .string(id)]
                let filename = RawDatabase.text(stmt, 2)
                if let name = RawDatabase.text(stmt, 3) ?? filename.map({ ($0 as NSString).lastPathComponent }),
                    !name.isEmpty
                {
                    part["name"] = .string(name)
                }
                if let mime = RawDatabase.text(stmt, 4), !mime.isEmpty {
                    part["encodingFormat"] = .string(mime)
                }
                part["contentSize"] = .int(Int(sqlite3_column_int64(stmt, 5)))
                if sqlite3_column_int(stmt, 6) != 0 {
                    part["sticker"] = .bool(true)
                }
                result[messageGuid, default: []].append(part)
            }
        }
        return result
    }

    /// Reads one attachment file under `~/Library/Messages/Attachments`
    /// and returns it base64-encoded.
    private func readAttachment(id: String, maxBytes: Int) throws -> [String: Value] {
        let access = try openDatabase()
        let raw = try RawDatabase(access)
        defer { raw.close() }
        var found: (filename: String?, name: String?, mime: String?)?
        try raw.query(
            "SELECT filename, transfer_name, mime_type FROM attachment WHERE guid = ? LIMIT 1",
            bindings: [id]
        ) { stmt in
            found = (RawDatabase.text(stmt, 0), RawDatabase.text(stmt, 1), RawDatabase.text(stmt, 2))
        }
        guard let found else { throw AttachmentError.notFound(id) }
        guard var path = found.filename, !path.isEmpty else { throw AttachmentError.noFile(id) }
        if path.hasPrefix("~/") {
            path = FileManager.userHomeDirectoryURL.appendingPathComponent(String(path.dropFirst(2))).path
        }
        // Only what sits in the Messages folder is served:
        // an arbitrary path in chat.db must not turn this tool into a file reader.
        // Symlinks are resolved before the check, so a planted link can't pass
        // by its /Messages/Attachments/... spelling alone.
        let (data, resolvedName): (Data, String) = try {
            let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            guard url.path.hasPrefix(messagesDirectoryPath + "/") else {
                throw AttachmentError.outsideMessagesFolder(id)
            }
            guard FileManager.default.isReadableFile(atPath: url.path) else {
                throw AttachmentError.fileMissing(id)
            }
            // A file whose size cannot be read is not readable either; reporting it
            // as zero bytes would slip past the limit instead of failing honestly.
            guard
                let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                let size = attributes[.size] as? Int
            else {
                throw AttachmentError.fileMissing(id)
            }
            guard size <= maxBytes else { throw AttachmentError.tooLarge(id, size, maxBytes) }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            // The checks above name a path,
            // and the open follows whatever that path is by now:
            // a link swapped in after them would lead out of the Messages folder.
            // Check the file that was actually opened.
            guard let openedPath = Self.openedPath(of: handle) else {
                throw AttachmentError.fileMissing(id)
            }
            guard openedPath.hasPrefix(messagesDirectoryPath + "/") else {
                throw AttachmentError.outsideMessagesFolder(id)
            }
            // Read to EOF or one byte past the limit: read(upToCount:) can
            // return short before EOF, so serving a single chunk could
            // silently truncate, and stopping at the limit alone would let
            // a file that grew past it during the read pass as complete.
            var data = Data()
            while data.count <= maxBytes {
                guard let chunk = try handle.read(upToCount: maxBytes + 1 - data.count) else {
                    break
                }
                if chunk.isEmpty { break }
                data.append(chunk)
            }
            guard data.count <= maxBytes else {
                // The file grew past the limit mid-read; the pre-read size
                // is stale and data.count is capped at the limit, so report
                // the size as of now for a number the caller can act on.
                let grownSize =
                    (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int
                    ?? data.count
                throw AttachmentError.tooLarge(id, grownSize, maxBytes)
            }
            return (data, url.lastPathComponent)
        }()
        var part: [String: Value] = [
            "@type": "MediaObject",
            "@id": .string(id),
            "contentSize": .int(data.count),
            "encoding": "base64",
            "content": .string(data.base64EncodedString()),
        ]
        if let name = found.name ?? Optional(resolvedName), !name.isEmpty {
            part["name"] = .string(name)
        }
        if let mime = found.mime, !mime.isEmpty {
            part["encodingFormat"] = .string(mime)
        }
        return part
    }

    /// The path of the file that an open handle refers to,
    /// as the kernel reports it after following any symbolic links.
    private static func openedPath(of handle: FileHandle) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(handle.fileDescriptor, F_GETPATH, &buffer) != -1 else { return nil }
        return buffer.withUnsafeBufferPointer { $0.baseAddress.map { String(cString: $0) } }
    }

    private enum AttachmentError: LocalizedError {
        case missingID
        case notFound(String)
        case noFile(String)
        case outsideMessagesFolder(String)
        case fileMissing(String)
        case tooLarge(String, Int, Int)
        case invalidMaxBytes(Int, Int)
        case maxBytesNotAnInteger

        var errorDescription: String? {
            switch self {
            case .missingID: return "attachment id is required"
            case .notFound(let id): return "no attachment \(id) in the Messages database"
            case .noFile(let id): return "attachment \(id) has no file (not downloaded on this Mac)"
            case .outsideMessagesFolder(let id): return "attachment \(id) is not stored in the Messages folder"
            case .fileMissing(let id): return "the file of attachment \(id) is missing or unreadable"
            case .tooLarge(let id, let size, let max):
                return "attachment \(id) is \(size) bytes, more than the \(max) allowed"
            case .invalidMaxBytes(let maxBytes, let ceiling):
                return "maxBytes \(maxBytes) is out of range; pass between 1 and \(ceiling)"
            case .maxBytesNotAnInteger:
                return "maxBytes must be an integer"
            }
        }
    }

    /// A second, read-only SQLite connection, for the tables the iMessage
    /// package does not model (attachments). It uses `immutable=1` whenever the package does:
    /// when the database's write-ahead log is unreadable.
    private final class RawDatabase {
        private var handle: OpaquePointer?
        private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

        init(_ access: DatabaseAccess) throws {
            let options = access.immutable ? "immutable=1" : "mode=ro"
            let uri = "file:\(access.path)?\(options)"
            var h: OpaquePointer?
            let rc = sqlite3_open_v2(uri, &h, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX, nil)
            guard rc == SQLITE_OK, let h else {
                let message = h.map { String(cString: sqlite3_errmsg($0)) } ?? "sqlite error \(rc)"
                if let h { sqlite3_close(h) }
                throw DatabaseAccessError.attachmentsQueryFailed(message)
            }
            sqlite3_busy_timeout(h, 1000)
            handle = h
        }

        func close() {
            if let handle { sqlite3_close(handle) }
            handle = nil
        }

        func query(_ sql: String, bindings: [String], _ row: (OpaquePointer) throws -> Void) throws {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                throw DatabaseAccessError.attachmentsQueryFailed(String(cString: sqlite3_errmsg(handle)))
            }
            defer { sqlite3_finalize(stmt) }
            for (i, value) in bindings.enumerated() {
                sqlite3_bind_text(stmt, Int32(i + 1), value, -1, RawDatabase.transient)
            }
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_ROW {
                    try row(stmt)
                } else if rc == SQLITE_DONE {
                    return
                } else {
                    throw DatabaseAccessError.attachmentsQueryFailed(String(cString: sqlite3_errmsg(handle)))
                }
            }
        }

        static func text(_ stmt: OpaquePointer, _ column: Int32) -> String? {
            sqlite3_column_text(stmt, column).map { String(cString: $0) }
        }
    }

    /// Describes the chat a message belongs to:
    /// its identifier, its display name (group chats) and its participants.
    private func conversation(
        for chatID: Chat.ID,
        in db: iMessage.Database
    ) throws -> [String: Value] {
        var conversation: [String: Value] = [
            "@id": .string(chatID.rawValue)
        ]

        let request = FetchRequest<Chat>(predicate: .id(chatID), limit: 1)
        if let chat = try db.fetch(request).first {
            if let name = chat.displayName, !name.isEmpty {
                conversation["name"] = .string(name)
            }
            conversation["participant"] = .array(
                chat.participants.map { .object(["@id": .string($0.rawValue)]) }
            )
        }

        return conversation
    }

    private var canAccessDatabase: Bool {
        FileManager.default.isReadableFile(atPath: messagesDatabasePath)
    }

    /// Throws unless the Messages database is readable.
    ///
    /// A tool call can arrive when nobody is at the Mac, so it never shows an alert.
    private func checkDatabaseAccess() throws {
        guard canAccessDatabase else { throw missingGrant }
    }

    private enum ArgumentError: LocalizedError {
        case invalid(String)

        var errorDescription: String? {
            switch self {
            case .invalid(let message):
                return "Invalid argument: \(message)"
            }
        }
    }

    private enum DatabaseAccessError: LocalizedError {
        case invalidParticipants
        case attachmentsQueryFailed(String)

        var errorDescription: String? {
            switch self {
            case .invalidParticipants:
                return "Invalid participants provided"
            case .attachmentsQueryFailed(let message):
                return "Reading attachments from the Messages database failed: \(message)"
            }
        }
    }

    /// An open connection and the path it reads.
    private struct DatabaseAccess {
        let database: iMessage.Database
        /// Where `database` was opened.
        let path: String

        /// Whether `database` was opened without its write-ahead log.
        /// Other connections on the same file must open it the same way,
        /// or the privacy checks that made Madrid fall back refuse them.
        var immutable: Bool {
            database.accessMode == .immutable
        }
    }

    private func openDatabase() throws -> DatabaseAccess {
        try checkDatabaseAccess()
        return DatabaseAccess(
            database: try iMessage.Database(path: messagesDatabasePath),
            path: messagesDatabasePath
        )
    }
}
