import Foundation

/// A failed AI request (Claude or Codex; the name is historical).
public enum ClaudeError: Error, Equatable, Sendable, LocalizedError {
    case cliNotFound(AIProvider)
    case notLoggedIn(AIProvider)
    case rateLimited(resetsAt: Date?)
    case timeout
    case malformedOutput
    case failed(status: Int32, detail: String)

    public var errorDescription: String? {
        switch self {
        case .cliNotFound(.claude):
            "Claude CLI not found. Install Claude Code so that `claude` is in ~/.local/bin, /opt/homebrew/bin or /usr/local/bin."
        case .cliNotFound(.codex):
            "Codex CLI not found. Install it (`brew install codex` or `npm i -g @openai/codex`) so that `codex` is in /opt/homebrew/bin, /usr/local/bin or ~/.local/bin."
        case .notLoggedIn(let p):
            "\(p.shortName) CLI is not logged in (or its login expired). \(p.loginHint)"
        case .rateLimited(let d):
            if let d {
                "AI usage limit reached. Resets \(d.formatted(date: .abbreviated, time: .shortened))."
            } else {
                "AI usage limit reached."
            }
        case .timeout:
            "The AI took too long to answer."
        case .malformedOutput:
            "The AI's answer could not be parsed."
        case .failed(let status, let detail):
            "AI CLI failed (exit \(status)). \(detail)"
        }
    }

    public var isRetryable: Bool {
        switch self {
        case .cliNotFound, .notLoggedIn: false
        default: true
        }
    }

    /// True when the tool itself can't be used (missing or logged out), as opposed to one request failing.
    public var isUnavailable: Bool { !isRetryable }

    /// Classify a failure from exit status plus stderr / result text.
    public static func classify(status: Int32, text: String, provider: AIProvider = .claude) -> ClaudeError {
        let t = text.lowercased()
        let loginMarks = ["not logged in", "/login", "invalid api key", "oauth token", "codex login",
                          "401 unauthorized", "refresh token", "refresh_token", "token_expired", "token expired",
                          "token could not be refreshed", "please log in", "sign in again"]
        if loginMarks.contains(where: t.contains) {
            return .notLoggedIn(provider)
        }
        if t.contains("rate limit") || t.contains("usage limit") || t.contains("limit reached") || t.contains("rate_limit") || t.contains("hit your limit") {
            return .rateLimited(resetsAt: nil)
        }
        let tail = text.split(separator: "\n").suffix(3).joined(separator: " ")
        return .failed(status: status, detail: String(tail.prefix(300)))
    }
}
