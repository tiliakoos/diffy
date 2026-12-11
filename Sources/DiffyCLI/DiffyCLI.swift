import DiffyCore
import Foundation

@main
enum DiffyCLI {
    static func main() {
        exit(run(Array(CommandLine.arguments.dropFirst())))
    }

    enum ExitCode {
        static let ok: Int32 = 0
        /// Diffy understood the request and refused it.
        static let refused: Int32 = 1
        static let usage: Int32 = 2
        static let unreachable: Int32 = 3
    }

    static func run(_ arguments: [String], connection: AppConnection? = nil, output: (String) -> Void = { print($0) }, errorOutput: (String) -> Void = printError) -> Int32 {
        let cwd = FileManager.default.currentDirectoryPath
        let parser = CommandLineParser(cwd: cwd, currentRepository: WorkingTreeRoot.containing(cwd))
        let wantsJSON = arguments.contains("--json")

        let parsed: ParsedCommandLine
        do {
            parsed = try parser.parse(arguments)
        } catch let error as UsageError {
            if wantsJSON {
                output(OutputFormatter.errorJSON(code: "usage", message: error.message))
            } else {
                var text = "diffy: " + error.message
                if let usage = error.topic.flatMap(HelpCatalog.usage(for:)) { text += "\n" + usage }
                text += "\nRun `diffy help` for every command."
                errorOutput(text)
            }
            return ExitCode.usage
        } catch {
            errorOutput("diffy: \(error.localizedDescription)")
            return ExitCode.usage
        }

        var connection = connection ?? AppConnection()
        connection.mayLaunch = connection.mayLaunch && !parsed.noLaunch

        func fail(_ code: String, _ message: String, exit: Int32) -> Int32 {
            if parsed.json {
                output(OutputFormatter.errorJSON(code: code, message: message))
            } else {
                errorOutput("diffy: " + message)
            }
            return exit
        }

        enum Outcome {
            case success(ControlResult)
            case failure(Int32)
        }

        func send(_ command: ControlCommand) -> Outcome {
            do {
                let response = try connection.send(command)
                if let error = response.error {
                    return .failure(fail(error.code.rawValue, error.message, exit: ExitCode.refused))
                }
                guard let result = response.result else {
                    return .failure(fail("failed", "Diffy sent an empty answer.", exit: ExitCode.refused))
                }
                return .success(result)
            } catch let error as ConnectionError {
                return .failure(fail("unreachable", error.message, exit: ExitCode.unreachable))
            } catch {
                return .failure(fail("unreachable", error.localizedDescription, exit: ExitCode.unreachable))
            }
        }

        func show(_ result: ControlResult) -> Int32 {
            output(parsed.json ? OutputFormatter.json(for: result) : OutputFormatter.text(for: result))
            return ExitCode.ok
        }

        switch parsed.invocation {
        case .help(let topic):
            if parsed.json {
                var document = HelpCatalog.document
                if let topic { document.commands = HelpCatalog.matching(topic) }
                output(OutputFormatter.json(document))
            } else {
                output(HelpCatalog.text(topic: topic))
            }
            return ExitCode.ok

        case .version:
            let version = AppConnection.bundledVersion() ?? "dev"
            if parsed.json {
                output(OutputFormatter.json(["version": version, "protocol": String(ControlProtocol.version)]))
            } else {
                output("diffy \(version) (protocol \(ControlProtocol.version))")
            }
            return ExitCode.ok

        case .request(let command):
            switch send(command) {
            case .success(let result): return show(result)
            case .failure(let code): return code
            }

        case .export(let path):
            let result: ControlResult
            switch send(.exportSetup) {
            case .success(let value): result = value
            case .failure(let code): return code
            }
            let text = OutputFormatter.json(for: result)
            guard let path else {
                output(text)
                return ExitCode.ok
            }
            do {
                try Data((text + "\n").utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
            } catch {
                return fail("failed", "Couldn't write \(path): \(error.localizedDescription)", exit: ExitCode.refused)
            }
            if parsed.json {
                output(OutputFormatter.json(["written": path]))
            } else {
                output("Wrote the setup to \(path).")
            }
            return ExitCode.ok

        case .apply(let source, let dryRun, let prune):
            let data: Data
            do {
                data = source == "-"
                    ? FileHandle.standardInput.readDataToEndOfFile()
                    : try Data(contentsOf: URL(fileURLWithPath: source))
            } catch {
                return fail("usage", "Couldn't read \(source): \(error.localizedDescription)", exit: ExitCode.usage)
            }
            let document: SetupDocument
            do {
                document = try ControlCoding.decoder().decode(SetupDocument.self, from: data)
            } catch {
                return fail("usage", "\(source == "-" ? "The setup" : source) isn't a valid setup file: \(describe(error)). `diffy help apply` shows the format.", exit: ExitCode.usage)
            }
            switch send(.applySetup(document, dryRun: dryRun, prune: prune)) {
            case .success(let result): return show(result)
            case .failure(let code): return code
            }
        }
    }

    static func printError(_ text: String) {
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }

    static func describe(_ error: Error) -> String {
        guard let decoding = error as? DecodingError else { return error.localizedDescription }
        func path(_ context: DecodingError.Context) -> String {
            let parts = context.codingPath.map { key in key.intValue.map { "[\($0)]" } ?? "." + key.stringValue }
            let joined = parts.joined()
            return joined.isEmpty ? "the top level" : String(joined.drop(while: { $0 == "." }))
        }
        switch decoding {
        case .keyNotFound(let key, let context):
            return "\"\(key.stringValue)\" is missing at \(path(context))"
        case .typeMismatch(_, let context), .valueNotFound(_, let context):
            return "\(context.debugDescription) at \(path(context))"
        case .dataCorrupted(let context):
            return context.codingPath.isEmpty ? "it isn't valid JSON" : "\(context.debugDescription) at \(path(context))"
        @unknown default:
            return error.localizedDescription
        }
    }
}
