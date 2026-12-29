import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Parsed `github.com` repository coordinates.
public struct GitHubRepo: Sendable, Equatable {
    public let owner: String
    public let name: String

    public init(owner: String, name: String) {
        self.owner = owner
        self.name = name
    }

    public var slug: String {
        "\(owner)/\(name)"
    }

    /// Strictly parses `github.com` git remotes (HTTPS, HTTP, SSH, git://, or SCP-style).
    public static func parse(remote: String) -> GitHubRepo? {
        let trimmed = remote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard !trimmed.contains("?"), !trimmed.contains("#") else { return nil }
        guard trimmed.unicodeScalars.allSatisfy({ scalar in
            !CharacterSet.whitespacesAndNewlines.contains(scalar) && !CharacterSet.controlCharacters.contains(scalar)
        }) else {
            return nil
        }

        let pathPart: String
        if trimmed.contains("://") {
            guard let components = URLComponents(string: trimmed),
                  let scheme = components.scheme?.lowercased(),
                  ["https", "http", "ssh", "git"].contains(scheme),
                  let host = components.host?.lowercased(),
                  host == "github.com",
                  components.query == nil,
                  components.fragment == nil else {
                return nil
            }
            pathPart = components.path
        } else {
            let lower = trimmed.lowercased()
            if lower.hasPrefix("git@github.com:") {
                pathPart = String(trimmed.dropFirst("git@github.com:".count))
            } else if lower.hasPrefix("github.com:") {
                pathPart = String(trimmed.dropFirst("github.com:".count))
            } else {
                return nil
            }
        }

        let segments = pathPart.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard segments.count == 2 else { return nil }

        let owner = segments[0]
        var repo = segments[1]
        if repo.hasSuffix(".git") {
            repo = String(repo.dropLast(4))
        }
        guard isValidSegment(owner, maxLength: 39), isValidSegment(repo, maxLength: 100) else {
            return nil
        }
        return GitHubRepo(owner: owner, name: repo)
    }

    private static func isValidSegment(_ value: String, maxLength: Int) -> Bool {
        guard !value.isEmpty, value.count <= maxLength else { return false }
        guard value != ".", value != "..", !value.hasPrefix("-") else { return false }
        return value.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil
    }
}

public enum GitHubSyncScope: String, Sendable, Equatable {
    case all
    case issues
    case prs

    public static func parse(_ raw: String?) throws -> GitHubSyncScope {
        guard let raw else { return .all }
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.isEmpty { return .all }
        switch normalized {
        case "all":
            return .all
        case "issues", "issue":
            return .issues
        case "prs", "pr", "pull_requests", "pulls":
            return .prs
        default:
            throw CoordinatorError.invalidGitHubScope(raw)
        }
    }
}

public struct GitHubWorkItem: Sendable, Equatable {
    public var number: Int
    public var title: String
    public var htmlURL: String
    public var isPullRequest: Bool
    public var isDraft: Bool
    public var labels: [String]
    public var author: String?
    public var updatedAt: String?

    public init(
        number: Int,
        title: String,
        htmlURL: String,
        isPullRequest: Bool,
        isDraft: Bool = false,
        labels: [String] = [],
        author: String? = nil,
        updatedAt: String? = nil
    ) {
        self.number = number
        self.title = title
        self.htmlURL = htmlURL
        self.isPullRequest = isPullRequest
        self.isDraft = isDraft
        self.labels = labels
        self.author = author
        self.updatedAt = updatedAt
    }
}

public protocol GitHubClient: Sendable {
    func fetchOpenItems(repo: GitHubRepo, include: GitHubSyncScope, limit: Int) async throws -> [GitHubWorkItem]
}

/// Read-only GitHub REST API client with optional `gh api --method GET` fallback when no token is configured.
public struct DefaultGitHubClient: GitHubClient {
    public let apiBaseURL: String
    public let environment: [String: String]
    public let allowGHFallback: Bool
    public let timeoutSeconds: TimeInterval

    public init(
        apiBaseURL: String = "https://api.github.com",
        environment: [String: String] = ProcessInfo.processInfo.environment,
        allowGHFallback: Bool = true,
        timeoutSeconds: TimeInterval = 15
    ) {
        self.apiBaseURL = apiBaseURL
        self.environment = environment
        self.allowGHFallback = allowGHFallback
        self.timeoutSeconds = timeoutSeconds
    }

    public func fetchOpenItems(
        repo: GitHubRepo,
        include: GitHubSyncScope,
        limit: Int
    ) async throws -> [GitHubWorkItem] {
        let clampedLimit = min(max(limit, 1), 100)
        var items: [GitHubWorkItem] = []

        if include == .all || include == .prs {
            let endpoint = "repos/\(repo.owner)/\(repo.name)/pulls?state=open&per_page=\(clampedLimit)"
            let data = try await fetchJSON(endpoint: endpoint)
            let decoded = try decodePullRequests(from: data, repo: repo)
            items.append(contentsOf: decoded.prefix(clampedLimit))
        }

        if include == .all || include == .issues {
            // GitHub's /issues endpoint also returns PRs; over-fetch so filtering PRs still fills `limit`.
            let perPage = min(max(clampedLimit * 2, 50), 100)
            let endpoint = "repos/\(repo.owner)/\(repo.name)/issues?state=open&per_page=\(perPage)"
            let data = try await fetchJSON(endpoint: endpoint)
            let decoded = try decodeIssues(from: data, repo: repo)
            items.append(contentsOf: decoded.prefix(clampedLimit))
        }

        return items
    }

    private func resolvedToken() -> String? {
        for key in ["GITHUB_TOKEN", "GH_TOKEN"] {
            if let raw = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                return raw
            }
        }
        return nil
    }

    private func fetchJSON(endpoint: String) async throws -> Data {
        let base = apiBaseURL.hasSuffix("/") ? String(apiBaseURL.dropLast()) : apiBaseURL
        guard let url = URL(string: "\(base)/\(endpoint)") else {
            throw CoordinatorError.githubAPIError("Invalid GitHub API URL for endpoint \(endpoint)")
        }

        let token = resolvedToken()
        var request = URLRequest(url: url, timeoutInterval: timeoutSeconds)
        request.httpMethod = "GET"
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("Dev-Project-Coordinator/\(CPCVersion.string)", forHTTPHeaderField: "User-Agent")
        if let token {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let (data, statusCode) = try await performGET(request)
        if (200...299).contains(statusCode) {
            return data
        }

        if token == nil && allowGHFallback && [401, 403, 404].contains(statusCode) {
            let ghData: Data? = await withCheckedContinuation { continuation in
                let client = self
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: client.fetchViaGHCLI(endpoint: endpoint))
                }
            }
            if let ghData {
                return ghData
            }
            throw CoordinatorError.githubAPIError(
                "HTTP \(statusCode) from GitHub API for \(endpoint). Set GITHUB_TOKEN or authenticate with 'gh auth login'."
            )
        }

        throw CoordinatorError.githubAPIError("HTTP \(statusCode) from GitHub API for \(endpoint).")
    }

    private func performGET(_ request: URLRequest) async throws -> (Data, Int) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeoutSeconds
        config.timeoutIntervalForResource = timeoutSeconds * 2
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        return try await withCheckedThrowingContinuation { continuation in
            let task = session.dataTask(with: request) { data, response, error in
                if let error {
                    continuation.resume(throwing: CoordinatorError.githubAPIError(error.localizedDescription))
                    return
                }
                guard let http = response as? HTTPURLResponse else {
                    continuation.resume(throwing: CoordinatorError.githubAPIError("Non-HTTP response from GitHub API"))
                    return
                }
                continuation.resume(returning: (data ?? Data(), http.statusCode))
            }
            task.resume()
        }
    }

    private func findGHExecutable() -> String? {
        var candidates = [
            "/opt/homebrew/bin/gh",
            "/usr/local/bin/gh",
            "/usr/bin/gh",
        ]
        if let pathEnv = environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let candidate = URL(fileURLWithPath: String(dir)).appendingPathComponent("gh").path
                if !candidates.contains(candidate) {
                    candidates.append(candidate)
                }
            }
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private func fetchViaGHCLI(endpoint: String) -> Data? {
        guard let ghPath = findGHExecutable() else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ghPath)
        process.arguments = [
            "api",
            "--method", "GET",
            "-H", "Accept: application/vnd.github+json",
            "-H", "X-GitHub-Api-Version: 2022-11-28",
            endpoint,
        ]
        var procEnv = environment
        procEnv["GH_PROMPT_DISABLED"] = "1"
        procEnv["NO_COLOR"] = "1"
        process.environment = procEnv

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()
        } catch {
            return nil
        }

        let timeout = ProcessTimeout(process: process)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds) {
            timeout.fire()
        }

        let stderrGroup = DispatchGroup()
        stderrGroup.enter()
        let stderrBox = DataBox()
        DispatchQueue.global(qos: .utility).async {
            stderrBox.set(stderrPipe.fileHandleForReading.readDataToEndOfFile())
            stderrGroup.leave()
        }

        let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        stderrGroup.wait()
        timeout.cancel()
        process.waitUntilExit()

        guard process.terminationStatus == 0, !data.isEmpty else {
            return nil
        }
        return data
    }

    private func decodeIssues(from data: Data, repo: GitHubRepo) throws -> [GitHubWorkItem] {
        struct RawIssue: Decodable {
            struct Label: Decodable { let name: String }
            struct User: Decodable { let login: String }
            struct PullRequestMarker: Decodable {}
            let number: Int
            let title: String
            let html_url: String?
            let labels: [Label]?
            let user: User?
            let updated_at: String?
            let pull_request: PullRequestMarker?
        }

        let raw: [RawIssue]
        do {
            raw = try JSONDecoder().decode([RawIssue].self, from: data)
        } catch {
            throw CoordinatorError.githubAPIError("Failed to decode issues response: \(error.localizedDescription)")
        }

        return raw
            .filter { $0.pull_request == nil }
            .map { issue in
                GitHubWorkItem(
                    number: issue.number,
                    title: issue.title,
                    htmlURL: Self.canonicalURL(issue.html_url, repo: repo, number: issue.number, isPullRequest: false),
                    isPullRequest: false,
                    isDraft: false,
                    labels: (issue.labels ?? []).map(\.name),
                    author: issue.user?.login,
                    updatedAt: issue.updated_at
                )
            }
    }

    private func decodePullRequests(from data: Data, repo: GitHubRepo) throws -> [GitHubWorkItem] {
        struct RawPR: Decodable {
            struct Label: Decodable { let name: String }
            struct User: Decodable { let login: String }
            let number: Int
            let title: String
            let html_url: String?
            let draft: Bool?
            let labels: [Label]?
            let user: User?
            let updated_at: String?
        }

        let raw: [RawPR]
        do {
            raw = try JSONDecoder().decode([RawPR].self, from: data)
        } catch {
            throw CoordinatorError.githubAPIError("Failed to decode pull requests response: \(error.localizedDescription)")
        }

        return raw.map { pr in
            GitHubWorkItem(
                number: pr.number,
                title: pr.title,
                htmlURL: Self.canonicalURL(pr.html_url, repo: repo, number: pr.number, isPullRequest: true),
                isPullRequest: true,
                isDraft: pr.draft ?? false,
                labels: (pr.labels ?? []).map(\.name),
                author: pr.user?.login,
                updatedAt: pr.updated_at
            )
        }
    }

    static func canonicalURL(_ candidate: String?, repo: GitHubRepo, number: Int, isPullRequest: Bool) -> String {
        if let candidate = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
           candidate.hasPrefix("https://github.com/") {
            return candidate
        }
        let segment = isPullRequest ? "pull" : "issues"
        return "https://github.com/\(repo.owner)/\(repo.name)/\(segment)/\(number)"
    }
}

public enum GitHubSyncHelpers {
    public static func isAlreadyTracked(_ item: GitHubWorkItem, in cards: [Card]) -> Bool {
        if item.isPullRequest {
            let matches: Set<String> = [
                item.htmlURL,
                "\(item.number)",
                "#\(item.number)",
                "PR \(item.number)",
                "PR #\(item.number)",
            ]
            let pullSuffix = "/pull/\(item.number)"
            return cards.contains { card in
                if let linked = card.linkedPR?.trimmingCharacters(in: .whitespacesAndNewlines), !linked.isEmpty {
                    if matches.contains(linked) || linked.hasSuffix(pullSuffix) {
                        return true
                    }
                }
                return card.note?.contains(item.htmlURL) == true
            }
        }
        let issuePrefix = "#\(item.number): "
        let altPrefix = "Issue #\(item.number): "
        return cards.contains { card in
            if card.note?.contains(item.htmlURL) == true {
                return true
            }
            return card.title.hasPrefix(issuePrefix) || card.title.hasPrefix(altPrefix)
        }
    }

    public static func cardTitle(for item: GitHubWorkItem) -> String {
        let collapsed = item.title
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .split(whereSeparator: { $0 == " " })
            .joined(separator: " ")
        let prefix = item.isPullRequest ? "PR #\(item.number): " : "#\(item.number): "
        let maxLen = min(200, SecurityValidator.maxDescriptionLength)
        return String((prefix + collapsed).prefix(maxLen))
    }

    public static func targetColumn(
        for item: GitHubWorkItem,
        requestedColumn: String?,
        boardColumns: [String]
    ) -> String {
        if let requestedColumn {
            return requestedColumn
        }
        let fallback = boardColumns.first ?? "backlog"
        if item.isPullRequest {
            let preferred = item.isDraft
                ? ["doing", "review", "backlog"]
                : ["review", "doing", "backlog"]
            return preferred.first { boardColumns.contains($0) } ?? fallback
        }
        return boardColumns.contains("backlog") ? "backlog" : fallback
    }

    public static func renderReport(
        projectName: String,
        repo: GitHubRepo,
        items: [GitHubWorkItem],
        trackedURLs: Set<String>,
        createdByURL: [String: Card],
        createCards: Bool
    ) -> String {
        let prs = items.filter(\.isPullRequest)
        let issues = items.filter { !$0.isPullRequest }

        var lines: [String] = [
            "# GitHub Sync: \(projectName) (`\(repo.slug)`)",
            "",
            "Open PRs: \(prs.count) | Open issues: \(issues.count)",
        ]

        func appendSection(_ heading: String, sectionItems: [GitHubWorkItem]) {
            guard !sectionItems.isEmpty else { return }
            lines.append("")
            lines.append("## \(heading)")
            for item in sectionItems {
                let draftTag = item.isDraft ? " [draft]" : ""
                let labelTag = item.labels.isEmpty ? "" : " [\(item.labels.joined(separator: ", "))]"
                let cleanTitle = item.title
                    .replacingOccurrences(of: "\r\n", with: " ")
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let status: String
                if let created = createdByURL[item.htmlURL] {
                    status = "created \(created.id) in \(created.column)"
                } else if trackedURLs.contains(item.htmlURL) {
                    status = "tracked"
                } else {
                    status = "untracked"
                }
                lines.append("- #\(item.number) \(cleanTitle)\(draftTag)\(labelTag) — \(item.htmlURL) (\(status))")
            }
        }

        appendSection("Open Pull Requests", sectionItems: prs)
        appendSection("Open Issues", sectionItems: issues)

        let createdCount = createdByURL.count
        let alreadyTrackedCount = items.filter { trackedURLs.contains($0.htmlURL) }.count
        let untrackedCount = items.count - createdCount - alreadyTrackedCount

        lines.append("")
        lines.append("Created: \(createdCount), Already tracked: \(alreadyTrackedCount)")
        if !createCards && untrackedCount > 0 {
            lines.append("Read-only preview: GitHub was not modified. Pass `createCards: true` to create local linked cards.")
        } else {
            lines.append("GitHub was only read and was not modified.")
        }
        return lines.joined(separator: "\n")
    }
}

private final class ProcessTimeout: @unchecked Sendable {
    private let process: Process
    private let lock = NSLock()
    private var cancelled = false

    init(process: Process) {
        self.process = process
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    func fire() {
        lock.lock()
        let skip = cancelled
        lock.unlock()
        if !skip, process.isRunning {
            process.terminate()
        }
    }
}

private final class DataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func set(_ value: Data) {
        lock.lock()
        data = value
        lock.unlock()
    }
}
