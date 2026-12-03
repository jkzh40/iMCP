import Foundation
import MCP

/// Builds a tool's arguments from `name=value` and `name:=json` command-line tokens,
/// using the tool's input schema to choose each value's JSON type.
///
/// `name=value` converts `value` to the first type in the property's schema that accepts it,
/// in this order: null, boolean, integer, number, string.
/// For an array property, each `name=value` token adds one element.
/// `name:=json` passes `json` unchanged.
enum ToolArguments {
    enum Error: Swift.Error, Equatable, CustomStringConvertible {
        case malformed(String)
        case unknownParameter(String, known: [String])
        case repeatedParameter(String)
        case invalidValue(parameter: String, value: String, expected: String)
        case invalidJSON(parameter: String)
        case missingParameters([String])

        var description: String {
            switch self {
            case .malformed(let token):
                return "Expected name=value or name:=json, got '\(token)'."
            case .unknownParameter(let name, let known):
                let list =
                    known.isEmpty ? "The tool takes no parameters." : "Parameters: \(known.joined(separator: ", "))."
                return "Unknown parameter '\(name)'. \(list)"
            case .repeatedParameter(let name):
                return "Parameter '\(name)' is given more than once, but it isn't an array."
            case .invalidValue(let parameter, let value, let expected):
                return "Parameter '\(parameter)' expects \(expected), got '\(value)'."
            case .invalidJSON(let parameter):
                return "The value of '\(parameter)' isn't valid JSON."
            case .missingParameters(let names):
                return "Missing required parameters: \(names.joined(separator: ", "))."
            }
        }
    }

    /// Returns the arguments for a tool with `schema`.
    ///
    /// - Parameters:
    ///   - tokens: `name=value` and `name:=json` tokens.
    ///   - schema: The tool's input schema.
    ///   - base: Arguments that `tokens` add to and override, such as a JSON object from a file.
    static func parse(_ tokens: [String], schema: Value, base: [String: Value] = [:]) throws -> [String: Value] {
        let properties = schema.objectValue?["properties"]?.objectValue ?? [:]
        var arguments = base
        var given: Set<String> = []

        for token in tokens {
            guard let equals = token.firstIndex(of: "=") else { throw Error.malformed(token) }
            var name = String(token[..<equals])
            let raw = String(token[token.index(after: equals)...])
            let isJSON = name.hasSuffix(":")
            if isJSON { name.removeLast() }
            guard !name.isEmpty else { throw Error.malformed(token) }
            guard let property = properties[name] else {
                throw Error.unknownParameter(name, known: properties.keys.sorted())
            }

            let isRepeated = !given.insert(name).inserted
            if isJSON {
                guard !isRepeated else { throw Error.repeatedParameter(name) }
                arguments[name] = try json(raw, parameter: name)
            } else if types(of: property).contains("array") {
                let element = try coerce(raw, schema: items(of: property), parameter: name)
                let earlier = isRepeated ? (arguments[name]?.arrayValue ?? []) : []
                arguments[name] = .array(earlier + [element])
            } else {
                guard !isRepeated else { throw Error.repeatedParameter(name) }
                arguments[name] = try coerce(raw, schema: property, parameter: name)
            }
        }

        let required = schema.objectValue?["required"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let missing = required.filter { arguments[$0] == nil }
        guard missing.isEmpty else { throw Error.missingParameters(missing) }
        return arguments
    }

    /// Returns the JSON types that `schema` accepts, including the members of `anyOf` and `oneOf`.
    ///
    /// An empty set means that the schema doesn't say.
    static func types(of schema: Value) -> Set<String> {
        guard let object = schema.objectValue else { return [] }
        var types: Set<String> = []
        switch object["type"] {
        case .string(let type): types.insert(type)
        case .array(let list): types.formUnion(list.compactMap(\.stringValue))
        default: break
        }
        for key in ["anyOf", "oneOf"] {
            for member in object[key]?.arrayValue ?? [] {
                types.formUnion(Self.types(of: member))
            }
        }
        if types.isEmpty, let values = object["enum"]?.arrayValue {
            for value in values {
                switch value {
                case .string: types.insert("string")
                case .int: types.insert("integer")
                case .double: types.insert("number")
                case .bool: types.insert("boolean")
                case .null: types.insert("null")
                default: break
                }
            }
        }
        return types
    }

    /// Returns the schema of an array property's elements, or an empty schema if it has none.
    static func items(of schema: Value) -> Value {
        guard let object = schema.objectValue else { return .object([:]) }
        if let items = object["items"] { return items }
        for key in ["anyOf", "oneOf"] {
            for member in object[key]?.arrayValue ?? [] {
                if let items = member.objectValue?["items"] { return items }
            }
        }
        return .object([:])
    }

    private static func coerce(_ raw: String, schema: Value, parameter: String) throws -> Value {
        let types = types(of: schema)
        guard !types.isEmpty else {
            return (try? json(raw, parameter: parameter)) ?? .string(raw)
        }
        if types.contains("null"), raw == "null" { return .null }
        if types.contains("boolean"), raw == "true" || raw == "false" { return .bool(raw == "true") }
        if types.contains("integer") || types.contains("number"), let integer = Int(raw) { return .int(integer) }
        if types.contains("number"), let number = Double(raw), number.isFinite { return .double(number) }
        if types.contains("string") { return .string(raw) }
        if types.contains("object"), let value = try? json(raw, parameter: parameter), value.objectValue != nil {
            return value
        }
        throw Error.invalidValue(parameter: parameter, value: raw, expected: types.sorted().joined(separator: " or "))
    }

    private static func json(_ raw: String, parameter: String) throws -> Value {
        do {
            return try JSONDecoder().decode(Value.self, from: Data(raw.utf8))
        } catch {
            throw Error.invalidJSON(parameter: parameter)
        }
    }
}
