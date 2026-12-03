import Darwin
import Foundation
import MCP

/// An MCP session with the iMCP app over its Unix domain socket.
///
/// Each session is one connection, so the app approves it
/// or, for a trusted credential, shows a notification.
struct AppConnection {
    enum Error: Swift.Error, CustomStringConvertible {
        case appUnavailable(path: String, underlying: LocalSocket.Error)
        case closedDuringSetup(underlying: any Swift.Error)

        var description: String {
            switch self {
            case .appUnavailable(let path, let underlying):
                return
                    "Couldn't connect to iMCP at \(path) (\(underlying)). Check that iMCP is open and that its server is turned on."
            case .closedDuringSetup(let underlying):
                return
                    "iMCP closed the connection before it was ready (\(underlying)). The request may have been denied or may have timed out."
            }
        }
    }

    let client: Client

    /// Connects to the app, sends the hello with `credential`, and initializes an MCP session.
    ///
    /// Initialization waits while the app asks the person to approve the connection.
    static func open(credential: String?) async throws -> AppConnection {
        let path = LocalSocket.path()
        let descriptor: Int32
        do {
            descriptor = try LocalSocket.connect(to: path, requiring: CodeRequirement.server)
        } catch let error as LocalSocket.Error {
            throw Error.appUnavailable(path: path, underlying: error)
        }

        // The transport owns the descriptor from here and closes it on disconnect.
        let transport = SocketTransport(descriptor: descriptor)
        let client = Client(name: "imcp", version: IMCP.configuration.version)
        do {
            // Send the credential only to an app that passed the code-signing check.
            try writeAll(try LocalSocketHello(credential: credential).encoded(), to: descriptor)
            try await client.connect(transport: transport)
        } catch {
            await transport.disconnect()
            throw Error.closedDuringSetup(underlying: error)
        }
        return AppConnection(client: client)
    }

    /// Returns every tool, following pagination cursors.
    func tools() async throws -> [MCP.Tool] {
        var tools: [MCP.Tool] = []
        var cursor: String?
        repeat {
            let page = try await client.listTools(cursor: cursor)
            tools += page.tools
            cursor = page.nextCursor
        } while cursor != nil
        return tools
    }

    func close() async {
        await client.disconnect()
    }

    private static func writeAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw LocalSocket.Error.posix(call: "write", code: errno)
                }
                offset += written
            }
        }
    }
}
