import Foundation

/// Colors as the CLI and setup files write them: a hex (`#AF52DE`, `af52de`) or one of the
/// macOS system color names.
public enum ColorSpec {
    public static let names: [String: String] = [
        "red": "#FF3B30",
        "orange": "#FF9500",
        "yellow": "#FFCC00",
        "green": "#34C759",
        "mint": "#00C7BE",
        "teal": "#30B0C7",
        "cyan": "#32ADE6",
        "blue": "#007AFF",
        "indigo": "#5856D6",
        "purple": "#AF52DE",
        "pink": "#FF2D55",
        "brown": "#A2845E",
        "gray": "#8E8E93",
        "grey": "#8E8E93",
        "black": "#000000",
        "white": "#FFFFFF",
    ]

    /// `#RRGGBB` in upper case, or nil when `value` is neither a hex nor a known name.
    public static func hex(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let named = names[trimmed] { return named }
        var digits = Substring(trimmed)
        if digits.hasPrefix("#") { digits = digits.dropFirst() }
        guard digits.count == 6, digits.allSatisfy(\.isHexDigit) else { return nil }
        return "#" + digits.uppercased()
    }

    static func invalid(_ value: String) -> ControlError {
        ControlError(.invalid, "\"\(value)\" isn't a color. Use a hex like #AF52DE or a name: \(names.keys.filter { $0 != "grey" }.sorted().joined(separator: ", ")).")
    }

    /// The badge pill color: a color, or `none` for no pill.
    public static func badgeColor(_ value: String) throws -> String? {
        if isClearWord(value) { return nil }
        guard let hex = hex(value) else { throw invalid(value) }
        return hex
    }

    /// An addition or removal color: a color, or `system` for the adaptive default.
    public static func diffColor(_ value: String, systemDefault: String) throws -> String {
        let word = value.trimmingCharacters(in: .whitespaces).lowercased()
        if word == "system" || word == "default" { return systemDefault }
        guard let hex = hex(value) else { throw invalid(value) }
        return hex
    }

    static func isClearWord(_ value: String) -> Bool {
        ["none", "automatic", "auto", ""].contains(value.trimmingCharacters(in: .whitespaces).lowercased())
    }
}

/// The badge label: up to two characters, where one emoji counts as one, matching the field
/// in the app.
public enum LabelSpec {
    /// The label text, nil to clear (`none` or empty).
    public static func text(_ value: String) throws -> String? {
        let trimmed = try TextSpec.plain(value, what: "A label").trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty || trimmed.lowercased() == "none" { return nil }
        guard trimmed.count <= 2 else {
            throw ControlError(.invalid, "A label is one or two characters, or one emoji; \"\(trimmed)\" is \(trimmed.count).")
        }
        return trimmed
    }

    public static func position(_ value: String) throws -> BadgeLabelPosition {
        let word = value.trimmingCharacters(in: .whitespaces).lowercased()
        switch word {
        case "leading", "before", "left": return .leading
        case "trailing", "after", "right": return .trailing
        default:
            if let position = BadgeLabelPosition(rawValue: word) { return position }
            throw ControlError(.invalid, "Label position is leading or trailing (above and below show in the Classic interface only).")
        }
    }

    /// Apply a label change to an existing label: new text keeps the old position, a new
    /// position needs text.
    public static func apply(text: String?, position: String?, to current: BadgeLabel?) throws -> BadgeLabel? {
        var label = current
        if let text {
            if let newText = try Self.text(text) {
                label = BadgeLabel(text: newText, position: label?.position ?? .leading)
            } else {
                label = nil
            }
        }
        if let position {
            let parsed = try Self.position(position)
            guard label != nil else {
                throw ControlError(.invalid, "Set a label before its position.")
            }
            label?.position = parsed
        }
        return label
    }
}

/// How the CLI writes a repository's editor.
public enum EditorSpec {
    public static func string(for editor: EditorPreference) -> String {
        switch editor {
        case .systemDefault: "default"
        case .appBundleIdentifier(let id): "app:\(id)"
        case .command(let command): "command:\(command)"
        }
    }

    public static func parse(_ value: String) throws -> EditorPreference {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        if trimmed.lowercased() == "default" || trimmed.lowercased() == "system" {
            return .systemDefault
        }
        if trimmed.hasPrefix("app:") {
            let id = String(trimmed.dropFirst(4)).trimmingCharacters(in: .whitespaces)
            guard !id.isEmpty else { throw ControlError(.invalid, "app: needs a bundle id, like app:com.microsoft.VSCode.") }
            return .appBundleIdentifier(try TextSpec.plain(id, what: "A bundle id"))
        }
        if trimmed.hasPrefix("command:") {
            let command = String(trimmed.dropFirst(8)).trimmingCharacters(in: .whitespaces)
            guard !command.isEmpty else { throw ControlError(.invalid, "command: needs a shell command, like command:code {path}.") }
            return .command(try TextSpec.plain(command, what: "An editor command"))
        }
        throw ControlError(.invalid, "Editor is default, app:<bundle id> or command:<shell command> ({path} and {repo} are filled in).")
    }
}

/// Free text from the CLI or a setup file (names, labels, paths, editor commands). Control
/// characters are refused so nothing can rewrite the terminal when a plan or status is shown.
public enum TextSpec {
    static let bidiControls: Set<UInt32> = [0x061C, 0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E, 0x2066, 0x2067, 0x2068, 0x2069]

    public static func plain(_ value: String, what: String) throws -> String {
        let hasControl = value.unicodeScalars.contains { $0.properties.generalCategory == .control || $0 == "\u{2028}" || $0 == "\u{2029}" }
        guard !hasControl else {
            throw ControlError(.invalid, "\(what) can't contain control characters or line breaks.")
        }
        // Bidi overrides and isolates can make a plan line read differently from what applies.
        // The zero-width joiner stays allowed: emoji such as 👩‍💻 need it.
        guard !value.unicodeScalars.contains(where: { bidiControls.contains($0.value) }) else {
            throw ControlError(.invalid, "\(what) can't contain text-direction control characters.")
        }
        return value
    }
}

public enum CommitLimitSpec {
    public static func validate(_ limit: Int) throws -> Int {
        guard RepositoryConfig.recentCommitLimitRange.contains(limit) else {
            throw ControlError(.invalid, "Recent commit limit is \(RepositoryConfig.recentCommitLimitRange.lowerBound)–\(RepositoryConfig.recentCommitLimitRange.upperBound).")
        }
        return limit
    }
}
