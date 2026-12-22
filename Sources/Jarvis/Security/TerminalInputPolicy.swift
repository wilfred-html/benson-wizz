import Foundation

/// What typing into a terminal does, by the program in front (pure, testable).
///
/// In a shell, typed text is a command line, so characters that chain, redirect or substitute commands need a
/// confirmation. Sentence punctuation ("?", "!", ".", ",") does not: "How long will this take?" typed into a
/// shell runs nothing harmful. When an AI agent (Claude Code, Gemini CLI, Codex, aider) or a language prompt
/// runs in the terminal, typed text is input for that program, not a shell command. Terminal window titles
/// usually name the active process: Terminal shows the folder, the process and the window size, separated by
/// long dashes.
public enum TerminalInputPolicy {
    public enum Program: Equatable, Sendable {
        /// zsh, bash, fish and other shells: typed text is a command line.
        case shell
        /// An AI agent or chat running in the terminal: typed text is a prompt for it.
        case assistant(String)
        /// A language or database prompt (python, node, psql): typed text is code for it.
        case interpreter(String)
        /// The title does not say. Treated like a shell.
        case unknown

        public var isAssistant: Bool {
            if case .assistant = self { return true }
            return false
        }
    }

    static let shells: Set<String> = [
        "zsh", "bash", "sh", "fish", "dash", "ksh", "tcsh", "csh", "nu", "nushell", "pwsh", "powershell", "login",
        "tmux", "screen", "ssh", "mosh", "sudo", "su"
    ]

    static let assistants: Set<String> = [
        "claude", "gemini", "codex", "aider", "opencode", "amp", "goose", "cursor-agent", "copilot", "ollama", "llm",
        "chatgpt", "qwen", "kimi", "grok", "crush", "droid", "cline", "plandex", "mods"
    ]

    static let interpreters: Set<String> = [
        "python", "python3", "ipython", "node", "deno", "bun", "ruby", "irb", "pry", "psql", "mysql", "sqlite3",
        "redis-cli", "mongosh", "mongo", "lua", "julia", "ghci", "swift", "scala", "php", "perl", "iex", "erl",
        "clojure", "duckdb"
    ]

    private static func isSizeToken(_ s: String) -> Bool {
        let parts = s.split { $0 == "×" || $0 == "x" }
        return parts.count == 2 && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
    }

    /// Program names a title segment holds: "-zsh" is zsh, "/usr/bin/python3.12" is python3.
    private static func names(in segment: String) -> [String] {
        segment.split { $0.isWhitespace || "()[]:,;|\u{2726}\u{2733}*".contains($0) }.map { raw -> String in
            var token = String(raw).lowercased()
            while token.hasPrefix("-") { token.removeFirst() }
            if let slash = token.lastIndex(of: "/") { token = String(token[token.index(after: slash)...]) }
            return token
        }.filter { !$0.isEmpty }
    }

    private static func kind(of name: String) -> Program? {
        let base = String(name.prefix { $0 != "." })
        let unversioned = String(base.reversed().drop { $0.isNumber }.reversed())
        for candidate in [name, base, unversioned] where !candidate.isEmpty {
            if assistants.contains(candidate) { return .assistant(candidate) }
            if interpreters.contains(candidate) { return .interpreter(candidate) }
            if shells.contains(candidate) { return .shell }
        }
        return nil
    }

    /// The program in front, read from the terminal's window title.
    public static func foregroundProgram(windowTitle: String) -> Program {
        let title = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return .unknown }
        let segments = title
            .components(separatedBy: CharacterSet(charactersIn: "\u{2014}\u{2013}"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        // Terminal: folder, process, size. The segment before the size is the process and decides.
        if segments.count >= 2, let last = segments.last, isSizeToken(last) {
            for name in names(in: segments[segments.count - 2]) {
                if let program = kind(of: name) { return program }
            }
        }
        // Elsewhere ("1. claude (node)", "Gemini CLI"), an assistant named anywhere wins, then a language prompt.
        let all = segments.flatMap { names(in: $0) }
        var found: [Program] = []
        for name in all {
            if let program = kind(of: name) { found.append(program) }
        }
        if let assistant = found.first(where: { if case .assistant = $0 { return true } else { return false } }) {
            return assistant
        }
        if let interpreter = found.first(where: { if case .interpreter = $0 { return true } else { return false } }) {
            return interpreter
        }
        return found.contains(.shell) ? .shell : .unknown
    }

    /// True when shell text chains, redirects or substitutes commands, ends a line, expands history ("!!",
    /// "!rm") or uses a glob wildcard ("*", "file?.txt"): ; | & > < ` $( ${ and newlines. Sentence punctuation is
    /// not among them: a question mark or exclamation mark that ends a word ("how long will this take?").
    public static func hasShellControl(_ text: String) -> Bool {
        let chars = Array(text)
        let endsWord: (Character?) -> Bool = { next in
            guard let next else { return true }
            return next.isWhitespace || "!?\"')".contains(next)
        }
        for (i, c) in chars.enumerated() {
            let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil
            switch c {
            case "\n", "\r", ";", "|", "&", ">", "<", "`", "*":
                return true
            case "$":
                if next == "(" || next == "{" { return true }
            case "?":
                if !endsWord(next) { return true }
            case "!":
                if !endsWord(next) || next == "!" { return true }
            default:
                continue
            }
        }
        return false
    }
}
