import DiffyCore
import Foundation

/// Why `diffy` couldn't get an answer from the app.
struct ConnectionError: Error {
    var message: String
}

/// Talks to the running app, starting it first when it isn't running.
struct AppConnection {
    var socketPath = ControlProtocol.socketPath()
    var mayLaunch = true
    var launchWait: TimeInterval = 15
    var log: (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }

    func send(_ command: ControlCommand) throws -> ControlResponse {
        let request = try ControlCoding.encoder().encode(ControlRequest(command: command))
        let reply: Data
        do {
            reply = try ControlClient.send(request, socketPath: socketPath)
        } catch ControlTransportError.noServer {
            try launchApp()
            do {
                reply = try ControlClient.send(request, socketPath: socketPath)
            } catch {
                throw ConnectionError(message: describe(error))
            }
        } catch {
            throw ConnectionError(message: describe(error))
        }
        do {
            return try ControlCoding.decoder().decode(ControlResponse.self, from: reply)
        } catch {
            throw ConnectionError(message: "Diffy's answer couldn't be read. The diffy command and the app may be from different versions; quit Diffy and open it again.")
        }
    }

    private func launchApp() throws {
        guard mayLaunch, !ControlProtocol.hasOverride() else {
            throw ConnectionError(message: "Diffy isn't running" + (ControlProtocol.hasOverride() ? " on \(socketPath)." : ". Open it, or run diffy without --no-launch."))
        }
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        if let app = Self.enclosingApp() {
            open.arguments = ["-g", "-a", app.path]
        } else {
            open.arguments = ["-g", "-b", "com.nickt.diffy"]
        }
        open.standardOutput = FileHandle.nullDevice
        open.standardError = FileHandle.nullDevice
        log("Starting Diffy…")
        do {
            try open.run()
            open.waitUntilExit()
        } catch {
            throw ConnectionError(message: "Couldn't start Diffy: \(error.localizedDescription)")
        }
        guard open.terminationStatus == 0 else {
            throw ConnectionError(message: "Couldn't start Diffy. Is it installed (brew install --cask tiliakoos/diffy/diffy)?")
        }

        let deadline = Date().addingTimeInterval(launchWait)
        while Date() < deadline {
            if ControlClient.isServing(socketPath: socketPath) { return }
            Thread.sleep(forTimeInterval: 0.2)
        }
        throw ConnectionError(message: "Diffy is running but doesn't answer. If it was open before the CLI was installed (0.14 or older), quit Diffy and open it again.")
    }

    private func describe(_ error: Error) -> String {
        switch error as? ControlTransportError {
        case .noServer?: "Diffy isn't running."
        case .timedOut?: "Diffy didn't answer in time."
        default: error.localizedDescription
        }
    }

    /// `Diffy.app` when this binary lives in its `Contents/Helpers`, through any symlinks (the
    /// Homebrew link in /opt/homebrew/bin, for one).
    static func enclosingApp(executable: URL? = Bundle.main.executableURL) -> URL? {
        guard let executable = executable?.resolvingSymlinksInPath() else { return nil }
        let helpers = executable.deletingLastPathComponent()
        let contents = helpers.deletingLastPathComponent()
        let app = contents.deletingLastPathComponent()
        guard helpers.lastPathComponent == "Helpers", contents.lastPathComponent == "Contents", app.pathExtension == "app" else {
            return nil
        }
        return app
    }

    /// The version of the app this binary ships in, or nil for a bare build.
    static func bundledVersion() -> String? {
        guard let app = enclosingApp(),
              let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        else { return nil }
        return info["CFBundleShortVersionString"] as? String
    }
}
