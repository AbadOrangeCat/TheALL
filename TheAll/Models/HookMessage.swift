import Foundation

/// Message sent by an agent hook (Claude Code / Codex / OpenCode wrapper) to the
/// theall Unix socket. Format: one message per newline, UTF-8 JSON.
struct HookMessage: Decodable, Equatable {
    enum Event: String, Decodable {
        case running
        case idle
        case needsInput
        case finished
    }

    enum Agent: String, Decodable, CaseIterable, Identifiable {
        case claude
        case opencode
        case codex
        case gemini

        var id: String { rawValue }

        /// Config key used by Settings → Agents and by the listener filter.
        var settingsKey: String { "theall-agent-status-\(rawValue)" }

        /// Config key controlling whether theall records and replays this
        /// agent's `--resume <id>` shell command on next launch.
        var resumeSettingsKey: String { "theall-agent-resume-\(rawValue)" }

        /// True when the hook surface for this agent emits a stable
        /// `resumeCommand` (claude/codex via `agent-hook.py`, opencode via
        /// the `theall-status.js` plugin). Used to render the Resume toggle
        /// row only for supported agents.
        var supportsResume: Bool { self != .gemini }

        /// Identify which agent owns a stored resume command by its leading
        /// CLI token. Returns nil for malformed strings.
        static func fromResumeCommand(_ command: String) -> Agent? {
            if command.hasPrefix("claude ")   { return .claude }
            if command.hasPrefix("codex ")    { return .codex }
            if command.hasPrefix("opencode ") { return .opencode }
            return nil
        }
    }

    let terminalId: UUID
    let event: Event
    let agent: Agent
    let at: TimeInterval
    /// Present when `event == .finished`. Nil for other events.
    /// `0` = clean turn, `1` = turn had at least one tool error.
    let exitCode: Int32?
    /// Optional running-state detail — e.g. "Edit Models/Foo.swift".
    /// Present when Claude/Codex `PreToolUse` or OpenCode `tool.execute.before`
    /// captures a tool name + inputs.
    let toolDetail: String?
    /// Optional finished-state summary (e.g. last assistant message, ≤200 chars).
    /// Present when Claude/Codex Stop reads transcript; nil otherwise.
    let summary: String?
    /// Optional resume command (e.g. `claude --resume <session_id>`,
    /// `codex resume <session_id>`). Emitted on the `running` events
    /// triggered by `UserPromptSubmit`; theall records the most-recent value
    /// per terminal and replays it as the next-launch shell input.
    let resumeCommand: String?
    /// Optional human-readable session title — e.g. Claude's `ai-title`
    /// transcript entry, Codex's `threads.title` SQLite column, or
    /// OpenCode's `session.title`. Emitted alongside `running` / `finished`
    /// events. theall routes it into `TerminalSessionTitleStore`; empty
    /// strings are dropped to avoid clobbering an already-known title with
    /// a transient "title not yet generated" state.
    let sessionTitle: String?

    var timestamp: Date { Date(timeIntervalSince1970: at) }
}

extension HookMessage.Agent {
    /// Human-readable name for tooltips and log messages.
    var displayName: String {
        switch self {
        case .claude:   return "Claude"
        case .opencode: return "OpenCode"
        case .codex:    return "Codex"
        case .gemini:   return "Gemini"
        }
    }

    /// Localized label for the Settings → Agents row.
    var label: LocalizedStringResource {
        switch self {
        case .claude:   return L10n.Settings.Agents.claude
        case .opencode: return L10n.Settings.Agents.opencode
        case .codex:    return L10n.Settings.Agents.codex
        case .gemini:   return "Gemini"
        }
    }
}
