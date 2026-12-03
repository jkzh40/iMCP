import Foundation

private let defaultLibrarySearchLimit = 25
private let maximumLibrarySearchLimit = 100

/// The Music service's tools that search the library and change playlists, through Music's scripting interface.
///
/// Every value reaches the script as a handler argument, never as source text.
/// Only playlists that the person made change: Music's own playlists, such as the library, never do,
/// so removing a track can never delete it from the library.
/// The tools that change things run only while "Allow writes" is on for Music (see `ServiceWrites`).
extension MusicService {
    @ToolBuilder var playlistEditingTools: [Tool] {
        Tool(
            name: "music_library_search",
            description:
                "Search the songs in the user's Music library by name, artist, or album. Returns each track's ID for music_playlist_add_tracks.",
            inputSchema: .object(
                properties: [
                    "query": .string(description: "Text to search for"),
                    "limit": .integer(
                        description: "Maximum number of tracks to return",
                        default: .int(defaultLibrarySearchLimit),
                        minimum: 1,
                        maximum: maximumLibrarySearchLimit
                    ),
                ],
                required: ["query"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Search Music Library",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            let query = try Self.nonEmptyString(arguments["query"], name: "query")
            let limit = try Self.librarySearchLimit(arguments["limit"])
            let result = try await self.runPlaylistScript(
                .init("searchLibrary", [.string(query), .string(String(limit))])
            )
            return self.tracks(from: result)
        }

        Tool(
            name: "music_playlists_create",
            description: "Create an empty playlist in the user's Music library.",
            inputSchema: .object(
                properties: [
                    "name": .string(description: "Name of the new playlist")
                ],
                required: ["name"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Create Playlist",
                readOnlyHint: false,
                destructiveHint: false,
                openWorldHint: false
            )
        ) { arguments in
            let name = try Self.nonEmptyString(arguments["name"], name: "name")
            let result = try await self.runPlaylistScript(.init("createPlaylist", [.string(name)]))
            return try self.playlistSummary(from: result)
        }

        Tool(
            name: "music_playlists_rename",
            description: "Rename a playlist that the user made, including a smart playlist.",
            inputSchema: .object(
                properties: [
                    "id": .string(description: "The playlist's ID, from music_playlists_list"),
                    "name": .string(description: "New name for the playlist"),
                ],
                required: ["id", "name"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Rename Playlist",
                readOnlyHint: false,
                destructiveHint: true,
                idempotentHint: true,
                openWorldHint: false
            )
        ) { arguments in
            let id = try Self.playlistID(from: arguments["id"])
            let name = try Self.nonEmptyString(arguments["name"], name: "name")
            let result = try await self.runPlaylistScript(.init("renamePlaylist", [.string(id), .string(name)]))
            return try self.playlistSummary(from: result)
        }

        Tool(
            name: "music_playlists_delete",
            description:
                "Delete a playlist that the user made, including a smart playlist. Its tracks stay in the library. Folders can't be deleted this way. This cannot be undone.",
            inputSchema: .object(
                properties: [
                    "id": .string(description: "The playlist's ID, from music_playlists_list")
                ],
                required: ["id"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Delete Playlist",
                readOnlyHint: false,
                destructiveHint: true,
                idempotentHint: true,
                openWorldHint: false
            )
        ) { arguments in
            let id = try Self.playlistID(from: arguments["id"])
            _ = try await self.runPlaylistScript(.init("deletePlaylist", [.string(id)]))
            return Value.object(["deleted": .bool(true), "id": .string(id)])
        }

        Tool(
            name: "music_playlist_add_tracks",
            description:
                "Add library tracks to the end of a playlist that the user made, in the order given. Smart playlists choose their own tracks and can't be changed. Every ID is checked before any track is added.",
            inputSchema: .object(
                properties: [
                    "id": .string(description: "The playlist's ID, from music_playlists_list"),
                    "tracks": .array(
                        description:
                            "Track IDs, from music_library_search or music_playlist_tracks. A track listed twice is added twice.",
                        items: .string(),
                        minItems: 1
                    ),
                ],
                required: ["id", "tracks"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Add Tracks to Playlist",
                readOnlyHint: false,
                destructiveHint: false,
                openWorldHint: false
            )
        ) { arguments in
            let id = try Self.playlistID(from: arguments["id"])
            let trackIDs = try Self.trackIDs(from: arguments["tracks"])
            let result = try await self.runPlaylistScript(.init("addTracks", [.string(id), .strings(trackIDs)]))
            return try self.playlistSummary(from: result)
        }

        Tool(
            name: "music_playlist_remove_tracks",
            description:
                "Remove tracks from a playlist that the user made. Every copy of each track in the playlist is removed. The tracks stay in the library.",
            inputSchema: .object(
                properties: [
                    "id": .string(description: "The playlist's ID, from music_playlists_list"),
                    "tracks": .array(
                        description: "Track IDs, from music_playlist_tracks",
                        items: .string(),
                        minItems: 1
                    ),
                ],
                required: ["id", "tracks"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Remove Tracks from Playlist",
                readOnlyHint: false,
                destructiveHint: true,
                idempotentHint: true,
                openWorldHint: false
            )
        ) { arguments in
            let id = try Self.playlistID(from: arguments["id"])
            let trackIDs = try Self.trackIDs(from: arguments["tracks"])
            let result = try await self.runPlaylistScript(.init("removeTracks", [.string(id), .strings(trackIDs)]))
            return try self.playlistSummary(from: result)
        }
    }

    /// The script behind the playlist tools.
    ///
    /// A failed check raises an error whose message the tool returns.
    /// `changeablePlaylist` admits only playlists that the person made:
    /// folders never, and smart playlists only when `allowsSmart` is true.
    static let playlistEditingScript = """
        on changeablePlaylist(playlistID, allowsSmart)
            tell application "Music"
                set matches to (every user playlist whose persistent ID is playlistID)
                if (count of matches) is 0 then error "No playlist that the user made has ID " & playlistID & ". Use music_playlists_list to find playlist IDs." number 1001
                set thePlaylist to item 1 of matches
                if (special kind of thePlaylist) is folder then error "\\"" & (name of thePlaylist) & "\\" is a folder, which these tools don't change." number 1002
                if (special kind of thePlaylist) is not none then error "\\"" & (name of thePlaylist) & "\\" is managed by Music and can't be changed." number 1002
                if (smart of thePlaylist) and not allowsSmart then error "\\"" & (name of thePlaylist) & "\\" is a smart playlist, so Music chooses its tracks." number 1002
                return thePlaylist
            end tell
        end changeablePlaylist

        on summary(thePlaylist)
            tell application "Music" to return {persistent ID of thePlaylist, name of thePlaylist, count of tracks of thePlaylist}
        end summary

        on libraryTrack(trackID)
            tell application "Music"
                set matches to (every track of library playlist 1 whose persistent ID is trackID)
                if (count of matches) is 0 then error "No library track has ID " & trackID & "." number 1003
                return item 1 of matches
            end tell
        end libraryTrack

        on searchLibrary(query, limitText)
            tell application "Music"
                set found to search library playlist 1 for query only songs
                set maximumCount to limitText as integer
                if (count of found) > maximumCount then set found to items 1 thru maximumCount of found
                set results to {}
                repeat with aTrack in found
                    set end of results to {persistent ID of aTrack, name of aTrack, artist of aTrack, album of aTrack, duration of aTrack}
                end repeat
                return results
            end tell
        end searchLibrary

        on createPlaylist(playlistName)
            tell application "Music" to set thePlaylist to make new user playlist with properties {name:playlistName}
            return my summary(thePlaylist)
        end createPlaylist

        on renamePlaylist(playlistID, playlistName)
            set thePlaylist to my changeablePlaylist(playlistID, true)
            tell application "Music" to set name of thePlaylist to playlistName
            return my summary(thePlaylist)
        end renamePlaylist

        on deletePlaylist(playlistID)
            set thePlaylist to my changeablePlaylist(playlistID, true)
            tell application "Music" to delete thePlaylist
            return {}
        end deletePlaylist

        on addTracks(playlistID, trackIDs)
            set thePlaylist to my changeablePlaylist(playlistID, false)
            set theTracks to {}
            repeat with trackID in trackIDs
                set end of theTracks to my libraryTrack(trackID as text)
            end repeat
            tell application "Music"
                repeat with aTrack in theTracks
                    duplicate (contents of aTrack) to thePlaylist
                end repeat
            end tell
            return my summary(thePlaylist)
        end addTracks

        on removeTracks(playlistID, trackIDs)
            set thePlaylist to my changeablePlaylist(playlistID, false)
            tell application "Music"
                repeat with trackID in trackIDs
                    delete (every track of thePlaylist whose persistent ID is (trackID as text))
                end repeat
            end tell
            return my summary(thePlaylist)
        end removeTracks
        """

    private func runPlaylistScript(_ subroutine: NSAppleScript.Subroutine) async throws -> NSAppleEventDescriptor {
        try await executeAppleScript(Self.playlistEditingScript, calling: subroutine)
    }

    /// The playlist's ID, name, and track count, from the script's `summary` handler.
    private func playlistSummary(from descriptor: NSAppleEventDescriptor) throws -> Value {
        let fields = listItems(from: descriptor)
        guard fields.count >= 3, let id = fields[0].stringValue else {
            throw NSError(
                domain: "MusicServiceError",
                code: 5,
                userInfo: [NSLocalizedDescriptionKey: "Unexpected Music app response"]
            )
        }
        return [
            "id": .string(id),
            "name": .string(fields[1].stringValue ?? ""),
            "trackCount": .int(Int(fields[2].int32Value)),
        ]
    }

    private func tracks(from descriptor: NSAppleEventDescriptor) -> [MusicPlaylistTrack] {
        listItems(from: descriptor).compactMap { item in
            let fields = listItems(from: item)
            guard fields.count >= 5, let id = fields[0].stringValue else { return nil }
            let duration = fields[4].doubleValue
            return MusicPlaylistTrack(
                id: id,
                name: fields[1].stringValue ?? "",
                artist: fields[2].stringValue ?? "",
                album: fields[3].stringValue ?? "",
                duration: duration > 0 ? duration : nil
            )
        }
    }

    static func nonEmptyString(_ value: Value?, name: String) throws -> String {
        guard let string = value?.stringValue, !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw NSError(
                domain: "MusicServiceError",
                code: 17,
                userInfo: [NSLocalizedDescriptionKey: "\(name) must be a non-empty string"]
            )
        }
        return string
    }

    static func librarySearchLimit(_ value: Value?) throws -> Int {
        guard let value, !value.isNull else { return defaultLibrarySearchLimit }
        guard let limit = exactInt(from: value), (1 ... maximumLibrarySearchLimit).contains(limit) else {
            throw NSError(
                domain: "MusicServiceError",
                code: 15,
                userInfo: [
                    NSLocalizedDescriptionKey: "Limit must be an integer between 1 and \(maximumLibrarySearchLimit)"
                ]
            )
        }
        return limit
    }

    /// Parses a `tracks` argument: a non-empty array of 16-digit hexadecimal persistent IDs.
    ///
    /// - Returns: The IDs in uppercase, as Music reports them, in the order given.
    static func trackIDs(from value: Value?) throws -> [String] {
        func invalid() -> NSError {
            NSError(
                domain: "MusicServiceError",
                code: 18,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Tracks must be a non-empty array of 16-digit hexadecimal track IDs from music_library_search or music_playlist_tracks"
                ]
            )
        }
        guard let values = value?.arrayValue, !values.isEmpty else { throw invalid() }
        return try values.map { value in
            guard let id = value.stringValue?.uppercased(), id.count == 16, id.allSatisfy(\.isHexDigit) else {
                throw invalid()
            }
            return id
        }
    }
}
