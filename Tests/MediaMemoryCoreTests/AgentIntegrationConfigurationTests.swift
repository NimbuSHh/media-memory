import Foundation
@testable import MediaMemoryCore
import XCTest

final class AgentIntegrationConfigurationTests: XCTestCase {
    private let serverName = "media-memory"

    func testQuotedCommentedHeaderAndChildTablesAreReplacedTogether() throws {
        let source = """
        model = "example"
        [ mcp_servers . 'media-memory' ] # user comment
        command = "/old/server"
        [mcp_servers."media-memory".env]
        MEDIA_MEMORY_DATA_ROOT = "/old/data"
        [mcp_servers.other]
        command = "/keep/other"
        """ + "\n"
        XCTAssertTrue(try AgentIntegrationConfiguration.containsCodexServer(in: source, name: serverName))
        let result = try AgentIntegrationConfiguration.updatingCodexServer(in: source, name: serverName, command: "/new/server")
        XCTAssertEqual(result, """
        model = "example"
        [mcp_servers.other]
        command = "/keep/other"
        [mcp_servers."media-memory"]
        command = "/new/server"
        """ + "\n")
        XCTAssertFalse(result.contains("/old"))
    }

    func testUninstallRemovesChildOnlyDeclarationAndPreservesSimilarNames() throws {
        let source = """
        [mcp_servers.media-memory.env]
        TOKEN = "example"
        [mcp_servers.media-memory-other]
        command = "/keep"
        """ + "\n"
        let result = try AgentIntegrationConfiguration.updatingCodexServer(in: source, name: serverName, command: nil)
        XCTAssertEqual(result, "[mcp_servers.media-memory-other]\ncommand = \"/keep\"\n")
        XCTAssertFalse(try AgentIntegrationConfiguration.containsCodexServer(in: result, name: serverName))
    }

    func testFakeHeadersInsideMultilineStringsAndArraysArePreserved() throws {
        let prefix = #"""
        instructions = """
        [mcp_servers.media-memory]
        do not interpret this as a server
        """
        literal = '''
        [mcp_servers.media-memory.env]
        '''
        nested = [
          ["first", "second"],
          ["third"],
        ]
        """# + "\n"
        let source = prefix + "[mcp_servers.media-memory]\ncommand = \"/remove\"\n"
        let result = try AgentIntegrationConfiguration.updatingCodexServer(in: source, name: serverName, command: nil)
        XCTAssertEqual(result, prefix)
        XCTAssertFalse(try AgentIntegrationConfiguration.containsCodexServer(in: prefix, name: serverName))
    }

    func testUnicodeEscapedTableNameIsRecognizedAndPathsAreEscaped() throws {
        let source = #"[mcp_servers."media\u002dmemory"] # escaped spelling"# + "\ncommand = \"/old\"\n"
        let command = "/Applications/My \"Quoted\" \\ App/media-memory-mcp"
        let result = try AgentIntegrationConfiguration.updatingCodexServer(in: source, name: serverName, command: command)
        XCTAssertFalse(result.contains("/old"))
        XCTAssertTrue(result.contains(#"\"Quoted\""#))
        XCTAssertTrue(result.contains(#"\\ App"#))
        XCTAssertTrue(try AgentIntegrationConfiguration.containsCodexServer(in: result, name: serverName))
    }

    func testInlineAndDottedServerDeclarationsAreRejectedWithoutProducingReplacement() {
        let sources = [
            #"mcp_servers = { other = { command = "/keep" } }"#,
            #"mcp_servers.media-memory.command = "/old""#,
            "[mcp_servers]\nmedia-memory = { command = \"/old\" }",
            "[[mcp_servers]]\nname = \"media-memory\""
        ]
        for source in sources {
            XCTAssertThrowsError(try AgentIntegrationConfiguration.updatingCodexServer(
                in: source, name: serverName, command: "/new"
            ))
        }
    }

    func testUnterminatedValuesAndMalformedHeadersRefuseEditing() {
        for source in [
            "instructions = \"\"\"unfinished\n[mcp_servers.media-memory]",
            "args = [\n\"unfinished\"",
            "[mcp_servers.media-memory] unexpected text",
            "command = \"unfinished"
        ] {
            XCTAssertThrowsError(try AgentIntegrationConfiguration.updatingCodexServer(
                in: source, name: serverName, command: "/new"
            ))
        }
    }

    func testUninstallAbsentServerIsBytePreservingIncludingCRLF() throws {
        let source = "model = \"example\"\r\n[mcp_servers.other]\r\ncommand = \"/keep\"\r\n"
        XCTAssertEqual(try AgentIntegrationConfiguration.updatingCodexServer(
            in: source, name: serverName, command: nil
        ), source)
    }
}
