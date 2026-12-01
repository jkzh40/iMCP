import Foundation
import OSLog
import TSRP

private let log = Logger.service("voiceMemos")
private let missingGrant = FullDiskAccess.MissingGrant(data: "the Voice Memos library")
private let databaseFileName = "CloudRecordings.db"
private let defaultLimit = 30
private let defaultAudioMaxBytes = 25 * 1024 * 1024
private let maxAudioMaxBytes = 100 * 1024 * 1024

/// Reads recordings from the Voice Memos library on the Mac,
/// including recordings synced from other devices through iCloud.
///
/// [TSRP](https://github.com/mattt/TSRP) reads the library;
/// this service checks that iMCP can read it and describes the results.
final class VoiceMemosService: Service {
    static let shared = VoiceMemosService()

    func activate() async throws {
        guard canAccessStore else {
            await FullDiskAccess.showMissingGrantAlert(for: missingGrant)
            throw missingGrant
        }
    }

    var isActivated: Bool {
        get async { canAccessStore }
    }

    var tools: [Tool] {
        Tool(
            name: "voice_memos_fetch",
            description:
                "Fetch recordings from Voice Memos, newest first, with their titles, folders, and durations",
            inputSchema: .object(
                properties: [
                    "query": .string(
                        description: "Text to match in recording titles, ignoring case and diacritics"
                    ),
                    "folder": .string(
                        description: "Name of a Voice Memos folder to read (case-insensitive)"
                    ),
                    "start": .string(
                        description:
                            "Start of the date range (inclusive). ISO 8601 format. If timezone is omitted, local time is assumed. Date-only uses local midnight.",
                        format: .dateTime
                    ),
                    "end": .string(
                        description:
                            "End of the date range (exclusive). ISO 8601 format. If timezone is omitted, local time is assumed. A date-only value includes that whole day.",
                        format: .dateTime
                    ),
                    "recentlyDeleted": .boolean(
                        description:
                            "Fetch recordings from Recently Deleted instead of the library",
                        default: false
                    ),
                    "limit": .integer(
                        description: "Maximum recordings to return",
                        default: .int(defaultLimit),
                        minimum: 1
                    ),
                    "cursor": .string(
                        description: "The nextCursor value from a previous voice_memos_fetch, to fetch the next page"
                    ),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Fetch Voice Memos",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            var request = TSRP.Recording.FetchRequest(
                limit: try self.argument("limit", in: arguments, as: \.intValue) ?? defaultLimit
            )
            guard request.limit >= 1 else {
                throw ArgumentError.invalid("limit must be a positive integer")
            }
            request.query = try self.argument("query", in: arguments, as: \.stringValue)
            if try self.argument("recentlyDeleted", in: arguments, as: \.boolValue) == true {
                request.scope = .recentlyDeleted
            }
            if let start = try self.argument("start", in: arguments, as: \.stringValue) {
                guard
                    let parsed = ISO8601DateFormatter.parsedLenientISO8601Date(
                        fromISO8601String: start
                    )
                else {
                    throw ArgumentError.invalid("start must be an ISO 8601 date")
                }
                request.startDate = Calendar.current.normalizedStartDate(
                    from: parsed.date,
                    isDateOnly: parsed.isDateOnly
                )
            }
            if let end = try self.argument("end", in: arguments, as: \.stringValue) {
                guard
                    let parsed = ISO8601DateFormatter.parsedLenientISO8601Date(
                        fromISO8601String: end
                    )
                else {
                    throw ArgumentError.invalid("end must be an ISO 8601 date")
                }
                request.endDate = Calendar.current.normalizedEndDate(
                    from: parsed.date,
                    isDateOnly: parsed.isDateOnly
                )
            }
            if let cursor = try self.argument("cursor", in: arguments, as: \.stringValue) {
                guard let parsed = TSRP.Recording.FetchRequest.Cursor(cursor) else {
                    throw ArgumentError.invalid("cursor must be a nextCursor value from voice_memos_fetch")
                }
                request.cursor = parsed
            }
            let folderName = try self.argument("folder", in: arguments, as: \.stringValue)

            try self.checkRecordingsAccess()
            return try await self.withStore { store in
                if let folderName {
                    request.folder = try await self.folderID(named: folderName, in: store)
                }
                let result = try await store.search(request)
                var items: [Value] = []
                for recording in result.recordings {
                    items.append(recording.value(file: await store.audioFile(for: recording)))
                }

                var list: [String: Value] = [
                    "@context": "https://schema.org",
                    "@type": "ItemList",
                    "name": "Voice Memos",
                    "numberOfItems": .int(items.count),
                    "itemListElement": .array(items),
                ]
                if let nextCursor = result.nextCursor {
                    list["nextCursor"] = .string(nextCursor.description)
                }
                return Value.object(list)
            }
        }

        Tool(
            name: "voice_memo_transcript_fetch",
            description: "Fetch the transcript that Voice Memos made of a recording",
            inputSchema: .object(
                properties: [
                    "id": .string(
                        description: "Identifier of the recording, as returned by voice_memos_fetch"
                    ),
                    "timestamps": .boolean(
                        description:
                            "Include each transcribed word with its start and end time in seconds",
                        default: false
                    ),
                ],
                required: ["id"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Fetch Voice Memo Transcript",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            let id = try self.recordingIdentifier(from: arguments)
            let includesTimestamps =
                try self.argument("timestamps", in: arguments, as: \.boolValue) ?? false
            try self.checkRecordingsAccess()

            let transcript = try await self.withStore { store -> TSRP.Transcript in
                let recording = try await store.recording(for: id)
                guard let transcript = try await store.transcript(for: recording) else {
                    throw RecordingError.notTranscribed(id)
                }
                return transcript
            }

            var object: [String: Value] = [
                "@id": .string(id.description),
                "text": .string(transcript.text.trimmingCharacters(in: .whitespacesAndNewlines)),
            ]
            if let locale = transcript.locale {
                object["inLanguage"] = .string(locale.identifier(.bcp47))
            }
            if includesTimestamps {
                object["segment"] = .array(transcript.segments.compactMap(\.value))
            }
            return Value.object(object)
        }

        Tool(
            name: "voice_memo_audio_fetch",
            description: "Fetch the audio of a Voice Memos recording",
            inputSchema: .object(
                properties: [
                    "id": .string(
                        description: "Identifier of the recording, as returned by voice_memos_fetch"
                    ),
                    "maxBytes": .integer(
                        description: "Refuse audio files larger than this",
                        default: .int(defaultAudioMaxBytes),
                        minimum: 1,
                        maximum: maxAudioMaxBytes
                    ),
                ],
                required: ["id"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Fetch Voice Memo Audio",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            let id = try self.recordingIdentifier(from: arguments)
            let maxBytes =
                try self.argument("maxBytes", in: arguments, as: \.intValue) ?? defaultAudioMaxBytes
            guard maxBytes >= 1, maxBytes <= maxAudioMaxBytes else {
                throw ArgumentError.invalid("maxBytes must be between 1 and \(maxAudioMaxBytes)")
            }
            try self.checkRecordingsAccess()

            let audio = try await self.withStore { store -> (mimeType: String, data: Data) in
                let recording = try await store.recording(for: id)
                guard let file = await store.audioFile(for: recording) else {
                    throw TSRP.VoiceMemosError.audioFileNotFound(id)
                }
                guard let mimeType = file.playableMIMEType else {
                    throw RecordingError.unsupportedFormat(id, file.url.pathExtension)
                }
                guard file.size <= maxBytes else {
                    throw RecordingError.tooLarge(id, file.size, maxBytes)
                }
                return (mimeType, try Data(contentsOf: file.url))
            }
            return Value.data(mimeType: audio.mimeType, audio.data)
        }
    }

    // MARK: - Recordings Access

    /// The `Recordings` folder at its default location.
    private var defaultRecordingsDirectory: URL {
        TSRP.Store.defaultRoot
    }

    /// Throws unless the Voice Memos library is readable.
    ///
    /// The grant has to cover the `Recordings` folder, not just the database file.
    /// The library is a WAL-mode SQLite database, so SQLite also opens the `-wal` and
    /// `-shm` files next to it, and the audio files, which hold the transcripts,
    /// sit beside the database.
    private func checkRecordingsAccess() throws {
        guard canAccessStore else { throw missingGrant }
    }

    /// Returns an optional argument, or throws if it is present with the wrong type.
    private func argument<T>(
        _ name: String,
        in arguments: [String: Value],
        as transform: (Value) -> T?
    ) throws -> T? {
        guard let value = arguments[name], !value.isNull else { return nil }
        guard let result = transform(value) else {
            throw ArgumentError.invalid("\(name) has the wrong type")
        }
        return result
    }

    /// The recording identifier passed as the `id` argument,
    /// as the string that voice_memos_fetch returns or as an integer.
    private func recordingIdentifier(from arguments: [String: Value]) throws -> TSRP.Recording.ID {
        if let identifier = arguments["id"]?.stringValue, let id = TSRP.Recording.ID(identifier) {
            return id
        }
        if let id = arguments["id"]?.intValue {
            return TSRP.Recording.ID(rawValue: Int64(id))
        }
        throw ArgumentError.invalid("id must be the identifier of a recording")
    }

    /// The identifier of the folder with a name, ignoring case and diacritics.
    private func folderID(named name: String, in store: TSRP.Store) async throws -> TSRP.Folder.ID {
        let folders = try await store.folders()
        let match = folders.first {
            $0.name?.compare(name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }
        guard let match else {
            throw RecordingError.folderNotFound(name, folders.compactMap(\.name))
        }
        return match.id
    }

    private var canAccessStore: Bool {
        FileManager.default.isReadableFile(
            atPath: defaultRecordingsDirectory.appendingPathComponent(databaseFileName).path
        )
    }

    /// Runs an operation on the store.
    ///
    /// Errors from TSRP are rethrown as `StoreError`, which describes them for the client.
    private func withStore<T>(_ operation: (TSRP.Store) async throws -> T) async throws -> T {
        do {
            return try await operation(TSRP.Store(root: defaultRecordingsDirectory))
        } catch let error as TSRP.VoiceMemosError {
            throw StoreError(underlying: error)
        }
    }

    // MARK: - Errors

    // The server reports a tool's error by interpolating it,
    // so each error type describes itself with its readable message.
    private enum ArgumentError: LocalizedError, CustomStringConvertible {
        case invalid(String)

        var description: String { localizedDescription }

        var errorDescription: String? {
            switch self {
            case .invalid(let message):
                return "Invalid argument: \(message)"
            }
        }
    }

    private enum RecordingError: LocalizedError, CustomStringConvertible {
        case folderNotFound(String, [String])
        case notTranscribed(TSRP.Recording.ID)
        case unsupportedFormat(TSRP.Recording.ID, String)
        case tooLarge(TSRP.Recording.ID, Int, Int)

        var description: String { localizedDescription }

        var errorDescription: String? {
            switch self {
            case .folderNotFound(let name, let names):
                let available =
                    names.isEmpty ? "there are no folders" : "the folders are \(names.joined(separator: ", "))"
                return "No Voice Memos folder is named \(name); \(available)"
            case .notTranscribed(let id):
                return
                    "The recording with identifier \(id) has no transcript; open the recording in Voice Memos and show its transcript to create one"
            case .unsupportedFormat(let id, let fileExtension):
                return
                    "The audio of the recording with identifier \(id) is in a format this tool does not return (\(fileExtension.isEmpty ? "unknown" : fileExtension))"
            case .tooLarge(let id, let size, let maxBytes):
                return
                    "The audio of the recording with identifier \(id) is \(size) bytes, which is more than maxBytes (\(maxBytes))"
            }
        }
    }

    /// An error from TSRP, with a description for the client.
    /// TSRP's errors conform only to `LocalizedError`,
    /// so interpolating one would show its case name instead of its message.
    private struct StoreError: LocalizedError, CustomStringConvertible {
        let underlying: TSRP.VoiceMemosError

        var description: String { localizedDescription }

        var errorDescription: String? {
            switch underlying {
            case .storeNotFound:
                return
                    "There is no Voice Memos library in ~/Library/Group Containers/group.com.apple.VoiceMemos.shared/Recordings. Open Voice Memos on this Mac once, then try again."
            case .storeNotReadable:
                return FullDiskAccess.MissingGrant(data: "the Voice Memos library or its write-ahead log files")
                    .localizedDescription
            case .audioFileNotFound(let id):
                return
                    "The audio file of the recording with identifier \(id) is not on this Mac; open the recording in Voice Memos to download it"
            case .invalidLimit:
                return "Invalid argument: \(underlying.localizedDescription)"
            default:
                return underlying.localizedDescription
            }
        }
    }
}

// MARK: -

extension TSRP.Recording {
    /// The recording as a JSON object for tool output, with what its audio file adds.
    func value(file: TSRP.AudioFile?) -> Value {
        let duration = (self.duration ?? 0) > 0 ? self.duration : file?.duration
        var object: [String: Value] = [
            "@id": .string(id.description),
            "hasAudio": .bool(file?.playableMIMEType != nil),
        ]
        if let title {
            object["title"] = .string(title)
        }
        if let date {
            object["date"] = .string(date.formatted(.iso8601))
        }
        // A damaged file or database can hold a duration too large for an integer.
        if let duration, let totalSeconds = Int(exactly: duration.rounded()) {
            let hours = totalSeconds / 3600
            let minutes = totalSeconds % 3600 / 60
            let seconds = totalSeconds % 60
            if hours > 0 {
                object["duration"] = .string("\(hours)h \(minutes)m \(seconds)s")
            } else if minutes > 0 {
                object["duration"] = .string("\(minutes)m \(seconds)s")
            } else {
                object["duration"] = .string("\(seconds)s")
            }
            object["durationSeconds"] = .double((duration * 10).rounded() / 10)
        }
        if let name = folder?.name {
            object["folder"] = .string(name)
        }
        // Without the audio file, whether a transcript exists is unknown.
        if let file {
            object["transcribed"] = .bool(file.hasTranscript)
        }
        if let deletionDate {
            object["dateDeleted"] = .string(deletionDate.formatted(.iso8601))
        }
        return .object(object)
    }
}

extension TSRP.AudioFile {
    /// The MIME type to send the audio with, when it is a format clients can play.
    ///
    /// MPEG-4 audio uses `audio/mp4`, the registered type, rather than the
    /// `audio/x-m4a` that macOS declares; QuickTime audio has no registered type,
    /// so it uses the one that macOS declares, `audio/x-quicktime`.
    var playableMIMEType: String? {
        if contentType?.conforms(to: .mpeg4Audio) == true {
            return "audio/mp4"
        }
        return mimeType
    }
}

extension TSRP.Transcript.Segment {
    /// The segment as a JSON object for tool output, or nil for a run of spaces.
    var value: Value? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        var object: [String: Value] = ["text": .string(text)]
        if let timeRange {
            object["start"] = .double(timeRange.lowerBound)
            object["end"] = .double(timeRange.upperBound)
        }
        return .object(object)
    }
}
