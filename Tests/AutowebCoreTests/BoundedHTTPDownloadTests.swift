import Darwin
import Foundation
import Testing
import AutowebCore

/// A loopback server that answers one connection with `chunks`, written in order, then closes. A write that fails
/// (the client hung up) ends it early, which is what an over-cap download must cause.
private final class OneShotServer: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32
    private(set) var bytesWritten = 0
    private let done = DispatchSemaphore(value: 0)

    init(chunks: [Data], hold: TimeInterval = 0) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure("socket failed") }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
        guard bound, listen(fd, 1) == 0 else { throw Failure("bind failed") }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        self.fd = fd
        port = UInt16(bigEndian: addr.sin_port)
        Thread.detachNewThread { [self] in
            let client = accept(fd, nil, nil)
            defer { close(client); done.signal() }
            guard client >= 0 else { return }
            var nosigpipe: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, socklen_t(MemoryLayout<Int32>.size))
            // The request: read until the blank line that ends its headers.
            var request = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while request.range(of: Data("\r\n\r\n".utf8)) == nil {
                let n = read(client, &buffer, buffer.count)
                if n <= 0 { return }
                request.append(buffer, count: n)
            }
            for chunk in chunks {
                let ok = chunk.withUnsafeBytes { raw -> Bool in
                    var offset = 0
                    while offset < raw.count {
                        let n = write(client, raw.baseAddress! + offset, raw.count - offset)
                        if n <= 0 { return false }
                        offset += n
                    }
                    return true
                }
                if !ok { return }
                bytesWritten += chunk.count
                usleep(2_000)
            }
            // A body cut short reaches URLSession as a lost connection, which could hide the check under test.
            if hold > 0 { Thread.sleep(forTimeInterval: hold) }
        }
    }

    var url: URL { URL(string: "http://127.0.0.1:\(port)/list.txt")! }

    func finish() {
        _ = done.wait(timeout: .now() + 10)
        close(fd)
    }
}

private func head(_ status: String, _ headers: [String]) -> Data {
    Data((["HTTP/1.1 \(status)"] + headers + ["Connection: close", "", ""]).joined(separator: "\r\n").utf8)
}

private func chunked(_ body: Data) -> Data {
    var out = Data(String(body.count, radix: 16).utf8)
    out.append(Data("\r\n".utf8))
    out.append(body)
    out.append(Data("\r\n".utf8))
    return out
}

private func failureText(_ body: () async throws -> Data) async -> String? {
    do {
        _ = try await body()
        return nil
    } catch let failure as Failure {
        return failure.description
    } catch {
        return "\(type(of: error)): \(error)"
    }
}

@Test func boundedDownloadReturnsTheBody() async throws {
    let body = Data("[Adblock Plus 2.0]\n||ads.example^\n".utf8)
    let server = try OneShotServer(chunks: [head("200 OK", ["Content-Length: \(body.count)"]), body])
    defer { server.finish() }
    let data = try await BoundedHTTPDownload.fetch(request: URLRequest(url: server.url), maxBytes: 1024)
    #expect(data == body)
}

@Test func boundedDownloadRejectsANon200Status() async throws {
    let body = Data("not here".utf8)
    let server = try OneShotServer(chunks: [head("404 Not Found", ["Content-Length: \(body.count)"]), body])
    defer { server.finish() }
    let message = await failureText { try await BoundedHTTPDownload.fetch(request: URLRequest(url: server.url), maxBytes: 1024) }
    #expect(message == "HTTP 404")
}

@Test func boundedDownloadRejectsAContentLengthOverTheCap() async throws {
    // The header alone decides: the server never sends the 4 MB it announces.
    let server = try OneShotServer(chunks: [head("200 OK", ["Content-Length: \(4 << 20)"]), Data(count: 1024)], hold: 2)
    defer { server.finish() }
    let message = await failureText { try await BoundedHTTPDownload.fetch(request: URLRequest(url: server.url), maxBytes: 2 << 20) }
    #expect(message == "the list is larger than 2 MB")
}

@Test func boundedDownloadStopsAChunkedBodyAtTheCap() async throws {
    // No Content-Length: the cap must trip while the body streams, long before the server runs out of chunks.
    let piece = chunked(Data(repeating: UInt8(ascii: "a"), count: 16 << 10))
    let chunks = [head("200 OK", ["Transfer-Encoding: chunked"])] + Array(repeating: piece, count: 2048)
    let server = try OneShotServer(chunks: chunks)
    let message = await failureText { try await BoundedHTTPDownload.fetch(request: URLRequest(url: server.url), maxBytes: 64 << 10) }
    server.finish()
    #expect(message == "the response is larger than \(64 << 10) bytes")
    // 2048 chunks of 16 KB is 32 MB; the client hung up after a small part of it.
    #expect(server.bytesWritten < 16 << 20)
}

@Test func boundedDownloadHonorsTaskCancellation() async throws {
    let piece = chunked(Data(repeating: UInt8(ascii: "b"), count: 1024))
    let server = try OneShotServer(chunks: [head("200 OK", ["Transfer-Encoding: chunked"])] + Array(repeating: piece, count: 5000))
    let task = Task { try await BoundedHTTPDownload.fetch(request: URLRequest(url: server.url), maxBytes: 64 << 20) }
    try await Task.sleep(for: .milliseconds(100))
    task.cancel()
    let result = await task.result
    server.finish()
    guard case .failure(let error) = result else {
        Issue.record("a cancelled download returned data")
        return
    }
    #expect(error is CancellationError)
}
