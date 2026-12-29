import Foundation
import Testing
@testable import ProjectCoordinator
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

@Suite("DeskServer HTTP hardening (#38, #39)", .serialized)
struct DeskServerHardeningTests {
    @Test("writeAll loops on short writes and retries EINTR")
    func writeAllShortWritesAndEINTR() {
        let payload = Data((0..<4_096).map { UInt8($0 % 251) })
        var received = Data()
        var callCount = 0
        var simulatedError: Int32 = 0

        let ok = DeskServer.writeAll(
            payload,
            writeChunk: { ptr, count in
                callCount += 1
                if callCount % 3 == 1 {
                    simulatedError = EINTR
                    return -1
                }
                let step = min(count, 13)
                received.append(ptr.assumingMemoryBound(to: UInt8.self), count: step)
                return step
            },
            lastError: { simulatedError }
        )

        #expect(ok)
        #expect(received == payload)
        #expect(callCount > 300)
    }

    @Test("writeAll aborts cleanly on EPIPE, EAGAIN, and zero-byte writes")
    func writeAllFatalErrors() {
        let payload = Data("hello world".utf8)
        let cases: [(Int, Int32)] = [
            (-1, EPIPE),
            (-1, EAGAIN),
            (-1, EWOULDBLOCK),
            (0, 0),
        ]

        for (ret, err) in cases {
            var calls = 0
            let ok = DeskServer.writeAll(
                payload,
                writeChunk: { _, _ in
                    calls += 1
                    return ret
                },
                lastError: { err }
            )
            #expect(!ok)
            #expect(calls == 1)
        }
    }

    @Test("serves a large >2.5 MB HTML payload without truncation (#38)")
    func largeHTMLPayloadOverLoopback() throws {
        let desk = try TempDesk.make()
        defer { desk.cleanup() }

        let segment = String(repeating: "<p>desk-row-0123456789abcdef</p>\n", count: 20_000)
        let half = String(repeating: segment, count: 2)
        let largeHTML = "<!DOCTYPE html><html><body>START_MARKER\n"
            + half
            + "\nMIDDLE_MARKER\n"
            + half
            + "\nEND_MARKER</body></html>"
        let expectedBody = Data(largeHTML.utf8)
        #expect(expectedBody.count > 2_500_000)

        let server = try DeskServer(
            knowledgeBasePath: desk.kb.path,
            bindHost: "127.0.0.1",
            port: 0,
            htmlProvider: { largeHTML },
            onMove: { _, _ in },
            onAdd: { _, _ in }
        )
        try server.start()
        defer { server.stop() }
        Thread.sleep(forTimeInterval: 0.05)

        let request = "GET / HTTP/1.1\r\nHost: 127.0.0.1:\(server.port)\r\n\r\n"
        let raw = try sendAndReadAll(port: server.port, payload: Data(request.utf8))
        let split = try #require(raw.range(of: Data("\r\n\r\n".utf8)))
        let headerText = try #require(String(data: raw.prefix(split.lowerBound), encoding: .utf8))
        let body = Data(raw.suffix(from: split.upperBound))

        #expect(headerText.hasPrefix("HTTP/1.1 200 OK\r\n"))
        #expect(headerText.lowercased().contains("content-length: \(expectedBody.count)"))
        #expect(body.count == expectedBody.count)
        #expect(body == expectedBody)
    }

    @Test("idle connection does not stall concurrent health requests (#39)")
    func idleConnectionDoesNotBlockHealth() throws {
        let desk = try TempDesk.make()
        defer { desk.cleanup() }
        let server = try DeskServer(
            knowledgeBasePath: desk.kb.path,
            bindHost: "127.0.0.1",
            port: 0,
            htmlProvider: { "<html></html>" },
            onMove: { _, _ in },
            onAdd: { _, _ in }
        )
        try server.start()
        defer { server.stop() }
        Thread.sleep(forTimeInterval: 0.05)

        let idleFD = try connectLoopback(port: server.port)
        defer { close(idleFD) }
        Thread.sleep(forTimeInterval: 0.05)

        let start = Date()
        let response = try sendAndReadAll(
            port: server.port,
            payload: Data("GET /health HTTP/1.1\r\nHost: 127.0.0.1:\(server.port)\r\n\r\n".utf8)
        )
        let elapsed = Date().timeIntervalSince(start)
        let text = String(data: response, encoding: .utf8) ?? ""

        #expect(text.hasPrefix("HTTP/1.1 200 OK\r\n"))
        #expect(text.hasSuffix("\r\n\r\nok"))
        #expect(elapsed < 1.5)
    }

    @Test("concurrency bound returns 503 when saturated and recovers when a slot frees (#39)")
    func concurrencyBoundReturns503AndRecovers() throws {
        let desk = try TempDesk.make()
        defer { desk.cleanup() }
        let server = try DeskServer(
            knowledgeBasePath: desk.kb.path,
            bindHost: "127.0.0.1",
            port: 0,
            htmlProvider: { "<html></html>" },
            onMove: { _, _ in },
            onAdd: { _, _ in },
            maxConcurrentConnections: 2
        )
        try server.start()
        defer { server.stop() }
        Thread.sleep(forTimeInterval: 0.05)

        let idle1 = try connectLoopback(port: server.port)
        var idle1Open = true
        defer { if idle1Open { close(idle1) } }
        let idle2 = try connectLoopback(port: server.port)
        defer { close(idle2) }
        Thread.sleep(forTimeInterval: 0.08)

        let busy = try sendAndReadAll(
            port: server.port,
            payload: Data("GET /health HTTP/1.1\r\nHost: 127.0.0.1:\(server.port)\r\n\r\n".utf8)
        )
        let busyText = String(data: busy, encoding: .utf8) ?? ""
        #expect(busyText.hasPrefix("HTTP/1.1 503 Service Unavailable\r\n"))

        close(idle1)
        idle1Open = false
        Thread.sleep(forTimeInterval: 0.08)

        let recovered = try sendAndReadAll(
            port: server.port,
            payload: Data("GET /health HTTP/1.1\r\nHost: 127.0.0.1:\(server.port)\r\n\r\n".utf8)
        )
        let recoveredText = String(data: recovered, encoding: .utf8) ?? ""
        #expect(recoveredText.hasPrefix("HTTP/1.1 200 OK\r\n"))
        #expect(recoveredText.hasSuffix("\r\n\r\nok"))
    }

    @Test("readRequest retries EINTR and validates framing edge cases (#39)")
    func readRequestUnitEdgeCases() {
        // EINTR during headers and body
        let full = "POST /api/cards/move HTTP/1.1\r\nContent-Length: 5\r\n\r\nhello"
        let headerPart = Data("POST /api/cards/move HTTP/1.1\r\nContent-Length: 5\r\n\r\nhe".utf8)
        let tailPart = Data("lloEXTRA".utf8)
        let steps: [(Data?, Int32)] = [
            (nil, EINTR),
            (headerPart, 0),
            (nil, EINTR),
            (tailPart, 0),
        ]
        var idx = 0
        var lastErr: Int32 = 0
        let outcome = DeskServer.readRequest(
            readChunk: { ptr, count in
                guard idx < steps.count else { return 0 }
                let (chunk, err) = steps[idx]
                idx += 1
                if let chunk {
                    let n = min(count, chunk.count)
                    chunk.copyBytes(to: ptr.assumingMemoryBound(to: UInt8.self), count: n)
                    return n
                }
                lastErr = err
                return -1
            },
            lastError: { lastErr }
        )
        #expect(outcome == .bytes(Data(full.utf8)))

        // Truncated body
        let truncated = readSingleShot("POST /api/cards/move HTTP/1.1\r\nContent-Length: 50\r\n\r\n0123456789")
        #expect(truncated == .truncatedBody)

        // Unsupported Transfer-Encoding (case-insensitive)
        let chunked = readSingleShot("POST /api/cards/move HTTP/1.1\r\ntRaNsFeR-eNcOdInG: chunked\r\n\r\n")
        #expect(chunked == .unsupportedTransferEncoding)

        // Conflicting Transfer-Encoding + Content-Length
        let conflict = readSingleShot(
            "POST /api/cards/move HTTP/1.1\r\nTransfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\nhello"
        )
        #expect(conflict == .invalidRequest)

        // Empty Transfer-Encoding header
        let emptyTE = readSingleShot("POST /api/cards/move HTTP/1.1\r\nTransfer-Encoding:   \r\n\r\n")
        #expect(emptyTE == .invalidRequest)

        // Immediate EOF
        let empty = DeskServer.readRequest(readChunk: { _, _ in 0 })
        #expect(empty == .empty)
    }

    @Test("truncated POST body returns 400 and chunked POST returns 501 without invoking handlers (#39)")
    func framingErrorsOverLoopback() throws {
        let desk = try TempDesk.make()
        defer { desk.cleanup() }
        let counter = MoveCallRecorder()
        let server = try DeskServer(
            knowledgeBasePath: desk.kb.path,
            bindHost: "127.0.0.1",
            port: 0,
            htmlProvider: { "<html></html>" },
            onMove: { id, col in counter.record(id, col) },
            onAdd: { _, _ in }
        )
        try server.start()
        defer { server.stop() }
        Thread.sleep(forTimeInterval: 0.05)

        let partial = "POST /api/cards/move HTTP/1.1\r\n"
            + "Host: 127.0.0.1:\(server.port)\r\n"
            + "Origin: http://127.0.0.1:\(server.port)\r\n"
            + "X-DPC-Token: \(server.token)\r\n"
            + "Content-Length: 100\r\n\r\n"
            + "{\"id\":\"c1234"
        let truncatedResp = try sendAndReadAll(
            port: server.port,
            payload: Data(partial.utf8),
            shutdownWrite: true
        )
        let truncatedText = String(data: truncatedResp, encoding: .utf8) ?? ""
        #expect(truncatedText.hasPrefix("HTTP/1.1 400 Bad Request\r\n"))
        #expect(truncatedText.contains("incomplete request body"))
        #expect(counter.calls.isEmpty)

        let chunked = "POST /api/cards/move HTTP/1.1\r\n"
            + "Host: 127.0.0.1:\(server.port)\r\n"
            + "Origin: http://127.0.0.1:\(server.port)\r\n"
            + "X-DPC-Token: \(server.token)\r\n"
            + "Transfer-Encoding: chunked\r\n\r\n"
            + "0\r\n\r\n"
        let chunkedResp = try sendAndReadAll(port: server.port, payload: Data(chunked.utf8))
        let chunkedText = String(data: chunkedResp, encoding: .utf8) ?? ""
        #expect(chunkedText.hasPrefix("HTTP/1.1 501 Not Implemented\r\n"))
        #expect(counter.calls.isEmpty)
    }

    @Test("POST API routes ignore query strings in handleForTests and over loopback (#39)")
    func postRoutesWithQueryStrings() throws {
        let desk = try TempDesk.make()
        defer { desk.cleanup() }
        let moveRecorder = MoveCallRecorder()
        let addRecorder = MoveCallRecorder()
        let server = try DeskServer(
            knowledgeBasePath: desk.kb.path,
            bindHost: "127.0.0.1",
            port: 0,
            htmlProvider: { "<html></html>" },
            onMove: { id, col in moveRecorder.record(id, col) },
            onAdd: { project, title in addRecorder.record(project, title) }
        )
        try server.start()
        defer { server.stop() }
        Thread.sleep(forTimeInterval: 0.05)

        let host = "127.0.0.1:\(server.port)"
        let origin = "http://127.0.0.1:\(server.port)"
        let moveBody = Data(#"{"id":"c111111111111","column":"review"}"#.utf8)
        let addBody = Data(#"{"project":"App","title":"Fix framing"}"#.utf8)

        let moveResp = server.handleForTests(
            HTTPRequest(
                method: "POST",
                path: "/api/cards/move?source=drag&v=1",
                headers: ["host": host, "origin": origin, "x-dpc-token": server.token],
                body: moveBody
            )
        )
        #expect(moveResp.status == 200)

        let addResp = server.handleForTests(
            HTTPRequest(
                method: "POST",
                path: "/api/cards/add?from=board",
                headers: ["host": host, "origin": origin, "x-dpc-token": server.token],
                body: addBody
            )
        )
        #expect(addResp.status == 200)

        let wireMove = "POST /api/cards/move?source=wire HTTP/1.1\r\n"
            + "Host: \(host)\r\n"
            + "Origin: \(origin)\r\n"
            + "X-DPC-Token: \(server.token)\r\n"
            + "Content-Length: \(moveBody.count)\r\n\r\n"
            + String(decoding: moveBody, as: UTF8.self)
        let wireMoveResp = try sendAndReadAll(port: server.port, payload: Data(wireMove.utf8))
        #expect(String(decoding: wireMoveResp, as: UTF8.self).hasPrefix("HTTP/1.1 200 OK\r\n"))

        let wireAdd = "POST /api/cards/add?from=wire HTTP/1.1\r\n"
            + "Host: \(host)\r\n"
            + "Origin: \(origin)\r\n"
            + "X-DPC-Token: \(server.token)\r\n"
            + "Content-Length: \(addBody.count)\r\n\r\n"
            + String(decoding: addBody, as: UTF8.self)
        let wireAddResp = try sendAndReadAll(port: server.port, payload: Data(wireAdd.utf8))
        #expect(String(decoding: wireAddResp, as: UTF8.self).hasPrefix("HTTP/1.1 200 OK\r\n"))

        #expect(moveRecorder.calls.count == 2)
        #expect(moveRecorder.calls[0].0 == "c111111111111")
        #expect(moveRecorder.calls[0].1 == "review")
        #expect(addRecorder.calls.count == 2)
        #expect(addRecorder.calls[0].0 == "App")
        #expect(addRecorder.calls[0].1 == "Fix framing")
    }
}

private func readSingleShot(_ text: String) -> DeskServer.ReadOutcome {
    let data = Data(text.utf8)
    var sent = false
    return DeskServer.readRequest(readChunk: { ptr, count in
        guard !sent else { return 0 }
        sent = true
        let n = min(count, data.count)
        data.copyBytes(to: ptr.assumingMemoryBound(to: UInt8.self), count: n)
        return n
    })
}

private func connectLoopback(port: UInt16) throws -> Int32 {
    let fd = socket(AF_INET, hardeningSockStream, 0)
    guard fd >= 0 else {
        throw CoordinatorError.fileSystemError("socket")
    }
    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = in_port_t(port).bigEndian
    addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let connected = withUnsafePointer(to: &addr) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
            connect(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard connected == 0 else {
        close(fd)
        throw CoordinatorError.fileSystemError("connect")
    }
    return fd
}

private func sendAndReadAll(port: UInt16, payload: Data, shutdownWrite: Bool = false) throws -> Data {
    let fd = try connectLoopback(port: port)
    defer { close(fd) }
    guard DeskServer.writeAll(fd: fd, data: payload) else {
        throw CoordinatorError.fileSystemError("write")
    }
    if shutdownWrite {
        _ = shutdown(fd, hardeningShutWR)
    }
    var buffer = [UInt8](repeating: 0, count: 16_384)
    var data = Data()
    while true {
        let n = buffer.withUnsafeMutableBytes { pointer in
            read(fd, pointer.baseAddress, pointer.count)
        }
        if n < 0 {
            if errno == EINTR { continue }
            throw CoordinatorError.fileSystemError("read errno \(errno)")
        }
        if n == 0 { break }
        data.append(contentsOf: buffer.prefix(n))
    }
    return data
}

private final class MoveCallRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(String, String)] = []

    func record(_ first: String, _ second: String) {
        lock.lock()
        entries.append((first, second))
        lock.unlock()
    }

    var calls: [(String, String)] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }
}

#if canImport(Glibc)
private let hardeningSockStream = Int32(SOCK_STREAM.rawValue)
private let hardeningShutWR = Int32(SHUT_WR)
#else
private let hardeningSockStream = SOCK_STREAM
private let hardeningShutWR = SHUT_WR
#endif
