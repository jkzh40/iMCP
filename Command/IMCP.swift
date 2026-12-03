import ArgumentParser
import Darwin
import Foundation
import MCP

@main
struct IMCP: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "imcp",
        abstract: "Call iMCP tools from the command line.",
        discussion: """
            imcp connects to the running iMCP app. iMCP asks you to approve each connection \
            until you choose "Always trust this client". It then shows a credential: \
            store it with `imcp credential set`.
            """,
        version: "0.1.0",
        subcommands: [ToolsCommand.self, CallCommand.self, CredentialCommand.self]
    )
}

/// A command-line mistake that imcp finds after parsing, such as an unknown tool name.
private struct UsageError: Error, CustomStringConvertible {
    let description: String
}

/// Runs `body` and reports its error on standard error, without the usage text.
///
/// A ``UsageError`` exits with status 64 and any other error with status 1.
private func reportingErrors(_ body: () async throws -> Void) async throws {
    do {
        try await body()
    } catch let error as ExitCode {
        throw error
    } catch let error as UsageError {
        printError("imcp: \(error)")
        throw ExitCode.validationFailure
    } catch {
        printError("imcp: \(error)")
        throw ExitCode.failure
    }
}

private func printError(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

/// Opens a session with the app, runs `body`, and closes the session.
private func withConnection<T>(_ body: (AppConnection) async throws -> T) async throws -> T {
    var hello = LocalSocketHello.fromEnvironment(ProcessInfo.processInfo.environment)
    if hello.credential == nil {
        hello.credential = try CredentialStore.read()
    }
    if hello.credential == nil {
        printError("Waiting for you to approve imcp in iMCP…")
    }

    let connection = try await AppConnection.open(credential: hello.credential)
    do {
        let result = try await body(connection)
        await connection.close()
        return result
    } catch {
        await connection.close()
        throw error
    }
}

private func findTool(named name: String, in tools: [MCP.Tool]) throws -> MCP.Tool {
    guard let tool = tools.first(where: { $0.name == name }) else {
        throw UsageError(description: "No tool named '\(name)'. Run `imcp tools` to list the tools.")
    }
    return tool
}

struct ToolsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "tools",
        abstract: "List the tools of the services that are turned on, or describe one tool."
    )

    @Argument(help: "The tool to describe.")
    var name: String?

    @Flag(help: "Print JSON.")
    var json = false

    func run() async throws {
        try await reportingErrors {
            let tools = try await withConnection { try await $0.tools() }
            if let name {
                let tool = try findTool(named: name, in: tools)
                print(json ? ToolOutput.encodedJSON(tool) : ToolOutput.details(tool))
            } else {
                print(json ? ToolOutput.encodedJSON(tools) : ToolOutput.list(tools))
            }
        }
    }
}

struct CallCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "call",
        abstract: "Call a tool.",
        discussion: """
            Pass each parameter as name=value. imcp converts the value to the type in the tool's \
            schema. Repeat name=value to add elements to an array. Use name:=json to pass JSON as is.

            Examples:
              imcp call reminders_search query=milk limit=5
              imcp call reminders_create title=Call list:='"Inbox"'
              imcp call reminders_lists --json | jq '.[].title'
            """
    )

    @Argument(help: "The tool to call. Run `imcp tools` to list the tools.")
    var tool: String

    @Argument(help: "Parameters as name=value or name:=json.")
    var parameters: [String] = []

    @Option(
        help: ArgumentHelp("Read parameters from a JSON object in a file, or - for standard input.", valueName: "file")
    )
    var input: String?

    @Option(help: ArgumentHelp("Write image or audio results to this file.", valueName: "file"))
    var output: String?

    @Flag(help: "Print the tool's JSON.")
    var json = false

    func run() async throws {
        try await reportingErrors {
            let base = try readInput()
            let (content, isError) = try await withConnection { connection in
                let match = try findTool(named: tool, in: try await connection.tools())
                let arguments: [String: Value]
                do {
                    arguments = try ToolArguments.parse(parameters, schema: match.inputSchema, base: base)
                } catch let error as ToolArguments.Error {
                    throw UsageError(description: "\(error) Run `imcp tools \(tool)` for its parameters.")
                }
                return try await connection.client.callTool(name: tool, arguments: arguments)
            }

            if isError == true {
                printError("imcp: \(ToolOutput.errorText(of: content))")
                throw ExitCode.failure
            }
            try write(ToolOutput.parts(of: content, json: json))
        }
    }

    private func readInput() throws -> [String: Value] {
        guard let input else { return [:] }
        let data: Data
        do {
            data =
                input == "-"
                ? FileHandle.standardInput.readDataToEndOfFile()
                : try Data(contentsOf: URL(fileURLWithPath: input))
        } catch {
            throw UsageError(description: "Couldn't read \(input): \(error.localizedDescription)")
        }
        guard let object = (try? JSONDecoder().decode(Value.self, from: data))?.objectValue else {
            throw UsageError(description: "The input in \(input) isn't a JSON object.")
        }
        return object
    }

    private func write(_ parts: [ToolOutput.Part]) throws {
        var texts: [String] = []
        var binaries: [(mimeType: String, data: Data)] = []
        for part in parts {
            switch part {
            case .text(let text): texts.append(text)
            case .binary(let mimeType, let data): binaries.append((mimeType, data))
            }
        }

        if let output, let binary = binaries.first {
            try binary.data.write(to: URL(fileURLWithPath: output))
            printError("Wrote \(binary.mimeType), \(binary.data.count) bytes, to \(output).")
            if binaries.count > 1 {
                printError("The result has \(binaries.count - 1) more binary parts that weren't written.")
            }
        } else {
            for binary in binaries {
                texts.append("<\(binary.mimeType), \(binary.data.count) bytes. Pass --output <file> to save it.>")
            }
        }
        if !texts.isEmpty {
            print(texts.joined(separator: "\n\n"))
        }
    }
}

struct CredentialCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "credential",
        abstract: "Manage the credential that lets imcp connect without approval.",
        discussion: """
            When you approve imcp with "Always trust this client", iMCP shows a credential. \
            Store it with `imcp credential set`. The \(LocalSocketHello.credentialEnvironmentVariable) \
            environment variable overrides the stored credential.
            """,
        subcommands: [SetCommand.self, RemoveCommand.self, StatusCommand.self]
    )

    struct SetCommand: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "set",
            abstract: "Store a credential in the Keychain. Reads it from standard input or prompts for it."
        )

        func run() async throws {
            try await reportingErrors {
                let credential = try readCredential().trimmingCharacters(in: .whitespacesAndNewlines)
                guard !credential.isEmpty else {
                    throw UsageError(description: "The credential is empty.")
                }
                try CredentialStore.save(credential)
                print("Stored the credential in the Keychain.")
            }
        }

        private func readCredential() throws -> String {
            guard isatty(STDIN_FILENO) == 1 else {
                return String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
            }
            var buffer = [CChar](repeating: 0, count: 1024)
            defer { memset_s(&buffer, buffer.count, 0, buffer.count) }
            guard readpassphrase("Credential: ", &buffer, buffer.count, RPP_REQUIRE_TTY) != nil else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return String(cString: buffer)
        }
    }

    struct RemoveCommand: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "remove",
            abstract: "Delete the stored credential."
        )

        func run() async throws {
            try await reportingErrors {
                print(try CredentialStore.delete() ? "Deleted the stored credential." : "No credential is stored.")
            }
        }
    }

    struct StatusCommand: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "status",
            abstract: "Show where imcp gets its credential."
        )

        func run() async throws {
            try await reportingErrors {
                if LocalSocketHello.fromEnvironment(ProcessInfo.processInfo.environment).credential != nil {
                    print("Using the credential in \(LocalSocketHello.credentialEnvironmentVariable).")
                } else if try CredentialStore.read() != nil {
                    print("Using the credential in the Keychain.")
                } else {
                    print("No credential. iMCP asks you to approve each connection.")
                }
            }
        }
    }
}
