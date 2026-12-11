import Foundation
import XCTest
@testable import DiffyCore

final class ControlSocketTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        // Short base path: sun_path holds 103 bytes.
        directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("dfy-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func echoServer(at path: String) -> ControlServer {
        ControlServer(socketPath: path) { request in
            var reply = Data("echo:".utf8)
            reply.append(request)
            return reply
        }
    }

    func testRoundTripAndSocketIsPrivate() throws {
        let path = directory.appendingPathComponent("a.sock").path
        let server = echoServer(at: path)
        try server.start()
        defer { server.stop() }

        let reply = try ControlClient.send(Data("hello".utf8), socketPath: path, timeout: 5)
        XCTAssertEqual(String(decoding: reply, as: UTF8.self), "echo:hello")

        let permissions = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o600)
    }

    func testLargeRequestAndConcurrentClients() throws {
        let path = directory.appendingPathComponent("b.sock").path
        let server = echoServer(at: path)
        try server.start()
        defer { server.stop() }

        let big = Data(repeating: 0x61, count: 600_000)
        let reply = try ControlClient.send(big, socketPath: path, timeout: 5)
        XCTAssertEqual(reply.count, big.count + 5)

        let failures = LockedCounter()
        DispatchQueue.concurrentPerform(iterations: 24) { index in
            let message = "client-\(index)"
            let reply = try? ControlClient.send(Data(message.utf8), socketPath: path, timeout: 10)
            if reply.map({ String(decoding: $0, as: UTF8.self) }) != "echo:\(message)" {
                failures.increment()
            }
        }
        XCTAssertEqual(failures.value, 0)
    }

    func testNoServerAndStaleSocketFile() throws {
        let path = directory.appendingPathComponent("c.sock").path
        XCTAssertThrowsError(try ControlClient.send(Data("x".utf8), socketPath: path, timeout: 1)) { error in
            XCTAssertEqual(error as? ControlTransportError, .noServer)
        }

        // A socket left behind by a crashed app: bound once, never listened on again.
        let first = echoServer(at: path)
        try first.start()
        first.stop()
        FileManager.default.createFile(atPath: path, contents: Data())
        XCTAssertFalse(ControlClient.isServing(socketPath: path))

        let second = echoServer(at: path)
        try second.start()
        defer { second.stop() }
        XCTAssertTrue(ControlClient.isServing(socketPath: path))
    }

    func testSecondServerDoesNotStealALiveSocket() throws {
        let path = directory.appendingPathComponent("d.sock").path
        let first = echoServer(at: path)
        try first.start()
        defer { first.stop() }

        let second = echoServer(at: path)
        XCTAssertThrowsError(try second.start()) { error in
            XCTAssertEqual(error as? ControlTransportError, .alreadyServing(path))
        }
        XCTAssertEqual(String(decoding: try ControlClient.send(Data("y".utf8), socketPath: path, timeout: 5), as: UTF8.self), "echo:y")
    }

    func testStopRemovesTheSocketFile() throws {
        let path = directory.appendingPathComponent("e.sock").path
        let server = echoServer(at: path)
        try server.start()
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        server.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }

    func testPathTooLongIsReported() {
        let path = "/" + String(repeating: "x", count: 120) + ".sock"
        XCTAssertThrowsError(try echoServer(at: path).start()) { error in
            XCTAssertEqual(error as? ControlTransportError, .pathTooLong(path))
        }
        XCTAssertThrowsError(try ControlClient.send(Data(), socketPath: path)) { error in
            XCTAssertEqual(error as? ControlTransportError, .pathTooLong(path))
        }
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}
