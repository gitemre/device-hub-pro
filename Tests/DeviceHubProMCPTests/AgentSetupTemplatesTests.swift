import DeviceHubProMCP
import XCTest

final class AgentSetupTemplatesTests: XCTestCase {
    func testClaudeCodeCommandQuotesPathsWithSpaces() {
        let cmd = AgentSetupTemplates.claudeCodeCommand()
        XCTAssertEqual(
            cmd,
            #"claude mcp add --transport stdio device-hub-pro -- "/Applications/Device Hub Pro.app/Contents/MacOS/dhp" mcp"#
        )
    }

    func testMCPJSONConfigIsValidJSONWithAbsoluteCommandPath() throws {
        let raw = AgentSetupTemplates.mcpJSONConfig()
        let decoded = try JSONDecoder().decode(JSONValue.self, from: Data(raw.utf8))
        let server = decoded.objectValue?["mcpServers"]?.objectValue?["device-hub-pro"]?.objectValue
        XCTAssertEqual(server?.string("command"), AgentSetupTemplates.defaultCLIPath)
        XCTAssertEqual(server?["args"]?.arrayValue, [.string("mcp")])
    }

    func testEmbeddedSkillMarkdownContainsFrontmatterAndAllPhase1Commands() {
        let skill = AgentSetupTemplates.skillMarkdown
        XCTAssertTrue(skill.hasPrefix("---\nname: device-hub-pro\n"))
        for tool in AgentToolCatalog.tools {
            XCTAssertTrue(skill.contains(tool.name), "SKILL.md should document \(tool.name)")
        }
    }
}
