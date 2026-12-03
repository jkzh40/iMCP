import MCP
import XCTest

final class ToolArgumentsTests: XCTestCase {
    private let schema: Value = .object([
        "type": "object",
        "properties": .object([
            "query": .object(["type": "string"]),
            "limit": .object(["type": "integer"]),
            "radius": .object(["type": "number"]),
            "completed": .object(["type": "boolean"]),
            "priority": .object(["anyOf": .array([.object(["type": "string"]), .object(["type": "integer"])])]),
            "notes": .object(["type": .array(["string", "null"])]),
            "lists": .object(["type": "array", "items": .object(["type": "integer"])]),
            "recurrence": .object(["type": "object"]),
        ]),
        "required": .array(["query"]),
    ])

    private func parse(_ tokens: String..., base: [String: Value] = [:]) throws -> [String: Value] {
        try ToolArguments.parse(["query=x"] + tokens, schema: schema, base: base)
    }

    func testConvertsValuesToTheSchemaType() throws {
        let arguments = try parse("limit=5", "radius=2.5", "completed=true")
        XCTAssertEqual(arguments["limit"], .int(5))
        XCTAssertEqual(arguments["radius"], .double(2.5))
        XCTAssertEqual(arguments["completed"], .bool(true))
    }

    func testKeepsNumbersAsStringsForStringProperties() throws {
        XCTAssertEqual(try ToolArguments.parse(["query=5"], schema: schema)["query"], .string("5"))
    }

    func testPrefersNonStringTypesInUnions() throws {
        XCTAssertEqual(try parse("priority=5")["priority"], .int(5))
        XCTAssertEqual(try parse("priority=high")["priority"], .string("high"))
    }

    func testPassesNullOnlyWhereTheSchemaAllowsIt() throws {
        XCTAssertEqual(try parse("notes=null")["notes"], .null)
        XCTAssertEqual(try ToolArguments.parse(["query=null"], schema: schema)["query"], .string("null"))
    }

    func testRepeatedArrayParametersAddElements() throws {
        XCTAssertEqual(try parse("lists=1", "lists=2")["lists"], .array([.int(1), .int(2)]))
    }

    func testRawJSONPassesUnchanged() throws {
        let arguments = try parse(#"recurrence:={"frequency":"daily"}"#, "lists:=[3]")
        XCTAssertEqual(arguments["recurrence"], .object(["frequency": "daily"]))
        XCTAssertEqual(arguments["lists"], .array([.int(3)]))
    }

    func testTokensOverrideBase() throws {
        let arguments = try parse("limit=2", base: ["limit": .int(9), "radius": .double(1)])
        XCTAssertEqual(arguments["limit"], .int(2))
        XCTAssertEqual(arguments["radius"], .double(1))
    }

    func testRejectsInvalidInput() {
        XCTAssertThrowsError(try parse("limit=many")) { error in
            XCTAssertEqual(
                error as? ToolArguments.Error,
                .invalidValue(parameter: "limit", value: "many", expected: "integer")
            )
        }
        XCTAssertThrowsError(try parse("color=red")) { error in
            guard case .unknownParameter("color", let known)? = error as? ToolArguments.Error else {
                return XCTFail("\(error)")
            }
            XCTAssertTrue(known.contains("query"))
        }
        XCTAssertThrowsError(try parse("limit=1", "limit=2")) { error in
            XCTAssertEqual(error as? ToolArguments.Error, .repeatedParameter("limit"))
        }
        XCTAssertThrowsError(try parse("limit")) { error in
            XCTAssertEqual(error as? ToolArguments.Error, .malformed("limit"))
        }
        XCTAssertThrowsError(try parse("recurrence:={")) { error in
            XCTAssertEqual(error as? ToolArguments.Error, .invalidJSON(parameter: "recurrence"))
        }
        XCTAssertThrowsError(try ToolArguments.parse(["limit=1"], schema: schema)) { error in
            XCTAssertEqual(error as? ToolArguments.Error, .missingParameters(["query"]))
        }
    }
}
