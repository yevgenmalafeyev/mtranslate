import Foundation
import mTranslateCore
import Observation

/// Knows which AI tools (Claude, Codex) work on this Mac and picks the one requests go to.
/// Each tool is checked at launch, when asked to in Configuration, and again after a request found it
/// missing or logged out, so the next request can go to the other one.
@MainActor @Observable
final class ProviderMonitor {
    static let shared = ProviderMonitor()

    private(set) var states: [AIProvider: ProviderState] = [.claude: .unknown, .codex: .unknown]
    @ObservationIgnored private var checkTask: Task<Void, Never>?
    @ObservationIgnored private var lastCheck: Date?

    var isChecking: Bool { states.values.contains(.checking) }

    func state(_ p: AIProvider) -> ProviderState { states[p] ?? .unknown }

    /// The tool requests go to now.
    var active: AIProvider {
        ProviderCheck.resolve(preferred: SettingsStore.shared.s.provider, states: states)
    }

    var engine: AIEngine { AIEngine(settings: SettingsStore.shared.s, provider: active) }

    /// Both work, so the choice in Configuration decides.
    var bothReady: Bool { AIProvider.allCases.allSatisfy { state($0).isReady } }

    /// Checks every tool again (a tiny real request each; installed tools only).
    func refresh() {
        checkTask?.cancel()
        lastCheck = Date()
        let settings = SettingsStore.shared.s
        for p in AIProvider.allCases { states[p] = .checking }
        checkTask = Task {
            await withTaskGroup(of: (AIProvider, ProviderState).self) { g in
                for p in AIProvider.allCases {
                    g.addTask { (p, await ProviderCheck.check(AIEngine(settings: settings, provider: p))) }
                }
                for await (p, st) in g where !Task.isCancelled {
                    states[p] = st
                    log.info("AI provider \(p.rawValue, privacy: .public): \(st.summary(p), privacy: .public)")
                }
            }
        }
    }

    @ObservationIgnored private var debounce: Task<Void, Never>?

    /// A model or effort setting changed (maybe while typing a model name): check again once it settles,
    /// since e.g. an unknown model name makes a tool unusable.
    func settingsChanged() {
        debounce?.cancel()
        debounce = Task {
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { refresh() }
        }
    }

    /// A request found its tool missing or logged out: check again (at most every 30 s).
    func noteUnavailable() {
        if isChecking { return }
        if let lastCheck, Date().timeIntervalSince(lastCheck) < 30 { return }
        refresh()
    }
}
