import MCP
import XCTest

final class ToolOutputTests: XCTestCase {
    private let graph = """
        {"@context":"https://schema.org","@graph":[\
        {"@type":"Reminder","name":"Milk","keywords":["home","errands"],"text":"2%\\nor whole"},\
        {"@type":"Reminder","name":"Call","location":{"name":"Office"}}]}
        """

    func testOutlinesJSONLDGraphs() {
        let parts = ToolOutput.parts(of: [.text(text: graph, annotations: nil, _meta: nil)], json: false)
        XCTAssertEqual(
            parts,
            [
                .text(
                    """
                    - @type: Reminder
                      keywords: home, errands
                      name: Milk
                      text: |
                        2%
                        or whole

                    - @type: Reminder
                      location:
                        name: Office
                      name: Call
                    """
                )
            ]
        )
    }

    func testJSONIsTheToolsJSON() throws {
        let parts = ToolOutput.parts(of: [.text(text: graph, annotations: nil, _meta: nil)], json: true)
        guard case .text(let text)? = parts.first, parts.count == 1 else { return XCTFail("\(parts)") }
        XCTAssertEqual(
            try JSONSerialization.jsonObject(with: Data(text.utf8)) as? NSDictionary,
            try JSONSerialization.jsonObject(with: Data(graph.utf8)) as? NSDictionary
        )
    }

    func testPrintsTextThatIsNotJSONUnchanged() {
        let parts = ToolOutput.parts(of: [.text(text: "Done.", annotations: nil, _meta: nil)], json: false)
        XCTAssertEqual(parts, [.text("Done.")])
    }

    func testDecodesBinaryContent() {
        let data = Data([0x89, 0x50, 0x4E, 0x47])
        let content: [MCP.Tool.Content] = [
            .image(data: data.base64EncodedString(), mimeType: "image/png", annotations: nil, _meta: nil)
        ]
        XCTAssertEqual(ToolOutput.parts(of: content, json: false), [.binary(mimeType: "image/png", data: data)])
    }

    func testDetailsListRequiredParametersFirst() {
        let tool = MCP.Tool(
            name: "reminders_search",
            description: "Search reminders.",
            inputSchema: .object([
                "type": "object",
                "properties": .object([
                    "limit": .object(["type": "integer", "description": "Most results."]),
                    "lists": .object(["type": "array", "items": .object(["type": "string"])]),
                    "query": .object(["type": "string", "enum": .array(["a", "b"])]),
                ]),
                "required": .array(["query"]),
            ]),
            annotations: .init(readOnlyHint: true)
        )
        XCTAssertEqual(
            ToolOutput.details(tool),
            """
            reminders_search

            Search reminders.

            Parameters:
              query (string, required)
                  One of: a, b
              limit (integer)
                  Most results.
              lists (array of string)

            Hints: read-only
            """
        )
    }
}
