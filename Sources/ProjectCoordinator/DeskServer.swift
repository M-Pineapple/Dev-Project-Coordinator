import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public enum DeskServerError: LocalizedError, Sendable, Equatable {
    case nonLoopbackBind(String)
    case listenFailed(String)
    case alreadyRunning
    case tokenFileFailed
    case portInUse(UInt16)

    public var errorDescription: String? {
        switch self {
        case .nonLoopbackBind(let host):
            return "Desk server must bind to 127.0.0.1, not \(host)"
        case .listenFailed(let message):
            return "Desk server listen failed: \(message)"
        case .alreadyRunning:
            return "Desk server is already running"
        case .tokenFileFailed:
            return "Desk server could not write the write-token file"
        case .portInUse(let port):
            return "Desk port \(port) is already in use. Stop the other process or set DPC_DESK_PORT / security-config deskPort."
        }
    }
}

public enum ContentLengthParse: Equatable, Sendable {
    case none
    case value(Int)
    case invalid
}

public enum TransferEncodingParse: Equatable, Sendable {
    case none
    case unsupported
    case invalid
}

public struct HTTPRequest: Sendable {
    public var method: String
    public var path: String
    public var headers: [String: String]
    public var body: Data
}

public struct HTTPResponse: Sendable {
    public var status: Int
    public var reason: String
    public var headers: [String: String]
    public var body: Data

    public static let securityHeaders: [String: String] = [
        "Content-Security-Policy": "default-src 'none'; script-src 'self' 'unsafe-inline'; style-src 'unsafe-inline'; img-src 'self' data:; manifest-src 'self'; connect-src 'self'; frame-ancestors 'none'",
        "X-Content-Type-Options": "nosniff",
        "Referrer-Policy": "no-referrer"
    ]

    public init(status: Int, reason: String, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.reason = reason
        self.headers = Self.mergeSecurityHeaders(headers)
        self.body = body
    }

    public static func mergeSecurityHeaders(_ extra: [String: String]) -> [String: String] {
        var headers = securityHeaders
        extra.forEach { headers[$0.key] = $0.value }
        return headers
    }

    public static func text(_ status: Int, _ reason: String, _ body: String, extra: [String: String] = [:]) -> HTTPResponse {
        let data = Data(body.utf8)
        var headers = [
            "Content-Type": "text/plain; charset=utf-8",
            "Content-Length": String(data.count),
            "Cache-Control": "no-store"
        ]
        extra.forEach { headers[$0.key] = $0.value }
        return HTTPResponse(status: status, reason: reason, headers: headers, body: data)
    }

    public static func html(_ html: String, setCookie: String? = nil) -> HTTPResponse {
        let data = Data(html.utf8)
        var headers = [
            "Content-Type": "text/html; charset=utf-8",
            "Content-Length": String(data.count),
            "Cache-Control": "no-store"
        ]
        if let setCookie { headers["Set-Cookie"] = setCookie }
        return HTTPResponse(status: 200, reason: "OK", headers: headers, body: data)
    }

    public static func redirect(location: String, setCookie: String? = nil) -> HTTPResponse {
        var headers = [
            "Location": location,
            "Content-Length": "0",
            "Cache-Control": "no-store"
        ]
        if let setCookie { headers["Set-Cookie"] = setCookie }
        return HTTPResponse(status: 303, reason: "See Other", headers: headers, body: Data())
    }

    public static func bytes(_ body: Data, contentType: String) -> HTTPResponse {
        HTTPResponse(
            status: 200,
            reason: "OK",
            headers: [
                "Content-Type": contentType,
                "Content-Length": String(body.count),
                "Cache-Control": "no-store"
            ],
            body: body
        )
    }

    public static func json(_ status: Int, _ reason: String, _ body: String) -> HTTPResponse {
        let data = Data(body.utf8)
        return HTTPResponse(
            status: status,
            reason: reason,
            headers: [
                "Content-Type": "application/json; charset=utf-8",
                "Content-Length": String(data.count),
                "Cache-Control": "no-store"
            ],
            body: data
        )
    }
}

private struct SignInCode: Sendable {
    let hex: String
    let createdAt: Date
}

enum PresentedToken: Equatable, Sendable {
    case missing
    case match
    case mismatch
}

/// Loopback HTTP server for optional drag-and-drop. Bind is 127.0.0.1 only.
public final class DeskServer: @unchecked Sendable {
    public static let maxBodyBytes = 65_536
    public static let maxHeaderBytes = 8_192
    public static let maxConcurrentConnections = 16
    public static let socketTimeoutSeconds: Int = 5
    public static let defaultPort: UInt16 = 47_821
    public static let signInCodeTTL: TimeInterval = 10 * 60

    public let bindHost: String
    public private(set) var port: UInt16
    public private(set) var token: String
    public let tokenFileURL: URL
    /// Test seam for sign-in expiry. Production uses the system clock.
    public var now: @Sendable () -> Date = { Date() }
    private let htmlProvider: @Sendable () -> String
    private let onMove: @Sendable (String, String) throws -> Void
    private let onAdd: @Sendable (String, String) throws -> Void
    private let connectionSlots: DispatchSemaphore
    private var listenFD: Int32 = -1
    private var running = false
    private var activeClientFDs: Set<Int32> = []
    private let lock = NSLock()
    private var signInCode: SignInCode?

    public init(
        knowledgeBasePath: String,
        bindHost: String = "127.0.0.1",
        port: UInt16 = 0,
        htmlProvider: @escaping @Sendable () -> String,
        onMove: @escaping @Sendable (String, String) throws -> Void,
        onAdd: @escaping @Sendable (String, String) throws -> Void,
        maxConcurrentConnections: Int = DeskServer.maxConcurrentConnections
    ) throws {
        try Self.validateBindHost(bindHost)
        self.bindHost = bindHost
        self.port = port
        self.htmlProvider = htmlProvider
        self.onMove = onMove
        self.onAdd = onAdd
        self.connectionSlots = DispatchSemaphore(value: max(1, maxConcurrentConnections))
        let kbURL = URL(fileURLWithPath: knowledgeBasePath, isDirectory: true)
        let desk = kbURL.appendingPathComponent("desk", isDirectory: true)
        try FileManager.default.createDirectory(at: kbURL, withIntermediateDirectories: true)
        // A new desk directory is private. An existing one keeps its mode, with a warning if it is unsafe.
        try FileManager.default.createDirectory(
            at: desk,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        if let warning = Self.deskDirectoryWarning(desk) {
            CPCLog.warning("Desk directory \(warning). The write token file lives there.")
        }
        let tokenURL = desk.appendingPathComponent(".write-token")
        self.tokenFileURL = tokenURL
        // Reuse a valid persisted token so session cookies survive a restart (#29).
        // Mint only when the file is missing or fails validation. Rotation stays explicit.
        let load = Self.loadTokenFile(url: tokenURL)
        switch load {
        case .valid(let existing):
            self.token = existing
        case .missing, .rejected:
            if case .rejected(let reason) = load {
                CPCLog.warning("Write token file rejected (\(reason.rawValue)). Minting a new token. Open a new sign-in URL once.")
            }
            let fresh = Self.randomToken()
            try Self.writeTokenFile(token: fresh, url: tokenURL)
            self.token = fresh
        }
        _ = mintSignInCode()
    }

    public static func validateBindHost(_ host: String) throws {
        guard host == "127.0.0.1" else {
            throw DeskServerError.nonLoopbackBind(host)
        }
    }

    public var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return running
    }

    public func start() throws {
        lock.lock()
        if running {
            lock.unlock()
            throw DeskServerError.alreadyRunning
        }
        lock.unlock()

        let fd = socket(AF_INET, dpcSockStream, 0)
        guard fd >= 0 else { throw DeskServerError.listenFailed("socket") }
        if port == 0 {
            var reuse: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout.size(ofValue: reuse)))
        }

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        addr.sin_addr = in_addr(s_addr: bindHost.withCString { inet_addr($0) })

        let bindResult = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                bind(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            let code = errno
            close(fd)
            if port != 0 && code == EADDRINUSE {
                throw DeskServerError.portInUse(port)
            }
            throw DeskServerError.listenFailed("bind")
        }
        guard listen(fd, 16) == 0 else {
            close(fd)
            throw DeskServerError.listenFailed("listen")
        }

        var actual = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &actual) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                getsockname(fd, sockaddrPointer, &len)
            }
        }
        guard nameResult == 0 else {
            close(fd)
            throw DeskServerError.listenFailed("getsockname")
        }
        port = UInt16(bigEndian: actual.sin_port)
        lock.lock()
        listenFD = fd
        running = true
        lock.unlock()

        let server = self
        Thread.detachNewThread {
            server.acceptLoop()
        }
    }

    private func currentListenFD() -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        return listenFD
    }

    public func stop() {
        lock.lock()
        running = false
        let fd = listenFD
        listenFD = -1
        // Wake any worker blocked in read/write without closing their FD (workers own close).
        for clientFD in activeClientFDs {
            _ = shutdown(clientFD, dpcShutRDWR)
        }
        lock.unlock()
        if fd >= 0 {
            _ = shutdown(fd, dpcShutRDWR)
            close(fd)
        }
    }

    public func handleForTests(_ request: HTTPRequest) -> HTTPResponse {
        handle(request)
    }

    public func rotateToken() throws {
        let newToken = Self.randomToken()
        try Self.writeTokenFile(token: newToken, url: tokenFileURL)
        lock.lock()
        token = newToken
        lock.unlock()
        _ = mintSignInCode()
    }

    /// Mint a fresh one-time sign-in code. Does not rotate the write token.
    /// Replaces any unused previous code. Stored in memory only.
    @discardableResult
    public func mintSignInCode(at date: Date? = nil) -> String {
        let hex = Self.randomToken()
        let createdAt = date ?? now()
        lock.lock()
        signInCode = SignInCode(hex: hex, createdAt: createdAt)
        lock.unlock()
        return hex
    }

    public var plainURL: String {
        "http://127.0.0.1:\(port)/"
    }

    public var signInURL: String {
        "http://127.0.0.1:\(port)/?signin=\(currentSignInCode() ?? "")"
    }

    func currentSignInCode() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return signInCode?.hex
    }

    private func currentToken() -> String {
        lock.lock()
        defer { lock.unlock() }
        return token
    }

    /// Consume a presented sign-in code. First use or 10 minutes, whichever comes first.
    func consumeSignInCode(_ presented: String, at date: Date? = nil) -> Bool {
        let instant = date ?? now()
        lock.lock()
        defer { lock.unlock() }
        guard let code = signInCode else { return false }
        if instant.timeIntervalSince(code.createdAt) > Self.signInCodeTTL {
            signInCode = nil
            return false
        }
        guard Self.tokensEqual(presented, code.hex) else { return false }
        signInCode = nil
        return true
    }

    public static func resolvePort(
        configPort: UInt16? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> UInt16 {
        if let raw = environment["DPC_DESK_PORT"] {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let parsed = UInt16(trimmed), parsed > 0 {
                return parsed
            }
            let shown = trimmed.isEmpty ? "(empty)" : trimmed
            let fallback: UInt16
            if let configPort, configPort > 0 {
                fallback = configPort
            } else {
                fallback = defaultPort
            }
            CPCLog.warning("Ignoring invalid DPC_DESK_PORT=\(shown); using \(fallback)")
        }
        if let configPort, configPort > 0 {
            return configPort
        }
        return defaultPort
    }

    public static func tokenCookie(_ token: String) -> String {
        "dpc_token=\(token); Path=/; HttpOnly; SameSite=Strict"
    }

    public static func splitPathAndQuery(_ raw: String) -> (path: String, query: [String: String]) {
        let parts = raw.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let path = String(parts[0])
        var query: [String: String] = [:]
        if parts.count == 2 {
            for pair in parts[1].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let key = String(kv[0]).removingPercentEncoding ?? String(kv[0])
                let value = kv.count > 1 ? (String(kv[1]).removingPercentEncoding ?? String(kv[1])) : ""
                query[key] = value
            }
        }
        return (path, query)
    }

    private func acceptLoop() {
        while isRunning {
            let serverFD = currentListenFD()
            if serverFD < 0 { break }
            var addr = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let client = withUnsafeMutablePointer(to: &addr) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                    accept(serverFD, sockaddrPointer, &len)
                }
            }
            if client < 0 {
                if !isRunning { break }
                continue
            }
            guard isRunning else {
                close(client)
                break
            }
            if connectionSlots.wait(timeout: .now() + .milliseconds(250)) == .timedOut {
                Self.applySocketTimeouts(fd: client, milliseconds: 100)
                writeResponse(fd: client, response: HTTPResponse.text(503, "Service Unavailable", "server busy"))
                _ = shutdown(client, dpcShutWR)
                Self.drainIncoming(fd: client, maxBytes: 8_192)
                close(client)
                continue
            }
            lock.lock()
            guard running else {
                lock.unlock()
                close(client)
                connectionSlots.signal()
                break
            }
            activeClientFDs.insert(client)
            lock.unlock()

            let server = self
            Thread.detachNewThread {
                defer {
                    server.finishClient(fd: client)
                }
                server.serveConnection(fd: client)
            }
        }
    }

    private func finishClient(fd: Int32) {
        lock.lock()
        activeClientFDs.remove(fd)
        lock.unlock()
        close(fd)
        connectionSlots.signal()
    }

    private func serveConnection(fd: Int32) {
        Self.applySocketTimeouts(fd: fd)
        let response: HTTPResponse
        switch readRequest(fd: fd) {
        case .empty:
            return
        case .invalidContentLength:
            response = HTTPResponse.text(400, "Bad Request", "invalid content-length")
        case .truncatedBody:
            response = HTTPResponse.text(400, "Bad Request", "incomplete request body")
        case .unsupportedTransferEncoding:
            response = HTTPResponse.text(501, "Not Implemented", "transfer-encoding not supported")
        case .invalidRequest:
            response = HTTPResponse.text(400, "Bad Request", "bad request")
        case .bytes(let data):
            if let request = Self.parseRequest(data) {
                response = handle(request)
            } else {
                response = HTTPResponse.text(400, "Bad Request", "bad request")
            }
        }
        writeResponse(fd: fd, response: response)
    }

    private func handle(_ request: HTTPRequest) -> HTTPResponse {
        if !Self.hostAllowed(request.headers["host"], port: port) {
            return HTTPResponse.text(403, "Forbidden", "host rejected")
        }

        let method = request.method.uppercased()
        let parsed = Self.splitPathAndQuery(request.path)
        let path = parsed.path
        let query = parsed.query

        if method == "GET" {
            if path == "/" || path == "/index" || path == "/index.html" {
                if query["token"] != nil {
                    return HTTPResponse.text(401, "Unauthorized", "bad token")
                }
                if let presented = query["signin"] {
                    guard consumeSignInCode(presented) else {
                        return HTTPResponse.text(401, "Unauthorized", "bad token")
                    }
                    return HTTPResponse.redirect(location: "/", setCookie: Self.tokenCookie(currentToken()))
                }
                return HTTPResponse.html(htmlProvider())
            }
            if path == "/health" {
                return HTTPResponse.text(200, "OK", "ok")
            }
            if path == "/manifest.webmanifest" {
                let body = Data(DeskAssets.manifestJSON().utf8)
                return HTTPResponse.bytes(body, contentType: "application/manifest+json; charset=utf-8")
            }
            if path == "/icon-180.png", let png = DeskAssets.pngIcon(size: 180) {
                return HTTPResponse.bytes(png, contentType: "image/png")
            }
            if path == "/icon-192.png", let png = DeskAssets.pngIcon(size: 192) {
                return HTTPResponse.bytes(png, contentType: "image/png")
            }
            if path == "/icon-512.png", let png = DeskAssets.pngIcon(size: 512) {
                return HTTPResponse.bytes(png, contentType: "image/png")
            }
            if path == "/icon.svg" {
                return HTTPResponse.bytes(Data(DeskAssets.logoLightSVG.utf8), contentType: "image/svg+xml; charset=utf-8")
            }
            if path == "/favicon.svg" {
                return HTTPResponse.bytes(Data(DeskAssets.faviconSVG.utf8), contentType: "image/svg+xml; charset=utf-8")
            }
        }
        if method == "OPTIONS" {
            return HTTPResponse(
                status: 204,
                reason: "No Content",
                headers: ["Content-Length": "0", "Cache-Control": "no-store"],
                body: Data()
            )
        }

        if method == "POST" {
            if let failure = authorizeWrite(request) {
                return failure
            }
            if path == "/api/cards/move" {
                guard let json = Self.jsonObject(request.body),
                      let id = json["id"],
                      let column = json["column"] else {
                    return HTTPResponse.json(400, "Bad Request", #"{"error":"invalid body"}"#)
                }
                do {
                    // CardStore.moveCard refreshes `updated`. A done card past the archive
                    // window therefore leaves the archive. The card stays in cards.json.
                    try onMove(id, column)
                    return HTTPResponse.json(200, "OK", #"{"ok":true}"#)
                } catch {
                    return HTTPResponse.json(400, "Bad Request", "{\"error\":\(Self.jsonString(error.localizedDescription))}")
                }
            }
            if path == "/api/cards/add" {
                guard let json = Self.jsonObject(request.body),
                      let project = json["project"],
                      let title = json["title"] else {
                    return HTTPResponse.json(400, "Bad Request", #"{"error":"invalid body"}"#)
                }
                do {
                    try onAdd(project, title)
                    return HTTPResponse.json(200, "OK", #"{"ok":true}"#)
                } catch {
                    return HTTPResponse.json(400, "Bad Request", "{\"error\":\(Self.jsonString(error.localizedDescription))}")
                }
            }
        }
        return HTTPResponse.text(404, "Not Found", "not found")
    }

    func authorizeWrite(_ request: HTTPRequest) -> HTTPResponse? {
        let origin = request.headers["origin"]
        if !Self.originAllowed(origin, port: port) {
            return HTTPResponse.text(403, "Forbidden", "origin rejected")
        }
        if !Self.hostAllowed(request.headers["host"], port: port) {
            return HTTPResponse.text(403, "Forbidden", "host rejected")
        }
        switch presentedToken(request) {
        case .missing:
            return HTTPResponse.text(401, "Unauthorized", "missing token")
        case .mismatch:
            return HTTPResponse.text(401, "Unauthorized", "bad token")
        case .match:
            return nil
        }
    }

    /// Header first, then any `dpc_token` cookie (constant-time compare for each), then JSON body.
    func presentedToken(_ request: HTTPRequest) -> PresentedToken {
        let current = currentToken()
        if let header = request.headers["x-dpc-token"], !header.isEmpty {
            return Self.tokensEqual(header, current) ? .match : .mismatch
        }
        if let cookie = request.headers["cookie"] {
            var sawToken = false
            var matched = false
            for part in cookie.split(separator: ";") {
                let item = part.trimmingCharacters(in: .whitespaces)
                guard item.hasPrefix("dpc_token=") else { continue }
                sawToken = true
                let value = String(item.dropFirst("dpc_token=".count))
                if Self.tokensEqual(value, current) {
                    matched = true
                }
            }
            if sawToken {
                return matched ? .match : .mismatch
            }
        }
        if let json = Self.jsonObject(request.body), let token = json["token"], !token.isEmpty {
            return Self.tokensEqual(token, current) ? .match : .mismatch
        }
        return .missing
    }

    public static func originAllowed(_ origin: String?, port: UInt16) -> Bool {
        guard let origin, !origin.isEmpty else { return false }
        let allowed = [
            "http://127.0.0.1:\(port)",
            "http://localhost:\(port)"
        ]
        return allowed.contains(origin)
    }

    public static func hostAllowed(_ host: String?, port: UInt16) -> Bool {
        guard let host else { return false }
        let value = host.lowercased()
        return [
            "127.0.0.1:\(port)",
            "localhost:\(port)"
        ].contains(value)
    }

    public static func tokensEqual(_ left: String, _ right: String) -> Bool {
        let leftBytes = Array(left.utf8)
        let rightBytes = Array(right.utf8)
        guard leftBytes.count == rightBytes.count else { return false }
        var diff: UInt8 = 0
        for index in leftBytes.indices {
            diff |= leftBytes[index] ^ rightBytes[index]
        }
        return diff == 0
    }

    static func randomToken() -> String {
        var rng = SystemRandomNumberGenerator()
        var bytes: [UInt8] = []
        bytes.reserveCapacity(32)
        for _ in 0..<32 {
            bytes.append(UInt8.random(in: 0...255, using: &rng))
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    public enum TokenFileRejection: String, Sendable, Equatable {
        case notRegularFile = "not a regular file"
        case wrongOwner = "not owned by the current user"
        case insecurePermissions = "permissions are not 0600"
        case malformed = "contents are not a 64 character hex token"
        case unreadable = "could not be read"
    }

    public enum TokenFileLoad: Sendable, Equatable {
        case valid(String)
        case missing
        case rejected(TokenFileRejection)
    }

    /// Reason the desk directory is unsafe to hold the token file, or nil when it is fine.
    /// Checks the path itself with lstat, so a symlinked directory is reported.
    public static func deskDirectoryWarning(_ url: URL) -> String? {
        var info = stat()
        let result = url.path.withCString { pointer in
            lstat(pointer, &info)
        }
        guard result == 0 else { return "could not be checked" }
        let mode = UInt32(info.st_mode)
        if mode & 0o170000 == 0o120000 { return "is a symlink" }
        if mode & 0o022 != 0 { return "is writable by group or others" }
        return nil
    }

    /// Read a persisted write token without following symlinks.
    /// Valid means a regular file owned by this user, mode exactly 0600,
    /// and exactly 64 lowercase hex characters (one trailing newline tolerated).
    public static func loadTokenFile(url: URL) -> TokenFileLoad {
        let fd = url.path.withCString { pointer in
            open(pointer, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        }
        if fd < 0 {
            let code = errno
            if code == ENOENT { return .missing }
            if code == ELOOP { return .rejected(.notRegularFile) }
            return .rejected(.unreadable)
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { return .rejected(.unreadable) }
        let mode = UInt32(info.st_mode)
        guard mode & 0o170000 == 0o100000 else { return .rejected(.notRegularFile) }
        guard info.st_uid == getuid() else { return .rejected(.wrongOwner) }
        guard mode & 0o777 == 0o600 else { return .rejected(.insecurePermissions) }
        var buffer = [UInt8](repeating: 0, count: 80)
        let count = buffer.withUnsafeMutableBytes { pointer in
            read(fd, pointer.baseAddress, pointer.count)
        }
        guard count >= 0 else { return .rejected(.unreadable) }
        var bytes = Array(buffer.prefix(count))
        if bytes.last == 0x0A { bytes.removeLast() }
        guard isValidToken(bytes) else { return .rejected(.malformed) }
        return .valid(String(decoding: bytes, as: UTF8.self))
    }

    static func isValidToken(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 64 else { return false }
        return bytes.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    static func writeTokenFile(token: String, url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let tmp = directory.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        let tmpPath = tmp.path
        let fd = tmpPath.withCString { pointer in
            open(pointer, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        }
        guard fd >= 0 else {
            throw DeskServerError.tokenFileFailed
        }
        let bytes = Array(token.utf8)
        let written = bytes.withUnsafeBytes { pointer in
            write(fd, pointer.baseAddress, bytes.count)
        }
        // Flush before rename so a power loss cannot leave an empty token file in place.
        let synced = fsync(fd)
        close(fd)
        guard written == bytes.count, synced == 0 else {
            try? FileManager.default.removeItem(at: tmp)
            throw DeskServerError.tokenFileFailed
        }
        let renamed = tmpPath.withCString { from in
            url.path.withCString { to in
                rename(from, to)
            }
        }
        if renamed != 0 {
            try? FileManager.default.removeItem(at: tmp)
            throw DeskServerError.tokenFileFailed
        }
    }

    enum ReadOutcome: Equatable, Sendable {
        case empty
        case bytes(Data)
        case invalidContentLength
        case truncatedBody
        case unsupportedTransferEncoding
        case invalidRequest
    }

    public static func parseContentLength(fromHeaderText headerText: String) -> ContentLengthParse {
        let lines = headerText.split(separator: "\r\n")
        var found: Int?
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            guard name == "content-length" else { continue }
            if found != nil {
                return .invalid
            }
            let raw = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !raw.isEmpty, let value = Int(raw), value >= 0, value <= maxBodyBytes else {
                return .invalid
            }
            found = value
        }
        guard let value = found else { return .none }
        return .value(value)
    }

    public static func parseTransferEncoding(fromHeaderText headerText: String) -> TransferEncodingParse {
        let lines = headerText.split(separator: "\r\n", omittingEmptySubsequences: false)
        var sawUnsupported = false
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            guard name == "transfer-encoding" else { continue }
            let raw = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !raw.isEmpty else {
                return .invalid
            }
            sawUnsupported = true
        }
        return sawUnsupported ? .unsupported : .none
    }

    static func applySocketTimeouts(fd: Int32) {
        applySocketTimeouts(fd: fd, milliseconds: socketTimeoutSeconds * 1000)
    }

    static func applySocketTimeouts(fd: Int32, milliseconds: Int) {
        var timeout = timeval(tv_sec: milliseconds / 1000, tv_usec: suseconds_t((milliseconds % 1000) * 1000))
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        #if canImport(Darwin)
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        #endif
    }

    private static func drainIncoming(fd: Int32, maxBytes: Int) {
        var buffer = [UInt8](repeating: 0, count: 4096)
        var remaining = maxBytes
        while remaining > 0 {
            let chunk = min(buffer.count, remaining)
            let n = buffer.withUnsafeMutableBytes { pointer in
                read(fd, pointer.baseAddress, chunk)
            }
            if n > 0 {
                remaining -= n
                continue
            }
            if n < 0 && errno == EINTR {
                continue
            }
            break
        }
    }

    static func readRequest(
        readChunk: (UnsafeMutableRawPointer, Int) -> Int,
        lastError: () -> Int32 = { errno }
    ) -> ReadOutcome {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let maxTotal = Self.maxBodyBytes + Self.maxHeaderBytes
        let separator = Data("\r\n\r\n".utf8)
        var headerEnd: Int?
        var expectedBodyLength: Int?

        while data.count < maxTotal {
            let maxRead = min(buffer.count, maxTotal - data.count)
            let n = buffer.withUnsafeMutableBytes { pointer -> Int in
                guard let base = pointer.baseAddress else { return 0 }
                return readChunk(base, maxRead)
            }
            if n < 0 {
                if lastError() == EINTR { continue }
                break
            }
            if n == 0 { break }
            data.append(contentsOf: buffer.prefix(n))

            if headerEnd == nil {
                if let range = data.range(of: separator) {
                    if range.upperBound > Self.maxHeaderBytes {
                        return .invalidRequest
                    }
                    guard let headerText = String(data: data.prefix(range.lowerBound), encoding: .utf8) else {
                        return .invalidContentLength
                    }
                    let te = Self.parseTransferEncoding(fromHeaderText: headerText)
                    let cl = Self.parseContentLength(fromHeaderText: headerText)
                    switch te {
                    case .invalid:
                        return .invalidRequest
                    case .unsupported:
                        return cl == .none ? .unsupportedTransferEncoding : .invalidRequest
                    case .none:
                        break
                    }
                    switch cl {
                    case .invalid:
                        return .invalidContentLength
                    case .none:
                        return .bytes(Data(data.prefix(range.upperBound)))
                    case .value(let length):
                        headerEnd = range.upperBound
                        expectedBodyLength = length
                        if data.count - range.upperBound >= length {
                            return .bytes(Data(data.prefix(range.upperBound + length)))
                        }
                    }
                } else if data.count >= Self.maxHeaderBytes {
                    return .invalidRequest
                }
            } else if let end = headerEnd, let length = expectedBodyLength, data.count - end >= length {
                return .bytes(Data(data.prefix(end + length)))
            }
        }

        if data.isEmpty {
            return .empty
        }
        if let end = headerEnd, let length = expectedBodyLength {
            if data.count - end >= length {
                return .bytes(Data(data.prefix(end + length)))
            }
            return .truncatedBody
        }
        return .invalidRequest
    }

    private func readRequest(fd: Int32) -> ReadOutcome {
        Self.readRequest(readChunk: { ptr, count in
            read(fd, ptr, count)
        })
    }

    @discardableResult
    static func writeAll(
        _ data: Data,
        writeChunk: (UnsafeRawPointer, Int) -> Int,
        lastError: () -> Int32 = { errno }
    ) -> Bool {
        guard !data.isEmpty else { return true }
        return data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return true }
            var totalWritten = 0
            while totalWritten < rawBuffer.count {
                let remaining = rawBuffer.count - totalWritten
                let written = writeChunk(base.advanced(by: totalWritten), remaining)
                if written > 0 {
                    totalWritten += written
                    continue
                }
                if written < 0 && lastError() == EINTR {
                    continue
                }
                return false
            }
            return true
        }
    }

    @discardableResult
    static func writeAll(fd: Int32, data: Data) -> Bool {
        writeAll(data, writeChunk: { ptr, count in
            #if canImport(Glibc)
            return send(fd, ptr, count, Int32(MSG_NOSIGNAL))
            #else
            return write(fd, ptr, count)
            #endif
        })
    }

    private func writeResponse(fd: Int32, response: HTTPResponse) {
        var header = "HTTP/1.1 \(response.status) \(response.reason)\r\n"
        var hasConnection = false
        for (key, value) in response.headers {
            if key.lowercased() == "connection" { hasConnection = true }
            header += "\(key): \(value)\r\n"
        }
        if !hasConnection {
            header += "Connection: close\r\n"
        }
        header += "\r\n"
        var payload = Data(header.utf8)
        payload.append(response.body)
        _ = Self.writeAll(fd: fd, data: payload)
    }

    static func parseRequest(_ data: Data) -> HTTPRequest? {
        guard let range = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        guard let headerText = String(data: data.prefix(range.lowerBound), encoding: .utf8) else { return nil }
        let lines = headerText.split(separator: "\r\n", omittingEmptySubsequences: false)
        guard let start = lines.first else { return nil }
        let parts = start.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }
        let body = data.suffix(from: range.upperBound)
        return HTTPRequest(
            method: String(parts[0]),
            path: String(parts[1]),
            headers: headers,
            body: Data(body)
        )
    }

    static func jsonObject(_ data: Data) -> [String: String]? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        var out: [String: String] = [:]
        for (key, value) in object {
            if let string = value as? String {
                out[key] = string
            } else if let number = value as? NSNumber {
                out[key] = number.stringValue
            }
        }
        return out
    }

    static func jsonString(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]),
              let text = String(data: data, encoding: .utf8) else {
            return "\"\""
        }
        return text
    }
}

#if canImport(Glibc)
private let dpcSockStream = Int32(SOCK_STREAM.rawValue)
private let dpcShutRDWR = Int32(SHUT_RDWR)
private let dpcShutWR = Int32(SHUT_WR)
#else
private let dpcSockStream = SOCK_STREAM
private let dpcShutRDWR = SHUT_RDWR
private let dpcShutWR = SHUT_WR
#endif
