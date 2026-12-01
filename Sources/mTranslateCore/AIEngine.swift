import Foundation

/// The AI tool a request goes to, with that tool's settings.
public struct AIEngine: Sendable, Equatable {
    public var provider: AIProvider
    public var claudeModel: ClaudeModel
    public var codex: CodexOptions

    public init(provider: AIProvider, claudeModel: ClaudeModel = .sonnet, codex: CodexOptions = CodexOptions()) {
        self.provider = provider; self.claudeModel = claudeModel; self.codex = codex
    }

    public init(settings s: AppSettings, provider: AIProvider) {
        self.init(provider: provider, claudeModel: s.model,
                  codex: CodexOptions(model: s.codexModel, effort: s.codexEffort))
    }

    public var binary: URL? { Tools.find(provider) }

    /// Short name for the popup footer.
    public var label: String {
        switch provider {
        case .claude: claudeModel.title
        case .codex: codex.model.isEmpty ? "Codex" : "Codex · \(codex.model)"
        }
    }

    /// Name stored with history entries.
    public var storedName: String {
        switch provider {
        case .claude: claudeModel.rawValue
        case .codex: codex.model.isEmpty ? "codex" : "codex:\(codex.model)"
        }
    }

    /// How long a request may show nothing before it counts as stuck. Codex delivers its whole answer
    /// at the end (and starts slower), Claude streams from the first second.
    public var firstOutputTimeout: Double { provider == .claude ? 20 : 90 }

    /// Run a task: `system` holds the task instructions, `user` the data. `scope` names the text the task
    /// belongs to: a warm Claude session only ever serves one scope.
    public func stream(system: String, user: String, scope: String) async -> AsyncThrowingStream<ClaudeEvent, Error> {
        switch provider {
        case .claude: await ClaudePool.shared.stream(model: claudeModel, system: system, user: user, scope: scope)
        case .codex: CodexRunner().stream(system: system, user: user, options: codex)
        }
    }

    /// A fresh one-shot process (no warm session), as used by the availability check.
    public func oneShot(system: String, user: String) -> AsyncThrowingStream<ClaudeEvent, Error> {
        switch provider {
        case .claude: ClaudeRunner().stream(ClaudeRequest(model: claudeModel, system: system, user: user))
        case .codex: CodexRunner().stream(system: system, user: user, options: codex)
        }
    }

    /// The smallest real request: proves the tool runs, is logged in and can answer. Returns the answer.
    public func ping(timeout: TimeInterval = 60) async throws -> String {
        let stream = oneShot(system: "Reply with exactly: OK", user: "ping")
        let provider = provider
        return try await withThrowingTaskGroup(of: String.self) { g in
            g.addTask {
                var text = ""
                var full: String?
                for try await ev in stream {
                    switch ev {
                    case .text(let t): text += t
                    case .full(let f): full = f
                    case .result(true, let m): throw ClaudeError.classify(status: 1, text: m ?? "", provider: provider)
                    case .rateLimit(let status, let resets, _):
                        if !status.hasPrefix("allowed") { throw ClaudeError.rateLimited(resetsAt: resets) }
                    case .result: break
                    }
                }
                return (full ?? text).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            g.addTask {
                try await Task.sleep(for: .seconds(timeout))
                throw ClaudeError.timeout
            }
            defer { g.cancelAll() }
            return try await g.next() ?? ""
        }
    }
}

/// Whether an AI tool can be used right now.
public enum ProviderState: Equatable, Sendable {
    case unknown
    case checking
    case notInstalled
    case notLoggedIn(String)
    case unusable(String)
    case ready(path: String, seconds: Double)

    public var isReady: Bool { if case .ready = self { true } else { false } }
    public var isSettled: Bool { self != .unknown && self != .checking }

    public func summary(_ p: AIProvider) -> String {
        switch self {
        case .unknown: "not checked yet"
        case .checking: "checking…"
        case .notInstalled: "not installed (`\(p.command)` not found)"
        case .notLoggedIn: "installed, but not logged in. \(p.loginHint)"
        case .unusable(let why): "installed, but a test call failed: \(why)"
        case .ready(let path, let s): "ready: \(path) answered in \(String(format: "%.1f", s)) s"
        }
    }
}

public enum ProviderCheck {
    /// Installed? Logged in (the tool's own status command)? And does a real call answer? Being logged in
    /// on paper isn't enough: an expired token still shows as logged in, so the last step always runs.
    public static func check(_ engine: AIEngine, timeout: TimeInterval = 60) async -> ProviderState {
        let p = engine.provider
        guard let bin = engine.binary else { return .notInstalled }
        switch p {
        case .claude:
            // {"loggedIn": false, …}. Older versions may not have the command: then only the call decides.
            if let r = try? await Tools.run(bin, ["auth", "status"], timeout: 15),
               let obj = try? JSONSerialization.jsonObject(with: Data(r.out.utf8)) as? [String: Any],
               obj["loggedIn"] as? Bool == false {
                return .notLoggedIn(ClaudeError.notLoggedIn(p).localizedDescription)
            }
        case .codex:
            _ = await CodexCapabilities.probe(bin, refresh: true)
            if let r = try? await Tools.run(bin, ["login", "status"], timeout: 15) {
                let t = (r.out + "\n" + r.err).lowercased()
                if r.status != 0 || t.contains("not logged in") {
                    return .notLoggedIn(ClaudeError.notLoggedIn(p).localizedDescription)
                }
            }
        }
        let started = Date()
        do {
            let reply = try await engine.ping(timeout: timeout)
            guard !reply.isEmpty else { return .unusable(ClaudeError.malformedOutput.localizedDescription) }
            return .ready(path: bin.path, seconds: Date().timeIntervalSince(started))
        } catch let e as ClaudeError {
            if case .notLoggedIn = e { return .notLoggedIn(e.localizedDescription) }
            return .unusable(e.localizedDescription)
        } catch {
            return .unusable(error.localizedDescription)
        }
    }

    /// Which tool to use. The preferred one if it works, else the other one if that works. Before the
    /// checks have finished: the preferred one if it is installed, else the other if that is.
    public static func resolve(preferred: AIProvider, states: [AIProvider: ProviderState],
                               installed: (AIProvider) -> Bool = { Tools.find($0) != nil }) -> AIProvider {
        let other = preferred.other
        if states[preferred]?.isReady == true { return preferred }
        if states[other]?.isReady == true { return other }
        // Neither confirmed: don't move away from a preferred tool that might still turn out fine.
        let prefFailed = states[preferred].map { $0.isSettled } ?? false
        if !prefFailed, installed(preferred) { return preferred }
        if installed(other), !(states[other].map { $0.isSettled } ?? false) { return other }
        return installed(preferred) || !installed(other) ? preferred : other
    }
}
