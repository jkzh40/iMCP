import Foundation

/// A plain-text email that `mail_send` is about to send, checked so that the confirmation window can show all of it.
struct MailDraft: Equatable, Sendable {
    let to: [String]
    let cc: [String]
    let bcc: [String]
    let subject: String
    let body: String
    /// The sending address, or `nil` for Mail's default account.
    let from: String?

    /// The longest recipient list or subject that the confirmation window shows in full.
    static let maximumLineLength = 600

    init(to: [String], cc: [String] = [], bcc: [String] = [], subject: String, body: String, from: String? = nil)
        throws
    {
        guard !to.isEmpty else { throw MailError.invalidArgument("to must list at least one address") }
        for (field, addresses) in [("to", to), ("cc", cc), ("bcc", bcc)] {
            for address in addresses where !Self.isAddress(address) {
                throw MailError.invalidArgument("\(field) has \"\(address)\", which isn't an email address")
            }
            guard addresses.joined(separator: ", ").count <= Self.maximumLineLength else {
                throw MailError.invalidArgument(
                    "\(field) lists more addresses than the confirmation window can show. Send to fewer people at a time."
                )
            }
        }
        if let from, !Self.isAddress(from) {
            throw MailError.invalidArgument("from must be an email address of one of Mail's accounts")
        }
        guard OutboundConfirmationRequest.sanitized(subject, maxLength: Self.maximumLineLength) == subject else {
            throw MailError.invalidArgument(
                "subject must be one line of at most \(Self.maximumLineLength) characters, without control characters"
            )
        }
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.subject = subject
        self.body = body
        self.from = from
    }

    /// Whether `string` is a bare address such as `name@example.com`, with no display name or spaces.
    static func isAddress(_ string: String) -> Bool {
        let parts = string.split(separator: "@", omittingEmptySubsequences: false)
        return parts.count == 2 && !parts[0].isEmpty && parts[1].contains(".")
            && !parts[1].hasPrefix(".") && !parts[1].hasSuffix(".")
            && !string.unicodeScalars.contains {
                $0.properties.isWhitespace || $0.properties.generalCategory == .control
                    || "<>,;\"".unicodeScalars.contains($0)
            }
    }

    /// What the person approves: every recipient, the sending account, the subject, and the body.
    func confirmationRequest(clientName: String?) -> OutboundConfirmationRequest {
        typealias Detail = OutboundConfirmationRequest.Detail
        var details = [Detail(label: "To", value: to.joined(separator: ", "), isIdentifier: true)]
        if !cc.isEmpty { details.append(Detail(label: "Cc", value: cc.joined(separator: ", "), isIdentifier: true)) }
        if !bcc.isEmpty {
            details.append(Detail(label: "Bcc", value: bcc.joined(separator: ", "), isIdentifier: true))
        }
        details.append(Detail(label: "From", value: from ?? "Mail's default account", isIdentifier: from != nil))
        details.append(Detail(label: "Subject", value: subject.isEmpty ? "(no subject)" : subject))
        return OutboundConfirmationRequest(action: "Send Email", clientName: clientName, details: details, body: body)
    }
}

/// Hands a draft to Mail to send.
///
/// The Mail service sends through Mail's scripting interface; tests use a stand-in that sends nothing.
protocol MailSending: Sendable {
    func send(_ draft: MailDraft) async throws
}

/// Sends through the Mail app, which asks the person to allow iMCP to control it the first time.
struct AppleMailSender: MailSending {
    /// Every value reaches the script as a handler argument, never as source text.
    static let script = """
        on sendMessage(senderAddress, toAddresses, ccAddresses, bccAddresses, theSubject, theBody)
            tell application "Mail"
                if senderAddress is not "" then
                    set knownAddresses to {}
                    repeat with anAccount in every account
                        set knownAddresses to knownAddresses & (email addresses of anAccount)
                    end repeat
                    if knownAddresses does not contain senderAddress then error "No account in Mail has the address " & senderAddress & "." number 1001
                end if
                set newMessage to make new outgoing message with properties {subject:theSubject, content:theBody, visible:false}
                if senderAddress is not "" then set sender of newMessage to senderAddress
                tell newMessage
                    repeat with anAddress in toAddresses
                        make new to recipient at end of to recipients with properties {address:(anAddress as text)}
                    end repeat
                    repeat with anAddress in ccAddresses
                        make new cc recipient at end of cc recipients with properties {address:(anAddress as text)}
                    end repeat
                    repeat with anAddress in bccAddresses
                        make new bcc recipient at end of bcc recipients with properties {address:(anAddress as text)}
                    end repeat
                end tell
                return send newMessage
            end tell
        end sendMessage
        """

    func send(_ draft: MailDraft) async throws {
        let result: NSAppleEventDescriptor
        do {
            result = try await NSAppleScript.execute(
                Self.script,
                calling: .init(
                    "sendMessage",
                    [
                        .string(draft.from ?? ""), .strings(draft.to), .strings(draft.cc), .strings(draft.bcc),
                        .string(draft.subject), .string(draft.body),
                    ]
                )
            )
        } catch let error as NSAppleScript.ExecutionError {
            if error.number == Int(errAEEventNotPermitted) {
                throw MailSendError.automationDenied
            }
            throw MailSendError.scriptFailed(error.message)
        }
        guard result.booleanValue else { throw MailSendError.notSent }
    }
}

enum MailSendError: LocalizedError, CustomStringConvertible, Equatable {
    case automationDenied
    case scriptFailed(String)
    case notSent
    case noToolCall

    var description: String { localizedDescription }

    var errorDescription: String? {
        switch self {
        case .automationDenied:
            return
                "iMCP isn't allowed to control Mail, so nothing was sent. Allow it in System Settings > Privacy & Security > Automation."
        case .scriptFailed(let message):
            return
                "Mail reported an error: \(message) The message may not have been sent. Check Mail's Outbox and Sent mailboxes before trying again."
        case .notSent:
            return
                "Mail did not accept the message for sending. Check Mail's Outbox and Drafts mailboxes before trying again."
        case .noToolCall:
            return "mail_send runs only as an MCP tool call, which can ask for confirmation. Nothing was sent."
        }
    }
}

extension MailService {
    /// Sends after the person approves the draft in the confirmation window, every time.
    func sendTool(sender: any MailSending) -> Tool {
        Tool(
            name: "mail_send",
            description:
                "Send a plain-text email from the Mail app. The user must approve each message in a window on the Mac that runs iMCP, which shows every recipient, the account, the subject, and the body. Returns once Mail accepts the message for sending.",
            inputSchema: .object(
                properties: [
                    "to": .array(
                        description: "Recipient addresses, such as name@example.com",
                        items: .string(),
                        minItems: 1
                    ),
                    "cc": .array(description: "Cc addresses", items: .string()),
                    "bcc": .array(description: "Bcc addresses", items: .string()),
                    "subject": .string(description: "One line, up to \(MailDraft.maximumLineLength) characters"),
                    "body": .string(description: "Plain-text body, sent as written"),
                    "from": .string(
                        description: "Address of the Mail account to send from. Leave it out for Mail's default account"
                    ),
                ],
                required: ["to", "subject", "body"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Send Mail",
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: false,
                openWorldHint: true
            )
        ) { arguments in
            let draft = try MailDraft(
                to: try self.addresses("to", in: arguments) ?? [],
                cc: try self.addresses("cc", in: arguments) ?? [],
                bcc: try self.addresses("bcc", in: arguments) ?? [],
                subject: try self.requiredString("subject", in: arguments),
                body: try self.requiredString("body", in: arguments),
                from: try self.argument("from", in: arguments, as: \.stringValue)
            )
            guard let call = ToolCallContext.current else { throw MailSendError.noToolCall }
            try await call.confirmer.approve(draft.confirmationRequest(clientName: call.clientName)) {
                try await sender.send(draft)
            }
            return [
                "@context": "https://schema.org",
                "@type": "SendAction",
                "actionStatus": "CompletedActionStatus",
                "description": "Mail accepted the message for sending.",
            ] as Value
        }
    }

    private func requiredString(_ name: String, in arguments: [String: Value]) throws -> String {
        guard let string = try argument(name, in: arguments, as: \.stringValue) else {
            throw MailError.invalidArgument("\(name) is required")
        }
        return string
    }

    private func addresses(_ name: String, in arguments: [String: Value]) throws -> [String]? {
        guard let values = try argument(name, in: arguments, as: \.arrayValue) else { return nil }
        return try values.map { value in
            guard let address = value.stringValue else {
                throw MailError.invalidArgument("\(name) must be an array of address strings")
            }
            return address.trimmingCharacters(in: .whitespaces)
        }
    }
}
