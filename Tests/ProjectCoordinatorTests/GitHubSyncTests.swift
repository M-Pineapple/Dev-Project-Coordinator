import Foundation
import MCP
import Testing
@testable import ProjectCoordinator
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

@Suite("GitHub Issues and PR sync (#35)", .serialized)
struct GitHubSyncTests {
    @Test("GitHubRepo.parse accepts valid github.com remotes and rejects lookalikes")
    func repoParse() {
        let expected = GitHubRepo(owner: "M-Pineapple", name: "Dev-Project-Coordinator")
        #expect(GitHubRepo.parse(remote: "https://github.com/M-Pineapple/Dev-Project-Coordinator.git") == expected)
        #expect(GitHubRepo.parse(remote: "https://github.com/M-Pineapple/Dev-Project-Coordinator/") == expected)
        #expect(GitHubRepo.parse(remote: "http://github.com/acme/app") == GitHubRepo(owner: "acme", name: "app"))
        #expect(GitHubRepo.parse(remote: "git@github.com:acme/app.git") == GitHubRepo(owner: "acme", name: "app"))
        #expect(GitHubRepo.parse(remote: "ssh://git@github.com/acme/app.git") == GitHubRepo(owner: "acme", name: "app"))
        #expect(GitHubRepo.parse(remote: "git://github.com/acme/app.git") == GitHubRepo(owner: "acme", name: "app"))
        #expect(GitHubRepo.parse(remote: "HTTPS://GITHUB.COM/Acme/App.git") == GitHubRepo(owner: "Acme", name: "App"))

        let rejected = [
            "https://gitlab.com/acme/app.git",
            "https://github.com.evil.com/acme/app.git",
            "https://github.com@evil.com/acme/app.git",
            "https://github.com/acme/../secret",
            "https://github.com/acme/app?foo=bar",
            "https://github.com/acme/app#frag",
            "https://github.com/only-owner",
            "git@evil.com:acme/app.git",
            "https://github.com/acme/app/.git",
            "",
        ]
        for raw in rejected {
            #expect(GitHubRepo.parse(remote: raw) == nil, "Expected rejection for \(raw)")
        }
    }

    @Test("DefaultGitHubClient fetches issues and PRs, sends auth headers, sanitizes URLs, and maps errors")
    func defaultClientLoopbackHTTP() async throws {
        let issuesJSON = #"""
        [
          {
            "number": 10,
            "title": "Fix framing",
            "html_url": "https://evil.example/acme/app/issues/10",
            "labels": [{"name": "bug"}],
            "user": {"login": "alice"},
            "updated_at": "2026-12-20T10:00:00Z"
          },
          {
            "number": 42,
            "title": "PR echoed on issues endpoint",
            "html_url": "https://github.com/acme/app/pull/42",
            "pull_request": {"url": "https://api.github.com/repos/acme/app/pulls/42"}
          }
        ]
        """#
        let pullsJSON = #"""
        [
          {
            "number": 42,
            "title": "Harden server",
            "html_url": "https://github.com/acme/app/pull/42",
            "draft": false,
            "labels": [{"name": "P2"}],
            "user": {"login": "bob"},
            "updated_at": "2026-12-21T12:00:00Z"
          },
          {
            "number": 43,
            "title": "WIP sync tool",
            "html_url": "javascript:alert(1)",
            "draft": true,
            "labels": [],
            "user": {"login": "carol"},
            "updated_at": "2026-12-22T12:00:00Z"
          }
        ]
        """#

        let stub = try StubGitHubServer { path in
            if path.hasPrefix("/repos/acme/app/issues") {
                return (200, "OK", issuesJSON)
            }
            if path.hasPrefix("/repos/acme/app/pulls") {
                return (200, "OK", pullsJSON)
            }
            if path.hasPrefix("/repos/acme/missing/") {
                return (404, "Not Found", #"{"message":"Not Found"}"#)
            }
            if path.hasPrefix("/repos/acme/private/") {
                return (401, "Unauthorized", #"{"message":"Bad credentials"}"#)
            }
            return (404, "Not Found", "{}")
        }
        defer { stub.stop() }

        let client = DefaultGitHubClient(
            apiBaseURL: "http://127.0.0.1:\(stub.port)",
            environment: ["GITHUB_TOKEN": "test-token"],
            allowGHFallback: false,
            timeoutSeconds: 5
        )
        let repo = GitHubRepo(owner: "acme", name: "app")
        let items = try await client.fetchOpenItems(repo: repo, include: .all, limit: 25)

        #expect(items.count == 3)
        let prs = items.filter(\.isPullRequest)
        let issues = items.filter { !$0.isPullRequest }
        #expect(prs.count == 2)
        #expect(issues.count == 1)

        #expect(prs[0].number == 42)
        #expect(prs[0].isDraft == false)
        #expect(prs[0].labels == ["P2"])
        #expect(prs[0].htmlURL == "https://github.com/acme/app/pull/42")

        #expect(prs[1].number == 43)
        #expect(prs[1].isDraft == true)
        #expect(prs[1].htmlURL == "https://github.com/acme/app/pull/43")

        #expect(issues[0].number == 10)
        #expect(issues[0].title == "Fix framing")
        #expect(issues[0].labels == ["bug"])
        #expect(issues[0].author == "alice")
        #expect(issues[0].htmlURL == "https://github.com/acme/app/issues/10")

        let captured = stub.recordedRequests
        #expect(captured.count == 2)
        for req in captured {
            #expect(req.method == "GET")
            #expect(req.headers["authorization"] == "Bearer test-token")
            #expect(req.headers["x-github-api-version"] == "2022-11-28")
            #expect(req.headers["accept"] == "application/vnd.github+json")
        }

        await #expect(throws: CoordinatorError.self) {
            _ = try await client.fetchOpenItems(
                repo: GitHubRepo(owner: "acme", name: "missing"),
                include: .issues,
                limit: 10
            )
        }
        await #expect(throws: CoordinatorError.self) {
            _ = try await client.fetchOpenItems(
                repo: GitHubRepo(owner: "acme", name: "private"),
                include: .prs,
                limit: 10
            )
        }
    }

    @Test("syncGitHubIssues supports preview, idempotent card creation, filters, column override, and git fallback")
    func projectManagerSyncFlow() async throws {
        let desk = try TempDesk.make()
        defer { desk.cleanup() }
        let repoDir = desk.work.appendingPathComponent("widget-kit")
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        try "{\"name\":\"widget-kit\"}\n".write(to: repoDir.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        try runGit(["init"], cwd: repoDir)
        try runGit(["remote", "add", "origin", "https://github.com/acme/widget-kit.git"], cwd: repoDir)

        let mockItems = [
            GitHubWorkItem(
                number: 42,
                title: "Existing PR",
                htmlURL: "https://github.com/acme/widget-kit/pull/42",
                isPullRequest: true,
                isDraft: false,
                labels: ["enhancement"]
            ),
            GitHubWorkItem(
                number: 44,
                title: "Ready PR",
                htmlURL: "https://github.com/acme/widget-kit/pull/44",
                isPullRequest: true,
                isDraft: false
            ),
            GitHubWorkItem(
                number: 45,
                title: "Draft PR",
                htmlURL: "https://github.com/acme/widget-kit/pull/45",
                isPullRequest: true,
                isDraft: true
            ),
            GitHubWorkItem(
                number: 12,
                title: "Fix crash",
                htmlURL: "https://github.com/acme/widget-kit/issues/12",
                isPullRequest: false,
                labels: ["bug"]
            ),
        ]
        let mock = MockGitHubClient(items: mockItems)
        let analytics = ProjectAnalytics(knowledgeBasePath: desk.kb.path)
        let manager = ProjectManager(
            knowledgeBasePath: desk.kb.path,
            extraAllowedBases: [desk.work.path],
            githubClient: mock
        )
        await manager.initialize(analytics: analytics)

        _ = try await manager.registerFromWorkspace(
            cwd: repoDir.path,
            gitRemote: "https://github.com/acme/widget-kit.git",
            branch: "main",
            openPR: "42"
        )

        // Summary-only preview leaves cards untouched.
        let cardsBefore = try await manager.boardSnapshot().cards
        let preview = try await manager.syncGitHubIssues(projectName: "widget-kit", createCards: false)
        let cardsAfterPreview = try await manager.boardSnapshot().cards
        #expect(cardsAfterPreview == cardsBefore)
        #expect(preview.contains("Open PRs: 3 | Open issues: 1"))
        #expect(preview.contains("Created: 0, Already tracked: 1"))
        #expect(preview.contains("Read-only preview"))
        #expect(preview.contains("tracked"))

        // createCards: true creates only the 3 untracked items and updates desk HTML.
        let deskHTMLURL = desk.kb.appendingPathComponent("desk/index.html")
        try? FileManager.default.removeItem(at: deskHTMLURL)
        let createdReport = try await manager.syncGitHubIssues(projectName: "widget-kit", createCards: true)
        #expect(createdReport.contains("Created: 3, Already tracked: 1"))
        #expect(FileManager.default.fileExists(atPath: deskHTMLURL.path))

        let cards = try await manager.boardSnapshot().cards.filter { $0.project == "widget-kit" }
        let pr44 = try #require(cards.first { $0.linkedPR == "https://github.com/acme/widget-kit/pull/44" })
        #expect(pr44.column == "review")
        let pr45 = try #require(cards.first { $0.linkedPR == "https://github.com/acme/widget-kit/pull/45" })
        #expect(pr45.column == "doing")
        #expect(pr45.note == "Draft PR")
        let issue12 = try #require(cards.first { $0.title == "#12: Fix crash" })
        #expect(issue12.column == "backlog")
        #expect(issue12.linkedPR == nil)
        #expect(issue12.note == "https://github.com/acme/widget-kit/issues/12")

        // Second run is idempotent.
        let secondReport = try await manager.syncGitHubIssues(projectName: "widget-kit", createCards: true)
        #expect(secondReport.contains("Created: 0, Already tracked: 4"))
        #expect(try await manager.boardSnapshot().cards.count == cardsAfterPreview.count + 3)

        // Include filters & invalid scope.
        let issuesOnly = try await manager.syncGitHubIssues(projectName: "widget-kit", include: "issues")
        #expect(issuesOnly.contains("Open PRs: 0 | Open issues: 1"))
        let prsOnly = try await manager.syncGitHubIssues(projectName: "widget-kit", include: "prs")
        #expect(prsOnly.contains("Open PRs: 3 | Open issues: 0"))
        await #expect(throws: CoordinatorError.self) {
            _ = try await manager.syncGitHubIssues(projectName: "widget-kit", include: "milestones")
        }

        // Custom column override and unknown column error.
        let freshIssue = GitHubWorkItem(
            number: 99,
            title: "Move me to doing",
            htmlURL: "https://github.com/acme/widget-kit/issues/99",
            isPullRequest: false
        )
        mock.setItems([freshIssue])
        _ = try await manager.syncGitHubIssues(projectName: "widget-kit", createCards: true, column: "doing")
        let card99 = try #require(try await manager.boardSnapshot().cards.first { $0.title == "#99: Move me to doing" })
        #expect(card99.column == "doing")
        await #expect(throws: CoordinatorError.self) {
            _ = try await manager.syncGitHubIssues(projectName: "widget-kit", createCards: true, column: "nope")
        }

        // Fallback to local git origin remote when project.repoURL is nil (added via add_project).
        let fallbackDir = desk.work.appendingPathComponent("fallback-repo")
        try FileManager.default.createDirectory(at: fallbackDir, withIntermediateDirectories: true)
        try runGit(["init"], cwd: fallbackDir)
        try runGit(["remote", "add", "origin", "git@github.com:acme/fallback-repo.git"], cwd: fallbackDir)
        _ = try await manager.addProjectSecure(name: "FallbackRepo", path: fallbackDir.path, description: "git fallback")
        mock.setItems([freshIssue])
        let fallbackReport = try await manager.syncGitHubIssues(projectName: "FallbackRepo")
        #expect(fallbackReport.contains("acme/fallback-repo"))

        // Non-coding project without remote fails cleanly.
        _ = try await manager.fileUnderProject(name: "Editorial", kind: .writing)
        await #expect(throws: CoordinatorError.self) {
            _ = try await manager.syncGitHubIssues(projectName: "Editorial")
        }

        // Non-GitHub remote fails cleanly.
        let gitlabDir = desk.work.appendingPathComponent("gitlab-repo")
        try FileManager.default.createDirectory(at: gitlabDir, withIntermediateDirectories: true)
        try runGit(["init"], cwd: gitlabDir)
        try runGit(["remote", "add", "origin", "https://gitlab.com/acme/gitlab-repo.git"], cwd: gitlabDir)
        _ = try await manager.registerFromWorkspace(cwd: gitlabDir.path, gitRemote: "https://gitlab.com/acme/gitlab-repo.git")
        await #expect(throws: CoordinatorError.self) {
            _ = try await manager.syncGitHubIssues(projectName: "gitlab-repo")
        }
    }

    @Test("sync_github_issues works end-to-end over MCP CallTool wire transport")
    func mcpWireCallTool() async throws {
        let desk = try TempDesk.make()
        defer { desk.cleanup() }
        let repoDir = desk.work.appendingPathComponent("wire-app")
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        let mock = MockGitHubClient(items: [
            GitHubWorkItem(
                number: 7,
                title: "Wire issue",
                htmlURL: "https://github.com/acme/wire-app/issues/7",
                isPullRequest: false
            )
        ])

        let analytics = ProjectAnalytics(knowledgeBasePath: desk.kb.path)
        let manager = ProjectManager(
            knowledgeBasePath: desk.kb.path,
            extraAllowedBases: [desk.work.path],
            githubClient: mock
        )
        await manager.initialize(analytics: analytics)
        _ = try await manager.registerFromWorkspace(
            cwd: repoDir.path,
            gitRemote: "https://github.com/acme/wire-app.git"
        )

        let server = await MCPBootstrap.makeServer(projectManager: manager, analytics: analytics)
        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()
        try await server.start(transport: serverTransport)

        let client = Client(name: "github-sync-probe", version: "1.0")
        _ = try await client.connect(transport: clientTransport)
        let (content, isError) = try await client.callTool(
            name: "sync_github_issues",
            arguments: [
                "projectName": .string("wire-app"),
                "createCards": .bool(true),
            ]
        )
        #expect(isError != true)
        let text = content.compactMap { part -> String? in
            if case .text(let value, _, _) = part { return value }
            return nil
        }.joined()
        #expect(text.contains("acme/wire-app"))
        #expect(text.contains("Created: 1, Already tracked: 0"))
        #expect(try await manager.boardSnapshot().cards.contains { $0.title == "#7: Wire issue" })

        await client.disconnect()
        await server.stop()
    }
}

private final class MockGitHubClient: GitHubClient, @unchecked Sendable {
    private let lock = NSLock()
    private var storedItems: [GitHubWorkItem]

    init(items: [GitHubWorkItem]) {
        self.storedItems = items
    }

    func setItems(_ items: [GitHubWorkItem]) {
        lock.lock()
        storedItems = items
        lock.unlock()
    }

    private func currentItems() -> [GitHubWorkItem] {
        lock.lock()
        defer { lock.unlock() }
        return storedItems
    }

    func fetchOpenItems(repo: GitHubRepo, include: GitHubSyncScope, limit: Int) async throws -> [GitHubWorkItem] {
        let snapshot = currentItems()
        return snapshot.filter { item in
            switch include {
            case .all: return true
            case .issues: return !item.isPullRequest
            case .prs: return item.isPullRequest
            }
        }.prefix(limit).map { $0 }
    }
}

private struct RecordedStubRequest: Sendable {
    let method: String
    let path: String
    let headers: [String: String]
}

private final class StubGitHubServer: @unchecked Sendable {
    let port: UInt16
    private let handler: @Sendable (String) -> (Int, String, String)
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var running = false
    private var requests: [RecordedStubRequest] = []

    init(handler: @escaping @Sendable (String) -> (Int, String, String)) throws {
        self.handler = handler
        let fd = socket(AF_INET, ghTestSockStream, 0)
        guard fd >= 0 else { throw CoordinatorError.fileSystemError("socket") }
        var reuse: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout.size(ofValue: reuse)))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(0).bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0, listen(fd, 8) == 0 else {
            close(fd)
            throw CoordinatorError.fileSystemError("bind/listen")
        }
        var actual = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &actual) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        guard nameRes == 0 else {
            close(fd)
            throw CoordinatorError.fileSystemError("getsockname")
        }
        self.port = UInt16(bigEndian: actual.sin_port)
        self.listenFD = fd
        self.running = true

        let server = self
        Thread.detachNewThread {
            server.serveLoop()
        }
    }

    var recordedRequests: [RecordedStubRequest] {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }

    func stop() {
        lock.lock()
        running = false
        let fd = listenFD
        listenFD = -1
        lock.unlock()
        if fd >= 0 {
            _ = shutdown(fd, ghTestShutRDWR)
            close(fd)
        }
    }

    private func isRunning() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    private func serveLoop() {
        while isRunning() {
            lock.lock()
            let fd = listenFD
            lock.unlock()
            if fd < 0 { break }

            var addr = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let client = withUnsafeMutablePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(fd, $0, &len)
                }
            }
            if client < 0 {
                if !isRunning() { break }
                continue
            }
            #if canImport(Darwin)
            var noSigPipe: Int32 = 1
            _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            #endif
            var timeout = timeval(tv_sec: 5, tv_usec: 0)
            _ = setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

            var data = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            let sep = Data("\r\n\r\n".utf8)
            while data.range(of: sep) == nil && data.count < 16_384 {
                let n = buf.withUnsafeMutableBytes { read(client, $0.baseAddress, $0.count) }
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    break
                }
                data.append(contentsOf: buf.prefix(n))
            }

            if let range = data.range(of: sep),
               let headerText = String(data: data.prefix(range.lowerBound), encoding: .utf8) {
                let lines = headerText.split(separator: "\r\n", omittingEmptySubsequences: false)
                if let first = lines.first {
                    let parts = first.split(separator: " ")
                    let method = parts.count > 0 ? String(parts[0]) : ""
                    let path = parts.count > 1 ? String(parts[1]) : ""
                    var headers: [String: String] = [:]
                    for line in lines.dropFirst() {
                        guard let colon = line.firstIndex(of: ":") else { continue }
                        let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                        let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                        headers[k] = v
                    }
                    lock.lock()
                    requests.append(RecordedStubRequest(method: method, path: path, headers: headers))
                    lock.unlock()

                    let (status, reason, body) = handler(path)
                    let bodyData = Data(body.utf8)
                    let respHeader = "HTTP/1.1 \(status) \(reason)\r\n"
                        + "Content-Type: application/json\r\n"
                        + "Content-Length: \(bodyData.count)\r\n"
                        + "Connection: close\r\n\r\n"
                    var payload = Data(respHeader.utf8)
                    payload.append(bodyData)
                    payload.withUnsafeBytes { raw in
                        guard let base = raw.baseAddress else { return }
                        var sent = 0
                        while sent < raw.count {
                            let n: Int
                            #if canImport(Glibc)
                            n = send(client, base.advanced(by: sent), raw.count - sent, Int32(MSG_NOSIGNAL))
                            #else
                            n = write(client, base.advanced(by: sent), raw.count - sent)
                            #endif
                            if n > 0 {
                                sent += n
                            } else if n < 0 && errno == EINTR {
                                continue
                            } else {
                                break
                            }
                        }
                    }
                }
            }
            close(client)
        }
    }
}

private func runGit(_ args: [String], cwd: URL) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["git"] + args
    process.currentDirectoryURL = cwd
    process.standardOutput = Pipe()
    process.standardError = Pipe()
    try process.run()
    process.waitUntilExit()
    #expect(process.terminationStatus == 0)
}

#if canImport(Glibc)
private let ghTestSockStream = Int32(SOCK_STREAM.rawValue)
private let ghTestShutRDWR = Int32(SHUT_RDWR)
#else
private let ghTestSockStream = SOCK_STREAM
private let ghTestShutRDWR = SHUT_RDWR
#endif
