import AppKit
import Foundation
import MCP
import OSLog

private let log = Logger.integration("claude-desktop")
private let configPath = FileManager.userHomeDirectoryURL
    .appendingPathComponent("Library/Application Support/Claude/claude_desktop_config.json").path

private let jsonEncoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return encoder
}()

private let jsonDecoder = JSONDecoder()

enum ClaudeDesktop {
    struct Config: Codable {
        struct MCPServer: Codable {
            var command: String
            var args: [String]?
            var env: [String: String]?
        }

        var mcpServers: [String: MCPServer]
    }

    /// The name that iMCP gives the credential it writes for Claude Desktop.
    static let clientName = "Claude Desktop"

    @MainActor
    static func showConfigurationPanel(serverController: ServerController) {
        do {
            log.debug("Loading existing Claude Desktop configuration")
            let (config, defaultServer) = try loadConfig()
            var imcpServer = defaultServer

            let fileExists = FileManager.default.fileExists(atPath: configPath)

            let alert = NSAlert()
            alert.messageText = "Set Up iMCP Server"
            alert.informativeText = """
                This will \(fileExists ? "update" : "create") the iMCP server settings in Claude Desktop, \
                including a credential that identifies Claude Desktop to iMCP.

                Location: \(configPath)

                Your existing server configurations won't be affected.
                """

            alert.addButton(withTitle: "Set Up")
            alert.addButton(withTitle: "Cancel")

            NSApp.activate(ignoringOtherApps: true)

            let alertResponse = alert.runModal()
            if alertResponse == .alertFirstButtonReturn {
                log.debug("User clicked Save, updating configuration")

                // Keep the existing entry's environment and credential, if iMCP issued it.
                let existing = config["mcpServers"]?.objectValue?["iMCP"]?.objectValue?["env"]?.objectValue
                var environment = existing?.compactMapValues(\.stringValue) ?? [:]
                let existingCredential = environment[ClientCredential.environmentVariable]
                let credential = try serverController.credentialForClientSettings(
                    name: clientName,
                    existing: existingCredential
                )
                environment[ClientCredential.environmentVariable] = credential
                imcpServer.env = environment

                do {
                    try updateConfig(config, upserting: imcpServer)
                } catch {
                    if credential != existingCredential {
                        serverController.discardCredential(credential)
                    }
                    throw error
                }
                log.notice("Configuration updated successfully")
            } else {
                log.debug("User cancelled configuration update")
            }
        } catch {
            log.error("Error configuring Claude Desktop: \(error.localizedDescription)")
            let alert = NSAlert()
            alert.messageText = "Configuration Error"
            alert.informativeText = error.localizedDescription
            alert.alertStyle = .critical
            alert.runModal()
        }
    }
}

/// Returns the Claude Desktop configuration and iMCP's default entry in it.
///
/// Throws if the configuration exists but can't be read,
/// so that setup never replaces a file it couldn't parse.
private func loadConfig() throws -> ([String: Value], ClaudeDesktop.Config.MCPServer) {
    let imcpServer = ClaudeDesktop.Config.MCPServer(
        command: Bundle.main.bundleURL
            .appendingPathComponent("Contents/MacOS/imcp-server")
            .path
    )

    guard FileManager.default.fileExists(atPath: configPath) else {
        log.notice("No Claude Desktop configuration at \(configPath). Creating a new one.")
        return (["mcpServers": .object([:])], imcpServer)
    }

    let data = try Data(contentsOf: URL(fileURLWithPath: configPath))
    return (try jsonDecoder.decode([String: Value].self, from: data), imcpServer)
}

private func updateConfig(
    _ config: [String: Value],
    upserting imcpServer: ClaudeDesktop.Config.MCPServer
) throws {
    var updatedConfig = config
    let imcpServerValue = try Value(imcpServer)

    if var mcpServers = config["mcpServers"]?.objectValue {
        mcpServers["iMCP"] = imcpServerValue
        updatedConfig["mcpServers"] = .object(mcpServers)
    } else {
        updatedConfig["mcpServers"] = .object(["iMCP": imcpServerValue])
    }

    try writeConfig(updatedConfig, to: URL(fileURLWithPath: configPath))
}

private func writeConfig(_ config: [String: Value], to url: URL) throws {
    log.debug("Creating directory if needed: \(url.deletingLastPathComponent().path)")
    try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(),
        withIntermediateDirectories: true,
        attributes: nil
    )

    log.debug("Encoding and writing configuration")
    let data = try jsonEncoder.encode(config)
    try data.write(to: url, options: .atomic)
    // The file holds a client credential, so keep it private to the user.
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    log.notice("Successfully saved config to \(url.path)")
}
