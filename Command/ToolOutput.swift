import Foundation
import MCP

/// Formats tool lists and tool results for the terminal or as JSON.
///
/// The text format is an indented outline of each JSON value:
/// one `key: value` line per property, `- ` before each array element,
/// and no JSON-LD `@context`.
/// The JSON format is the tool's own JSON, pretty-printed, so that it can be piped to `jq`.
enum ToolOutput {
    // MARK: - Tool results

    /// One printable part of a tool result.
    enum Part: Equatable {
        case text(String)
        /// Binary content, such as an image, that `imcp` writes to a file only when asked to.
        case binary(mimeType: String, data: Data)
    }

    /// Returns the parts to print for a tool result.
    static func parts(of content: [MCP.Tool.Content], json: Bool) -> [Part] {
        if json {
            return [.text(jsonText(of: content))]
        }
        return content.map { item in
            switch item {
            case .text(let text, _, _):
                if let value = jsonValue(text) {
                    return .text(outline(value))
                }
                return .text(text)
            case .image(let data, let mimeType, _, _), .audio(let data, let mimeType, _, _):
                guard let decoded = Data(base64Encoded: data) else {
                    return .text("The tool returned \(mimeType) content that isn't valid base64.")
                }
                return .binary(mimeType: mimeType, data: decoded)
            case .resource, .resourceLink:
                return .text(encodedJSON(item))
            }
        }
    }

    /// Returns the result as one JSON document:
    /// the tool's JSON for a single text part, or the MCP content array otherwise.
    private static func jsonText(of content: [MCP.Tool.Content]) -> String {
        if content.count == 1, case .text(let text, _, _) = content[0] {
            if let object = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed),
                let data = try? JSONSerialization.data(
                    withJSONObject: object,
                    options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]
                )
            {
                return String(decoding: data, as: UTF8.self)
            }
            return encodedJSON(text)
        }
        return encodedJSON(content)
    }

    /// Returns the text of an error result.
    static func errorText(of content: [MCP.Tool.Content]) -> String {
        let texts = content.compactMap { item -> String? in
            guard case .text(let text, _, _) = item else { return nil }
            return text
        }
        return texts.isEmpty ? "The tool reported an error without a message." : texts.joined(separator: "\n")
    }

    // MARK: - Tool lists

    /// Returns one line per tool: its name and the first line of its description.
    static func list(_ tools: [MCP.Tool]) -> String {
        let width = tools.map(\.name.count).max() ?? 0
        return tools.map { tool in
            let summary = tool.description?.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
            let name = tool.name.padding(toLength: width, withPad: " ", startingAt: 0)
            return summary.isEmpty ? tool.name : "\(name)  \(summary)"
        }.joined(separator: "\n")
    }

    /// Returns a tool's description and its parameters, required parameters first.
    static func details(_ tool: MCP.Tool) -> String {
        var lines = [tool.name]
        if let description = tool.description, !description.isEmpty {
            lines += ["", description]
        }

        let schema = tool.inputSchema.objectValue ?? [:]
        let properties = schema["properties"]?.objectValue ?? [:]
        let required = Set(schema["required"]?.arrayValue?.compactMap(\.stringValue) ?? [])
        let names = properties.keys.sorted { lhs, rhs in
            required.contains(lhs) != required.contains(rhs) ? required.contains(lhs) : lhs < rhs
        }

        lines += ["", names.isEmpty ? "No parameters." : "Parameters:"]
        for name in names {
            let property = properties[name] ?? .object([:])
            var traits = [typeName(of: property)]
            if required.contains(name) { traits.append("required") }
            lines.append("  \(name) (\(traits.joined(separator: ", ")))")
            let object = property.objectValue ?? [:]
            if let description = object["description"]?.stringValue {
                lines += description.split(separator: "\n").map { "      \($0)" }
            }
            if let values = object["enum"]?.arrayValue {
                lines.append("      One of: \(values.map(inline).joined(separator: ", "))")
            }
        }

        var hints: [String] = []
        if tool.annotations.readOnlyHint == true { hints.append("read-only") }
        if tool.annotations.destructiveHint == true { hints.append("destructive") }
        if !hints.isEmpty {
            lines += ["", "Hints: \(hints.joined(separator: ", "))"]
        }
        return lines.joined(separator: "\n")
    }

    private static func typeName(of schema: Value) -> String {
        let types = ToolArguments.types(of: schema)
        guard !types.isEmpty else { return "any" }
        return types.sorted().map { type in
            guard type == "array" else { return type }
            let element = ToolArguments.types(of: ToolArguments.items(of: schema))
            return element.isEmpty ? "array" : "array of \(element.sorted().joined(separator: " or "))"
        }.joined(separator: " or ")
    }

    // MARK: - Outline

    /// Returns `value` as an indented outline.
    ///
    /// A top-level JSON-LD `@graph` prints as a list after the document's other properties.
    static func outline(_ value: Value) -> String {
        guard case .object(var object) = value else {
            return lines(for: value).joined(separator: "\n")
        }
        object["@context"] = nil
        let graph = object.removeValue(forKey: "@graph")
        var result = object.isEmpty ? [] : objectLines(object)
        if let graph {
            if !result.isEmpty { result.append("") }
            result += lines(for: graph)
        }
        return result.joined(separator: "\n")
    }

    private static func lines(for value: Value) -> [String] {
        switch value {
        case .object(let object):
            return objectLines(object)
        case .array(let elements):
            return arrayLines(elements)
        case .string(let string) where string.contains("\n"):
            return string.components(separatedBy: "\n")
        default:
            return [inline(value)]
        }
    }

    private static func objectLines(_ object: [String: Value]) -> [String] {
        let keys = object.keys.filter { $0 != "@context" }.sorted { lhs, rhs in
            (lhs == "@type") != (rhs == "@type") ? lhs == "@type" : lhs < rhs
        }
        return keys.flatMap { key -> [String] in
            let value = object[key] ?? .null
            switch value {
            case .object(let nested) where nested.isEmpty:
                return ["\(key): {}"]
            case .array(let elements) where elements.isEmpty:
                return ["\(key): []"]
            case .array(let elements) where elements.allSatisfy(isScalar):
                return ["\(key): \(elements.map(inline).joined(separator: ", "))"]
            case .object, .array:
                return ["\(key):"] + lines(for: value).map(indented)
            case .string(let string) where string.contains("\n"):
                return ["\(key): |"] + string.components(separatedBy: "\n").map(indented)
            default:
                return ["\(key): \(inline(value))"]
            }
        }
    }

    private static func arrayLines(_ elements: [Value]) -> [String] {
        var result: [String] = []
        for element in elements {
            let elementLines = lines(for: element)
            // Separate multiline elements so that each one reads as a block.
            if elementLines.count > 1, !result.isEmpty { result.append("") }
            for (index, line) in elementLines.enumerated() {
                result.append(index == 0 ? "- \(line)" : indented(line))
            }
        }
        return result
    }

    private static func indented(_ line: String) -> String {
        line.isEmpty ? line : "  \(line)"
    }

    private static func isScalar(_ value: Value) -> Bool {
        switch value {
        case .object, .array: return false
        case .string(let string): return !string.contains("\n")
        default: return true
        }
    }

    private static func inline(_ value: Value) -> String {
        switch value {
        case .null: return "null"
        case .bool(let bool): return String(bool)
        case .int(let int): return String(int)
        case .double(let double): return String(double)
        case .string(let string): return string
        case .data(let mimeType, let data): return "<\(data.count) bytes\(mimeType.map { ", \($0)" } ?? "")>"
        case .array, .object: return encodedJSON(value, pretty: false)
        }
    }

    // MARK: - JSON

    private static func jsonValue(_ text: String) -> Value? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{") || trimmed.hasPrefix("[") else { return nil }
        return try? JSONDecoder().decode(Value.self, from: Data(trimmed.utf8))
    }

    static func encodedJSON<T: Encodable>(_ value: T, pretty: Bool = true) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        if pretty { encoder.outputFormatting.insert(.prettyPrinted) }
        guard let data = try? encoder.encode(value) else {
            preconditionFailure("MCP values always encode as JSON")
        }
        return String(decoding: data, as: UTF8.self)
    }
}
