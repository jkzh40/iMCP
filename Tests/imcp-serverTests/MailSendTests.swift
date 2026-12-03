import Foundation
import XCTest

final class MailSendTests: XCTestCase {
    /// Answers every confirmation with `answer` and keeps the requests it was asked about.
    private final class FakeConfirmer: OutboundConfirming, @unchecked Sendable {
        let answer: OutboundConfirmationAnswer
        private let lock = NSLock()
        private var _requests: [OutboundConfirmationRequest] = []
        var requests: [OutboundConfirmationRequest] { lock.withLock { _requests } }

        init(_ answer: OutboundConfirmationAnswer) { self.answer = answer }

        func confirm(_ request: OutboundConfirmationRequest) async -> OutboundConfirmationAnswer {
            lock.withLock { _requests.append(request) }
            return answer
        }
    }

    /// Keeps the drafts it was asked to send, and sends nothing.
    private final class FakeSender: MailSending, @unchecked Sendable {
        private let lock = NSLock()
        private var _sent: [MailDraft] = []
        var sent: [MailDraft] { lock.withLock { _sent } }

        func send(_ draft: MailDraft) async throws { lock.withLock { _sent.append(draft) } }
    }

    private let arguments: [String: Value] = [
        "to": ["ann@example.com", " bob@example.org "],
        "bcc": ["carol@example.net"],
        "subject": "Lunch",
        "body": "Noon?\nAt the usual place.",
    ]

    private func send(
        _ arguments: [String: Value],
        sender: FakeSender,
        confirmer: FakeConfirmer?
    ) async throws -> Value {
        let tool = try XCTUnwrap(MailService(sender: sender).tools.first { $0.name == "mail_send" })
        guard let confirmer else { return try await tool(arguments) }
        return try await ToolCallContext.$current.withValue(.init(clientName: "Agent", confirmer: confirmer)) {
            try await tool(arguments)
        }
    }

    func testAnApprovedMessageIsSentAsShown() async throws {
        let sender = FakeSender()
        let confirmer = FakeConfirmer(.approved)
        _ = try await send(arguments, sender: sender, confirmer: confirmer)

        XCTAssertEqual(
            sender.sent,
            [
                try MailDraft(
                    to: ["ann@example.com", "bob@example.org"],
                    bcc: ["carol@example.net"],
                    subject: "Lunch",
                    body: "Noon?\nAt the usual place."
                )
            ]
        )
        let request = try XCTUnwrap(confirmer.requests.first)
        XCTAssertEqual(request.action, "Send Email")
        XCTAssertEqual(request.clientName, "Agent")
        XCTAssertEqual(
            request.details.map { "\($0.label): \($0.value)" },
            [
                "To: ann@example.com, bob@example.org", "Bcc: carol@example.net", "From: Mail's default account",
                "Subject: Lunch",
            ]
        )
        XCTAssertEqual(request.body, "Noon?\nAt the usual place.")
    }

    func testNothingIsSentWithoutApproval() async throws {
        for answer in [OutboundConfirmationAnswer.declined, .timedOut, .busy] {
            let sender = FakeSender()
            do {
                _ = try await send(arguments, sender: sender, confirmer: FakeConfirmer(answer))
                XCTFail("\(answer) sent the message")
            } catch {
                XCTAssertTrue(error is OutboundConfirmationError, "\(answer): \(error)")
            }
            XCTAssertEqual(sender.sent, [], "\(answer)")
        }
    }

    func testNothingIsSentOutsideAToolCall() async throws {
        let sender = FakeSender()
        do {
            _ = try await send(arguments, sender: sender, confirmer: nil)
            XCTFail("sent without a tool call to confirm through")
        } catch {
            XCTAssertEqual(error as? MailSendError, .noToolCall)
        }
        XCTAssertEqual(sender.sent, [])
    }

    func testAnInvalidDraftIsNeverShown() async throws {
        let manyRecipients = Value.array((0 ..< 40).map { .string("person\($0)@example.com") })
        let bad: [[String: Value]] = [
            arguments.merging(["to": []]) { $1 },
            arguments.merging(["to": ["Ann <ann@example.com>"]]) { $1 },
            arguments.merging(["cc": ["ann@example"]]) { $1 },
            arguments.merging(["to": manyRecipients]) { $1 },
            arguments.merging(["subject": "Lunch\nBcc: eve@example.com"]) { $1 },
            arguments.merging(["from": "me"]) { $1 },
            arguments.filter { $0.key != "body" },
        ]
        for arguments in bad {
            let confirmer = FakeConfirmer(.approved)
            let sender = FakeSender()
            do {
                _ = try await send(arguments, sender: sender, confirmer: confirmer)
                XCTFail("accepted \(arguments)")
            } catch {
                XCTAssertTrue(error is MailError, "\(arguments): \(error)")
            }
            XCTAssertEqual(confirmer.requests, [], "\(arguments)")
            XCTAssertEqual(sender.sent, [], "\(arguments)")
        }
    }
}
