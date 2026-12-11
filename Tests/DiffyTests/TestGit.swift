import Foundation
import XCTest

/// Temporary git repositories for tests that need real ones.
enum TestGit {
    static func temporaryDirectory(_ testCase: XCTestCase) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiffyTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        testCase.addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    /// A repository with one commit of `tracked.txt`.
    @discardableResult
    static func makeRepository(at url: URL) throws -> URL {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try run(["init", "-q", "-b", "main"], in: url)
        try run(["config", "user.email", "diffy@example.com"], in: url)
        try run(["config", "user.name", "Diffy Tests"], in: url)
        try "one\n".write(to: url.appendingPathComponent("tracked.txt"), atomically: true, encoding: .utf8)
        try run(["add", "tracked.txt"], in: url)
        try run(["commit", "-q", "-m", "initial"], in: url)
        return url
    }

    static func run(_ arguments: [String], in directory: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.currentDirectoryURL = directory
        let errorPipe = Pipe()
        process.standardOutput = Pipe()
        process.standardError = errorPipe
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            let error = String(data: errorPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw NSError(domain: "TestGit", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "git \(arguments.joined(separator: " ")): \(error)"])
        }
    }
}
