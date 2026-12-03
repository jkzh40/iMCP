import Foundation
import JSONSchema
import MCP
import Ontology

public struct Tool: Sendable {
    let name: String
    let description: String
    let inputSchema: JSONSchema
    let annotations: MCP.Tool.Annotations
    private let implementation: @Sendable ([String: Value]) async throws -> Value

    public init<T: Encodable>(
        name: String,
        description: String,
        inputSchema: JSONSchema,
        annotations: MCP.Tool.Annotations,
        implementation: @Sendable @escaping ([String: Value]) async throws -> T
    ) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
        self.annotations = annotations
        self.implementation = { input in
            try Value(toolOutput: try await implementation(input))
        }
    }

    public func callAsFunction(_ input: [String: Value]) async throws -> Value {
        try await implementation(input)
    }
}

/// A tool argument that the tool can't use. The message says which and why.
struct ToolInputError: LocalizedError, CustomStringConvertible, Equatable {
    let message: String

    var errorDescription: String? { message }
    var description: String { message }
}

extension JSONEncoder {
    /// The encoder for tool results: dates in the Mac's time zone, nested JSON-LD values without `@type`,
    /// and sorted keys.
    static func toolOutput() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.userInfo[Ontology.DateTime.timeZoneOverrideKey] = TimeZone.current
        encoder.userInfo[JSONLD.omitsNestedTypesKey] = true
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}

extension Value {
    /// A tool result as JSON, encoded with `JSONEncoder.toolOutput()`.
    ///
    /// A list item is encoded as an array element, without the `@context` of a root value,
    /// so that the list can give the context once.
    init<T: Encodable>(toolOutput value: T, isListItem: Bool = false) throws {
        let encoder = JSONEncoder.toolOutput()
        self =
            isListItem
            ? try JSONDecoder().decode([Value].self, from: encoder.encode([value]))[0]
            : try JSONDecoder().decode(Value.self, from: encoder.encode(value))
    }
}

/// A JSON-LD document that lists values in `@graph` under one `@context`.
///
/// Return a list as a graph so that its values keep their Schema.org context
/// without each value repeating it.
public struct JSONLDGraph<Element: Encodable>: Encodable {
    /// The values in the graph.
    public var elements: [Element]

    /// Properties of the document that apply to every value, such as attribution.
    public var properties: [String: Value]

    public init(_ elements: [Element], properties: [String: Value] = [:]) {
        self.elements = elements
        self.properties = properties
    }

    private struct Key: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }

        init(_ stringValue: String) { self.stringValue = stringValue }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        try container.encode("https://schema.org", forKey: Key("@context"))
        try container.encode(elements, forKey: Key("@graph"))
        for (key, value) in properties {
            try container.encode(value, forKey: Key(key))
        }
    }
}
