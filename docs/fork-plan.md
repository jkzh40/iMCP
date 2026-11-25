# iMCP fork plan

Fork of [mattt/iMCP](https://github.com/mattt/iMCP) at
[jkzh40/iMCP](https://github.com/jkzh40/iMCP).
Research and decisions date from 2026-11-24.
Upstream base: `8967760` (#384, Notes create).

## Goal

Run one signed Mac app that gives agents and a CLI/TUI access to Apple
Reminders, Calendar, Notes, Messages, and the other personal services.
Close the feature gaps against the dedicated tools.
Minimize the number of installed helper apps and permission holders.
Run it persistently on `m1`.

## Decisions

| # | Decision | Status |
|---|---|---|
| D1 | Use iMCP as the foundation and fork it. Rationale: broadest service coverage, one app owns all permissions, native frameworks, active upstream, MIT. | Decided |
| D2 | Fork to `jkzh40/iMCP` and clone to `~/Developer/tools/iMCP`. `upstream` remote tracks `mattt/iMCP`. | Done |
| D3 | Unify Messages into the fork. iMCP's Messages tools are far behind `imsg`, so the fork links `IMsgCore` and exposes `imsg` features as iMCP tools under the same write and confirmation gates. | Decided |
| D4 | Never auto-approve outbound actions (sends). Forward the confirmation to a human through MCP elicitation, with the app window as fallback. An agent must not answer its own confirmation. | Decided |
| D5 | Add a CLI/TUI as a parallel entry point to the same tools. Shape: a separate binary (D10, see [CLI and TUI](#cli-and-tui)). | Decided |
| D6 | Run persistently on `m1` in its logged-in GUI session. | Decided |
| D7 | Sign with the free Personal Team `ZAVJ65P2T8` (personal Apple ID), not an employer team. | Decided |
| D8 | One unsandboxed app with Full Disk Access. It reaches private databases, the `imsg` bridge queue, and private frameworks. No separate Full Disk Access helper. | Decided |
| D9 | The fork owns Messages helper injection. Remove Homebrew `imsg` and `local.jack.imsg-bridge.plist` from `m1` once the fork's Messages tools replace them. | Decided |
| D10 | The CLI/TUI is a separate binary with its own signing identifier. Rationale: it scales with heavier CLI and TUI dependencies and keeps the MCP proxy minimal and close to upstream. | Decided |
| D11 | Weather and Home stay disabled until the paid-team decision. Remove the WeatherKit entitlement and do not build the Home helper. Keep their code so a paid team can re-enable them. | Decided |

## Open decisions

1. **Paid membership.** Deferred. A personal membership (US$99/yr) re-enables Weather and Home (D11)
   and adds notarization. An alternative for Weather alone is a keyless weather API backend.

Resolved: signing team (D7), sandbox model (D8), Messages bridge ownership (D9),
CLI shape (D10), Weather and Home for now (D11).

## Background research

### First-party options

Apple ships no first-party CLI or agent integration for Reminders, Calendar, or Notes.

- WWDC26 brought MCP to Xcode 27 only, for coding agents.
- Siri, Apple Intelligence, and App Intents gained no MCP client or server support.
  macOS 26.1 beta code had hinted at MCP in App Intents. That did not ship.
- App Intents remain the Siri, Shortcuts, and Spotlight surface.

Apple's building blocks that third-party tools use:

| Surface | Reminders | Calendar | Notes | Note |
|---|---|---|---|---|
| EventKit | yes | yes | no | Public and stable. Syncs through iCloud. |
| AppleScript/JXA | yes | yes | yes | Only supported Notes scripting. Lossy for edits. |
| `shortcuts` CLI | yes | yes | yes | Runs user-built Shortcuts. |
| Database or private frameworks | sections, tags | n/a | full fidelity | Needs Full Disk Access. Can break on macOS updates. |

### Third-party landscape (GitHub data on 2026-11-24)

| Tool | Domain | Stars | Mechanism | Note |
|---|---|---|---|---|
| mattt/iMCP | many | 2,002 | Native frameworks, read-only SQLite, AppleScript | Menu bar app plus stdio proxy. MIT. |
| supermemoryai/apple-mcp | many | 3,114 | AppleScript | Archived 2025. Avoid. |
| openclaw/remindctl | Reminders | 429 | EventKit | Most robust CLI. |
| BRO3886/rem | Reminders | 159 | EventKit plus private ReminderKit | Tags, flags, shared lists. MIT. |
| viticci/remctl (RemCTL) | Reminders | 670 | EventKit, ReminderKit, DB | Near full fidelity. Full Disk Access, signed helper app. MIT. |
| keith/reminders-cli | Reminders | 932 | EventKit | Minimal. |
| BRO3886/ical | Calendar | 98 | EventKit | Richest Calendar CLI. MIT. |
| FradSer/mcp-server-apple-events | Reminders, Calendar | 238 | EventKit | Dedicated MCP. |
| sweetrb/apple-notes-mcp | Notes | 199 | AppleScript, Shortcuts bridges, read-only DB, opt-in private API | Richest released Notes tool. MIT. |
| antoniorodr/memo | Notes | 372 | AppleScript | Standard Notes CLI. Used by OpenClaw and Hermes skills. |
| NotesCTL (Viticci) | Notes | n/a | Reverse engineered | Club MacStories beta. Open source announced for fall 2026. |
| openclaw/imsg | Messages | 1,418 | SQLite, AppleScript, injected IMCore helper | Installed on `m1`. MIT. |
| openclaw/mcporter | MCP client | 5,143 | n/a | Calls MCP tools from the shell. Can generate a CLI from a server. |

Commercial multi-app MCP servers exist: Macuse, Orchard, LMCP, Claunnector.
They were not evaluated.

## iMCP assessment

### Architecture

```
MCP client ──stdio──▶ imcp-server ──Unix socket──▶ iMCP.app ──▶ EventKit / SQLite / AppleScript
                      (CLI/, ~1.1k lines)          (App/, ~21.5k lines)
```

- `imcp-server` is a stdio-to-socket proxy with no tool logic and no arguments.
- `iMCP.app` owns every tool, every TCC grant, the approval dialogs, and settings.
- The socket lives in the app container:
  `~/Library/Containers/<bundle-id>/Data/Library/Caches/imcp.sock`.
- Both ends verify the peer's code signature (`CLI/LocalSocket.swift`, `CodeRequirement`).
  The requirement pins the signing identifier and team `TTY35UM57S`.
  Debug builds also accept an identifier-only match.
- Clients pass an approval dialog once. "Always trust" issues a credential.
  The client presents it through `IMCP_CLIENT_CREDENTIAL`. The app stores a hash in the Keychain.
- Each auto-approved connection posts a "Client Connected" notification
  (`ServerController.swift`, `sendClientConnectionNotification`).
- Each service has an "Allow writes" switch (#377). Tools can be toggled individually.
- Outbound actions use `OutboundConfirmation`: a window per action, 50 s timeout,
  one at a time, 500 ms approve delay, no "always allow".

Why an app instead of a headless server:

1. TCC attributes a request to the responsible process. A headless server inherits
   the grant from the terminal or MCP client that launched it. The app holds the grant alone.
2. Restricted entitlements (WeatherKit, HomeKit) need an embedded provisioning profile.
   A bare executable cannot carry one.
3. App Sandbox file grants (security-scoped bookmarks) replace Full Disk Access for
   the Notes, Messages, and Mail databases.
4. The app hosts consent UI: client approval, send confirmation, write toggles.
5. One long-lived `EKEventStore` and permission state serve all clients.

Costs: the app must run in a logged-in GUI session, it is not scriptable today,
and the socket transport added code that caused the worst historical bugs.

### Code quality (checked at `62f42c2`)

- `swift format lint --strict --recursive .` passes with no findings.
- `xcodebuild -scheme imcp-serverTests test`: 260 passed, 1 skipped, 0 failed, about 47 s.
- CI runs lint, build, and tests on macOS 26 and 27.
- Swift lines: App 21.5k, CLI 1.1k, Shared 1.1k, Helper 1.9k, Tests 5.0k.
- Minimal abstraction: one `Service` protocol (49 lines) and a tool result builder.
- Format parsers live in separate MIT packages: TopoText (Notes), Madrid (Messages),
  TSRP (Voice Memos), Envelope (Mail), Ontology (JSON-LD), JSONSchema.
- Hot spots:
  - `App/Services/Reminders.swift` (3,400 lines) mixes tool schemas, argument parsing,
    EventKit mapping, recurrence parsing, alarm parsing, and geocoding.
  - `App/Controllers/ServerController.swift` (1,510 lines) mixes the service registry,
    settings state, approvals, credentials, notifications, and connection management.
  - Several services conform to `NSOpenSavePanelDelegate`, so permission UI lives in the service layer.
  - Everything is one app target. No module boundary separates services from UI.
- Test gaps: Calendar has no tests. Notes tests cover inline conversion and the new write path only.
- Leftover: `CLI/BonjourDiscovery.swift` from the replaced transport.

### Performance notes (from code, not measured)

- One local socket hop per request.
- Reminders fetch all matching reminders per list, then filter in memory (EventKit has no text predicate).
- Calendar uses `predicateForEvents` with a date range.
- Mail SQLite reads have a 100 ms per-statement and 1 s per-read budget. Large mailboxes fail (#312).
- `CLI/StdioProxy.swift` polls stdin every 10 ms when idle.

### Known issues (2026-11-24)

| # | Issue |
|---|---|
| 315 | `reminders_delete` fails with `EKErrorDomain 29` after granting access while running. Restart fixes it. |
| 312 | Mail search times out on large mail stores. |
| 317 | Home writes fail unless iMCP Helper is frontmost. |
| 324 | ChatGPT/Codex compatibility depends on a Swift SDK fix. |
| 327 | No Music playlist edit tools. |
| 102 / PR 373 | Cannot choose which calendars iMCP exposes. |

Fixed but instructive: Bonjour handle leaks that exhausted `mDNSResponder` (#192, #174, #165),
crash loops in v1.4.0 (#163, #167), macOS 27 timeout (#318), unauthenticated Helper loopback port (#288).

Relevant open upstream PRs: #305 (`messages_send`), #308 (MCP over HTTP on Tailscale),
#340/#353 (Photos), #385 (Files), #281 (iOS app).

## Gap analysis

### Reminders

| Capability | iMCP | remindctl | rem | RemCTL |
|---|---|---|---|---|
| CRUD, complete, search, today/upcoming/overdue | yes | yes | yes | yes |
| List create, rename, delete | yes | no | yes | yes |
| Recurrence | yes, full RRULE fields | simple | yes | yes |
| Alarms, location alarms | yes, with geocoding preview | yes | yes | yes |
| Tags, flags | no | no | yes | yes |
| Shared lists | no | no | yes | yes |
| Sections, subtasks, templates, attachments, smart lists | no | no | no | yes |
| Import and export | no | export | yes | yes |

### Calendar

| Capability | iMCP | ical |
|---|---|---|
| Event CRUD, single-occurrence edits | yes | yes |
| Alarms, location alarms, URL, availability | yes | yes |
| Create or edit a recurring series | no | yes |
| Calendar create, update, delete | no (list only) | yes |
| Invitation inbox, RSVP | no | yes |
| Free/busy | no | yes (Exchange/Workspace) |
| Join meeting link | no | yes |
| ICS/JSON/CSV import and export | no | yes |

### Notes

| Capability | iMCP (at `8967760`) | memo | sweetrb | NotesCTL |
|---|---|---|---|---|
| Read, search, Markdown, tables, checklists, tags, smart folders | yes | yes | yes | yes |
| Accounts, stats, attachments list | yes | no | yes | yes |
| Create note, create folder | yes (AppleScript, #384) | yes | yes | yes |
| Edit, move, delete | no | yes | yes | yes |
| Write tags, checklists, tables, pinning | no | no | yes | yes |
| Transcripts, export | no | export | yes | yes |

AppleScript edits destroy content without error (#311): read-modify-write of `body`
deletes attachments, flattens checklists and links, and deletes tags with their text.
Creating through AppleScript drops link addresses, checklists, and numbered lists.

### Messages

| Capability | iMCP | imsg 0.21.1 |
|---|---|---|
| History, filters, search, attachments read | yes | yes |
| Watch | no | yes |
| Send text | no (#305 open) | yes |
| Send attachments, rich sends, stickers, polls | no | yes |
| Tapback, edit, unsend, delete | no | yes |
| Read receipts, typing, mark read/unread | no | yes |
| Group management | no | yes |
| Account, reachability, nicknames, stats, scheduled | no | yes |

### Other iMCP services

| Service | Tools | Assessment |
|---|---|---|
| Home | about 30 | Deepest service. Needs a self-built helper with a paid team. |
| Maps | 5 | Search, directions, explore, ETA, static map. |
| Weather | 4 | WeatherKit current, daily, hourly, minute. Needs a paid team. |
| Voicemail | 3 | List, transcript, audio. macOS 26+. |
| Voice Memos | 3 | List, transcript, audio. Read-only. |
| Phone | 2 | Call history, start call. |
| Contacts | 5 | No delete or groups. |
| Music | 5 | No playlist editing. |
| Mail | 4 | Sender/subject search only. Compose opens a draft. |
| Shortcuts | 2 | List and run. Escape hatch for unreachable features. |
| Location | 2 | Current position, geocode. |
| Capture | 3 | Photo, audio, screenshot. |

## Closing the gaps

| Gap | Approach | Effort | Requires |
|---|---|---|---|
| Calendar recurring series | `EKRecurrenceRule`. Reuse the Reminders RRULE parser. | low | none |
| Calendar CRUD | `EKCalendar` | low | none |
| Calendar ICS import/export | Own parser and writer. `ical` (MIT) as reference. | medium | none |
| Calendar RSVP, inbox, free/busy | Not in public EventKit. Investigate how `ical` does it. | unknown | likely private API |
| Contacts delete, groups | Contacts framework | low | none |
| Music playlist edit | AppleScript | low | none |
| Mail send | AppleScript behind `OutboundConfirmation` | low | none |
| Mail body search | Index `.emlx` bodies into an FTS store | medium-high | file access to `~/Library/Mail` |
| Notes lossless edit, tags, checklists, pinning | sweetrb Shortcuts bridges (MIT) or private `NotesShared` | high | Full Disk Access or Shortcuts consent |
| Reminders tags, flags, shared lists | Private ReminderKit. `rem`/`go-eventkit` (MIT) as reference. | medium | private API, possibly no sandbox |
| Reminders sections, subtasks, templates, attachments | ReminderKit plus Reminders DB. RemCTL (MIT) as reference. | high | Full Disk Access |
| Messages parity with `imsg` | Link `IMsgCore` (MIT library product of `openclaw/imsg`) | medium | Full Disk Access, SIP off for advanced features |

License note: iMCP, rem, go-eventkit, ical, RemCTL, sweetrb, and imsg are MIT.
EphraimElgrabli/gesher (private `NotesShared` CLI) and imdinu/apple-mail-mcp are GPL-3.0.
Use those two as references only.

### Messages integration design

`imsg` features split into two tiers:

1. Published surfaces: chat.db reads, AppleScript send, file-event watch. No injection.
2. Advanced IMCore features: read receipts, typing, rich sends, edits, stickers, polls,
   chat management. These run through a helper dylib injected into Messages.app with
   `DYLD_INSERT_LIBRARIES`.

Injection requirements (from `imsg` docs/advanced-imcore.md):

1. SIP disabled. `m1` has SIP disabled.
2. Library validation must not reject the helper. macOS 26 tightened this.
3. No `imagent` private-entitlement refusal. macOS 26 added these checks.

Bridge IPC is a file queue in the Messages container, so the fork needs Full Disk Access:

```
~/Library/Containers/com.apple.MobileSMS/Data/
  .imsg-bridge-ready          PID lock while injection is live
  .imsg-rpc/in/<uuid>.json    published requests
```

Attachment and group photo staging writes to `~/Library/Messages/Attachments/imsg/`.

Tool mapping and gates:

| imsg capability | Fork tools | Gate |
|---|---|---|
| chats, history, search, stats, scheduled, account, whois | `messages_*` reads | read |
| send, rich send, attachments, stickers, polls | `messages_send*` | Allow writes and per-action confirmation |
| tapback, typing, read receipts, mark read/unread | `messages_*` | Allow writes, confirmation optional |
| edit, unsend, delete, chat delete/leave, group membership | `messages_*` | Allow writes and confirmation |
| watch | MCP notifications or resource subscriptions | read, client support varies |

Ownership rules:

1. One chat.db reader. Replace Madrid in the Messages service with `IMsgCore`.
2. One helper injector: the fork (D9). `imsg launch` replaces a helper whose version
   differs from the CLI. A fork and Homebrew `imsg` at different versions would replace
   each other's helper, so Homebrew `imsg` and its LaunchAgent go away.
3. The fork owns the injection lifecycle: launch Messages with the helper, verify
   `.imsg-bridge-ready`, re-inject after Messages restarts or the helper version changes,
   and report bridge status per tool call.
4. Bundle the helper dylib in the app. Pin it to the linked `IMsgCore` release.

### Confirmation forwarding design

MCP elicitation (`elicitation/create`) lets a server ask the client's user mid-call.

- Swift SDK 0.12.0 includes `Sources/MCP/Client/Elicitation.swift`.
- Hermes supports it: `tools/approval_prompt.py` `request_elicitation_consent` routes
  the prompt to the session's surface (CLI or gateway, such as Discord). It fails closed.
- iMCP does not send elicitations today.

Fork change: add an `OutboundConfirmation.ask` presenter that elicits from the requesting
client, accepts only an explicit "accept", and falls back to the window when the client
lacks the capability or does not answer. Carry the connection with each confirmation request.

## CLI and TUI

The app already serves tools as MCP, so a CLI/TUI is another MCP client.

Options:

1. **Without app changes:** launch the signed `imcp-server` as a child and speak MCP over stdio.
   `mcporter` does this with no code. Caveats: a notification per connection,
   per-command startup cost, JSON-LD output.
2. **Fork, subcommands in `imcp-server`** (not chosen):
   ```
   imcp                 # MCP over stdio, as today
   imcp tools           # tools/list, formatted
   imcp call <tool> [--arg=value ...] [--json]
   imcp tui             # one persistent connection
   ```
   No change to the code-signing requirement. One client identity, one handshake implementation.
3. **Fork, separate binary** (chosen, D10): a separate binary with its own identifier. Extend
   `CodeRequirement.releaseClient` with a second `signed(identifier:)` clause.
   Keep the team pin.

Tradeoffs between options 2 and 3:

| | Subcommands in `imcp-server` | Separate binary |
|---|---|---|
| Code-signing requirement | Unchanged | Fork-specific change to a security check in an upstream file |
| Handshake and credential code | Reused in place | Shared through an extracted module, or duplicated with a parity test |
| Version match with the app | Always, it ships in the bundle | Must track the hello version and tool schemas |
| MCP stdio mode | Shares a binary with CLI code. Any stdout write in MCP mode corrupts the protocol. | Proxy stays minimal and close to upstream |
| Dependencies | Argument parser, formatting, and TUI libraries land in the proxy that every agent uses | Free to use heavier TUI dependencies |
| Upstream merges | Conflicts in `CLI/main.swift` and nearby files | Fewer conflicts in proxy files. The extraction touches them once. |
| Install | One binary. Symlink it onto `PATH`. | Two binaries to sign and install |

Decision (D10): separate binary. Consequences:

1. Extract the client side of `CLI/LocalSocket.swift` (socket discovery, app signature check,
   hello, credential) into a shared module that both `imcp-server` and the new binary link.
   Do not duplicate it.
2. Extend `CodeRequirement.releaseClient` with a second `signed(identifier:)` clause for the
   new binary. Keep the team pin. Add a test that both identifiers pass and an unknown one fails.
3. Add an Xcode target for the binary, signed by the same team. Install it with the app
   and symlink it onto `PATH`.

Generate commands from `tools/list` schemas so new tools need no CLI changes.
Read credentials from the Keychain and pass `IMCP_CLIENT_CREDENTIAL`.
Keep a TUI or session process on one connection to avoid repeated notifications.

The code-signing check proves the peer process is unmodified signed code.
It does not restrict which user process drives the client.
The approval gate and credentials control client access.

## Signing

Teams known to Xcode on this Mac (`defaults read com.apple.dt.Xcode IDEProvisioningTeams`):

| Team ID | Name | Type |
|---|---|---|
| ZAVJ65P2T8 | Jack Zhao (Personal Team) | free |
| 5G7J6NHPQR | Jack Zhao (Personal Team) | free |
| WE374FT5S8 | ForeFlight LLC | Company |
| H3K8DY9P33 | Jeppesen | Company |
| CD7A7FMQPW | Jeppesen Sanderson, Inc. | Enterprise |

Signing identities (`security find-identity -v -p codesigning`):

- This Mac: `Apple Development: Jack Zhao (PN638KFVAY)`, team `WE374FT5S8`, expires 2027-06-25.
- `m1`: none.
- No personal-team certificate exists yet. Xcode creates one on the first build with that team.

Do not sign with an employer team. The app would hold Full Disk Access, messages, and PIM data.
The employer's admins could revoke the certificate, and the use likely falls outside
employer policy and Apple's program terms.

Free Personal Team effects:

- Works: local Apple Development signing, Full Disk Access, Automation, EventKit, Contacts,
  the `imsg` bridge client.
- Lost: WeatherKit, the HomeKit helper, notarization, Developer ID distribution.
- TCC grants bind to the code signature. Keep the same team and certificate across builds.
- Certificate lifetime for free teams on macOS is unverified.

Fork signing changes:

1. `CodeRequirement.teamIdentifier = "ZAVJ65P2T8"` in `CLI/LocalSocket.swift`.
2. `DEVELOPMENT_TEAM = ZAVJ65P2T8` and bundle identifiers in `iMCP.xcodeproj`.
   A new bundle ID moves the container socket path (`LocalSocket.appBundleIdentifier`)
   and resets TCC grants.
3. Remove `com.apple.developer.weatherkit` from `App/App.entitlements` and disable the
   Weather and Home services (D11).
4. Point Sparkle at the fork's feed or disable it, so upstream releases cannot replace the build.
5. Remove the App Sandbox entitlement and request Full Disk Access (D8).
   Sandbox-only code (folder pickers, security-scoped bookmarks, `NSOpenSavePanelDelegate`)
   becomes removable.

Why Weather needs a paid team: WeatherKit is an Apple Developer Program service.
Apple's WeatherKit page lists membership as a requirement and includes 500,000 calls a month
per membership. The macOS supported-capabilities table marks WeatherKit for ADP only, not for
free Apple Developer accounts. The `com.apple.developer.weatherkit` entitlement must be
authorized by a provisioning profile from a member team.
Sources: https://developer.apple.com/weatherkit/ and
https://developer.apple.com/help/account/reference/supported-capabilities-macos/

## m1 setup

### Current state (2026-11-24)

- macOS 26.5.2, arm64, uptime 98 days.
- `jack` logged in at the console since 2026-08-18. Screen locked.
- `local.keepawake.plist` runs `caffeinate`, so system sleep is prevented.
- FileVault on. No auto-login.
- SIP disabled.
- `imsg` 0.21.1 at `/opt/homebrew/bin/imsg`. Bridge LaunchAgent `local.jack.imsg-bridge.plist`.
  `imsg status` reports the bridge ready with read receipts and about 45 RPC methods.
- Hermes Agent v0.23.2, active profile `work`, gateway serving `default`, `personal`, `work`.
  - `work`: MCP servers `slack`, `atlassian`. `imessage` skill disabled.
  - `personal`: no MCP servers. `imessage` skill (imsg-based) enabled.
  - `default`: no MCP servers.
  - Gateway platform: `personal:discord` connected.
  - `hermes mcp list` in `work` reports `[secrets:command] helper failed`. Unresolved.
- iMCP not installed.

### Steps

1. Build and sign the fork with team `ZAVJ65P2T8`. Install it to `/Applications` on `m1`.
2. Enable launch at login, or add it to Login Items.
3. Over Screen Sharing, one time:
   1. Grant Full Disk Access, Reminders, Calendars, Contacts, Automation.
   2. Approve each client and choose "Always trust". Store each credential in `m1`'s Keychain.
4. Unload and remove `local.jack.imsg-bridge.plist`. Uninstall Homebrew `imsg` through the
   `~/.config` Brewfile. Let the fork inject the Messages helper (D9).
5. Add the iMCP MCP server to the Hermes `personal` profile:
   `hermes -p personal mcp add imcp --command /Applications/<app>/Contents/MacOS/imcp-server`
   with `IMCP_CLIENT_CREDENTIAL` set from the Keychain.
6. Retire the Hermes `imessage` skill once fork Messages tools reach parity.
7. Remote clients reach `m1` over SSH stdio:
   `ssh m1 env IMCP_CLIENT_CREDENTIAL=… /Applications/<app>/Contents/MacOS/imcp-server`.
   Unverified: whether an SSH-launched `imcp-server` reaches the GUI session's socket.

### Operational risks

- Reboot: FileVault waits at pre-boot unlock and nobody logs in automatically.
  Use `sudo fdesetup authrestart` for planned restarts. Someone still has to log in.
- Set macOS updates on `m1` to download without installing.
- Confirmation windows on a locked screen go unseen and time out after 50 s.
  Forward confirmations through elicitation (D4) or keep outbound tools off.
- Private-API features (Reminders, Notes, Messages bridge) can break on macOS updates.
  Gate each behind a per-service switch and re-test after updates.

## Roadmap

1. **Fork setup.** Signing team, bundle ID, entitlements, Sparkle. Build and run locally.
2. **CLI.** Separate binary (D10): extract the shared client module, extend the signing
   requirement, then add `tools`, `call`, and `tui`.
3. **Public-API gaps, low risk.** Calendar recurrence and calendar CRUD, Contacts delete and groups,
   Music playlist edit, Mail send.
4. **Messages.** Link `IMsgCore`. Replace Madrid reads. Add send and advanced tools behind gates.
   Bundle and inject the Messages helper (D9).
5. **Confirmation forwarding.** Elicitation presenter for `OutboundConfirmation`. Verify with Hermes on `m1`.
6. **Deploy to m1.** Steps above.
7. **Private-API features, only if still needed.** Reminders tags, flags, sections.
   Lossless Notes edits. Mail body index.

Upstream hygiene: about 130 upstream commits landed between 2026-09-01 and 2026-11-24.
Keep fork changes in new services and new files. Merge `upstream/main` often.

## Alternatives considered

- **Best tool per domain** (`imsg`, `rem` or RemCTL, `ical`, sweetrb or NotesCTL). Richest today.
  Rejected for scattered permissions and multiple helper apps.
- **Headless EventKit CLIs only.** Simple, but the terminal holds every grant and Notes stays weak.
- **Upstream contributions only.** Upstream rejected or stalled send support (#344, #383 closed, #305 open)
  and global approval modes (#354 closed). Private-API and injection features do not fit
  a notarized sandboxed app.
- **Reimplementing the imsg bridge.** Rejected. Linking `IMsgCore` reuses maintained code.
