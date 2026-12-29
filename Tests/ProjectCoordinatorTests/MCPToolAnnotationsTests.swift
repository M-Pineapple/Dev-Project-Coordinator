import Foundation
import MCP
import Testing
@testable import ProjectCoordinator

@Suite("MCP tool annotations and SDK floor")
struct MCPToolAnnotationsTests {
    static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // ProjectCoordinatorTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // package root

    static let expectedReadOnlyTools: Set<String> = [
        "get_desk_summary",
        "list_projects",
        "get_project_status",
        "search_desk",
        "search_code_patterns",
        "get_project_timeline",
        "get_activity_heatmap",
        "get_technology_trends",
        "get_project_health",
    ]

    static let expectedIdempotentMutatingTools: Set<String> = [
        "open_desk",
        "move_card",
        "update_card",
        "file_under_project",
        "sync_github_issues",
    ]

    static let expectedNonIdempotentAdditiveTools: Set<String> = [
        "add_project",
        "update_project_status",
        "add_card",
        "rename_column",
        "register_from_workspace",
        "start_desk_server",
    ]

    static let expectedDestructiveTools: Set<String> = [
        "rename_project",
        "merge_projects",
    ]

    static let expectedOpenWorldTools: Set<String> = [
        "sync_github_issues",
    ]

    @Test("every registered tool carries explicit non-empty annotations matching its semantics")
    func everyToolIsAnnotated() {
        let tools = MCPBootstrap.tools
        let allExpected = Self.expectedReadOnlyTools
            .union(Self.expectedIdempotentMutatingTools)
            .union(Self.expectedNonIdempotentAdditiveTools)
            .union(Self.expectedDestructiveTools)
        #expect(tools.count == 22)
        #expect(allExpected.count == 22)

        var seen = Set<String>()
        for tool in tools {
            #expect(seen.insert(tool.name).inserted, "Duplicate tool name: \(tool.name)")
            #expect(allExpected.contains(tool.name), "Unclassified tool in test matrix: \(tool.name)")

            let ann = tool.annotations
            #expect(!ann.isEmpty, "Missing annotations on \(tool.name)")
            #expect((ann.title ?? "").isEmpty == false, "Missing title annotation on \(tool.name)")
            #expect(ann.readOnlyHint != nil, "Missing readOnlyHint on \(tool.name)")
            #expect(ann.destructiveHint != nil, "Missing destructiveHint on \(tool.name)")
            #expect(ann.idempotentHint != nil, "Missing idempotentHint on \(tool.name)")
            let expectedOpenWorld = Self.expectedOpenWorldTools.contains(tool.name)
            #expect(
                ann.openWorldHint == expectedOpenWorld,
                "Unexpected openWorldHint on \(tool.name) (expected \(expectedOpenWorld))"
            )

            if Self.expectedReadOnlyTools.contains(tool.name) {
                #expect(ann.readOnlyHint == true, "Expected readOnlyHint == true on \(tool.name)")
                #expect(ann.destructiveHint == false, "Read-only tool \(tool.name) must not be destructive")
                #expect(ann.idempotentHint == true, "Read-only tool \(tool.name) must be idempotent")
            } else if Self.expectedIdempotentMutatingTools.contains(tool.name) {
                #expect(ann.readOnlyHint == false, "Expected readOnlyHint == false on \(tool.name)")
                #expect(ann.destructiveHint == false, "Expected destructiveHint == false on \(tool.name)")
                #expect(ann.idempotentHint == true, "Expected idempotentHint == true on \(tool.name)")
            } else if Self.expectedNonIdempotentAdditiveTools.contains(tool.name) {
                #expect(ann.readOnlyHint == false, "Expected readOnlyHint == false on \(tool.name)")
                #expect(ann.destructiveHint == false, "Expected destructiveHint == false on \(tool.name)")
                #expect(ann.idempotentHint == false, "Expected idempotentHint == false on \(tool.name)")
            } else if Self.expectedDestructiveTools.contains(tool.name) {
                #expect(ann.readOnlyHint == false, "Expected readOnlyHint == false on \(tool.name)")
                #expect(ann.destructiveHint == true, "Expected destructiveHint == true on \(tool.name)")
                #expect(ann.idempotentHint == false, "Destructive tool \(tool.name) must not claim idempotence")
            }
        }
        #expect(seen == allExpected)
    }

    @Test("ListTools over MCP transport returns exact annotations for all 22 tools")
    func listToolsWireParity() async throws {
        let desk = try TempDesk.make()
        defer { desk.cleanup() }
        let analytics = ProjectAnalytics(knowledgeBasePath: desk.kb.path)
        let manager = ProjectManager(knowledgeBasePath: desk.kb.path, extraAllowedBases: [desk.work.path])
        await manager.initialize(analytics: analytics)

        let server = await MCPBootstrap.makeServer(projectManager: manager, analytics: analytics)
        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()
        try await server.start(transport: serverTransport)

        let client = Client(name: "annotation-probe", version: "1.0")
        _ = try await client.connect(transport: clientTransport)
        let (listedTools, _) = try await client.listTools()

        let declaredByName = Dictionary(uniqueKeysWithValues: MCPBootstrap.tools.map { ($0.name, $0) })
        let listedByName = Dictionary(uniqueKeysWithValues: listedTools.map { ($0.name, $0) })
        #expect(listedTools.count == declaredByName.count)
        #expect(Set(listedByName.keys) == Set(declaredByName.keys))

        for (name, declared) in declaredByName {
            let listed = try #require(listedByName[name], "Tool \(name) missing from ListTools")
            #expect(listed.annotations == declared.annotations, "Wire annotation mismatch for \(name)")
        }

        await client.disconnect()
        await server.stop()
    }

    @Test("Package.swift enforces swift-sdk >= 0.12.1 and resolved pin meets floor when present")
    func swiftSDKFloor() throws {
        let floor = [0, 12, 1]

        let manifest = try String(contentsOf: Self.root.appendingPathComponent("Package.swift"), encoding: .utf8)
        let line = try #require(manifest.split(separator: "\n").first { $0.contains("modelcontextprotocol/swift-sdk") })
        let afterFrom = try #require(line.components(separatedBy: "from: \"").dropFirst().first)
        let manifestVersion = try #require(afterFrom.split(separator: "\"").first.map(String.init))
        let manifestParts = manifestVersion.split(separator: ".").map { Int($0) ?? 0 }
        #expect(!manifestParts.lexicographicallyPrecedes(floor), "Package.swift swift-sdk floor \(manifestVersion) is below 0.12.1")

        let resolvedURL = Self.root.appendingPathComponent("Package.resolved")
        if FileManager.default.fileExists(atPath: resolvedURL.path) {
            let data = try Data(contentsOf: resolvedURL)
            let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            let pins = try #require(json["pins"] as? [[String: Any]])
            let pin = try #require(pins.first { ($0["identity"] as? String) == "swift-sdk" })
            let state = try #require(pin["state"] as? [String: Any])
            let resolvedVersion = try #require(state["version"] as? String)
            let resolvedParts = resolvedVersion.split(separator: ".").map { Int($0) ?? 0 }
            #expect(!resolvedParts.lexicographicallyPrecedes(floor), "Package.resolved swift-sdk \(resolvedVersion) is below 0.12.1")
        }
    }
}
