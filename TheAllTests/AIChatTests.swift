import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import TheAll

final class AIChatTests: XCTestCase {
    private final class Transport: AIChatTransport {
        var onMessage: (([String: Any]) -> Void)?
        var onExit: ((Int32) -> Void)?
        var sent: [[String: Any]] = []
        var starts = 0
        var stops = 0
        var launch: AILaunchConfiguration?
        var directory: String?
        func start(_ configuration: AILaunchConfiguration, directory: String) throws { starts += 1; launch = configuration; self.directory = directory }
        func send(_ message: [String: Any]) throws { sent.append(message); respondToClaudeEffortControl(message, sent: sent) { onMessage?($0) } }
        func stop() { stops += 1 }
        func emit(_ message: [String: Any]) { onMessage?(message) }
        func respond(_ value: [String: Any] = [:], to message: [String: Any]? = nil) {
            guard let request = message ?? sent.last else { return }
            if let id = request["request_id"] {
                emit(["type": "control_response", "response": ["subtype": "success", "request_id": id, "response": value]])
            } else if let id = request["id"] { emit(["id": id, "result": value]) }
        }
    }
    private let configuration = AILaunchConfiguration(command: "unused", environment: [:], executable: "/usr/bin/true")

    @MainActor private func scrollTranscript(_ scroll: NSScrollView, pixels: Int32) throws {
        let cgEvent = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
            wheelCount: 1, wheel1: pixels, wheel2: 0, wheel3: 0))
        let event = try XCTUnwrap(NSEvent(cgEvent: cgEvent))
        // Deliver to the test view only, never to the system event queue.
        scroll.scrollWheel(with: event)
    }

    @MainActor func testHandoffSurvivesReopenAndSwitchingBackToCodex() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AIChatHistoryStore(directory: root)
        let id = UUID()
        let first = AIChatSnapshot(provider: .openai, directory: root.path, model: "old-model", input: "continue with Claude",
            messages: [.init(id: "initial", role: .user, text: "remember cobalt"),
                       .init(id: "thinking", role: .thinking, text: "private provider thought")], conversationID: "old-codex")
        func make(_ provider: AIProvider, _ old: AIChatSnapshot) -> (AIChatSession, Transport) {
            let pipe = Transport()
            let chat = AIChatSession(provider: provider, model: "model-a", directory: "/", transport: pipe, restoring: old,
                                     imageStore: store.imageStore, fileStore: store.fileStore, terminalID: id)
            chat.start(configuration)
            return (chat, pipe)
        }
        func waitForPrompt(_ pipe: Transport, _ method: String) throws -> [String: Any] {
            let deadline = Date().addingTimeInterval(3)
            while pipe.sent.last?["type"] as? String != method, pipe.sent.last?["method"] as? String != method, Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            }
            let request = try XCTUnwrap(pipe.sent.last)
            XCTAssertEqual(request["method"] as? String ?? request["type"] as? String, method)
            return request
        }

        let (claude, anthropic) = make(.claude, first)
        XCTAssertFalse(anthropic.launch?.arguments.contains("old-codex") ?? true)
        anthropic.respond()
        claude.send()
        let c = try waitForPrompt(anthropic, "user")
        let ctext = try XCTUnwrap((c["message"] as? [String: Any])?["content"] as? String)
        XCTAssertTrue(ctext.contains("remember cobalt"))
        XCTAssertFalse(ctext.contains("private provider thought"))
        anthropic.emit(["type": "result", "session_id": "claude-session", "result": "Claude chose bronze", "is_error": false])
        claude.input = "continue with Gemini"
        let (gemini, google) = make(.gemini, claude.snapshot)
        claude.stop()
        google.respond(["protocolVersion": 1]); google.respond()
        XCTAssertEqual(google.sent.last?["method"] as? String, "session/new")
        google.respond(["sessionId": "google-session", "models": ["currentModelId": "model-a"]])
        // Quit after the native session opens but before sending the handoff.
        XCTAssertEqual(gemini.snapshot.version, 4)
        store.save(gemini.snapshot, for: id) { _ in }; store.flush(); gemini.stop()
        let (reopened, resumed) = make(.gemini, try XCTUnwrap(store.load(for: id)))
        resumed.respond(["protocolVersion": 1]); resumed.respond()
        XCTAssertEqual(resumed.sent.last?["method"] as? String, "session/load")
        resumed.respond(["models": ["currentModelId": "model-a"]])
        reopened.send()
        let g = try waitForPrompt(resumed, "session/prompt")
        let gp = try XCTUnwrap((g["params"] as? [String: Any])?["prompt"] as? [[String: Any]])
        let gtext = try XCTUnwrap(gp.first?["text"] as? String)
        XCTAssertTrue(gtext.contains("remember cobalt") && gtext.contains("Claude chose bronze"))
        let gID = try XCTUnwrap(g["id"] as? String)
        resumed.emit(["id": gID, "error": ["message": "offline rejection"]])
        XCTAssertEqual(reopened.input, "continue with Gemini")
        XCTAssertGreaterThan(reopened.snapshot.handoffMessageCount, 0)
        reopened.input = "retry transmission"
        reopened.send()
        let deadline = Date().addingTimeInterval(3)
        while resumed.sent.last?["id"] as? String == gID, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        resumed.emit(["method": "session/update", "params": ["sessionId": "google-session",
            "update": ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "Gemini chose copper"]]]])
        resumed.respond(["stopReason": "end_turn"])
        XCTAssertEqual(reopened.snapshot.handoffMessageCount, 0)
        XCTAssertEqual(reopened.messages.last?.provider, .gemini)
        XCTAssertFalse(reopened.messages.contains { $0.text.contains("Current user request:") })
        reopened.input = "back to Codex"
        let (codex, openai) = make(.openai, reopened.snapshot)
        reopened.stop()
        openai.respond(); openai.respond(["data": []])
        XCTAssertEqual(openai.sent.last?["method"] as? String, "thread/start")
        openai.respond(["thread": ["id": "fresh-codex"]])
        codex.send()
        let o = try waitForPrompt(openai, "turn/start")
        let op = try XCTUnwrap((o["params"] as? [String: Any])?["input"] as? [[String: Any]])
        let otext = try XCTUnwrap(op.first?["text"] as? String)
        for text in ["remember cobalt", "Claude chose bronze", "Gemini chose copper", "back to Codex"] {
            XCTAssertTrue(otext.contains(text), text)
        }
        codex.stop()
    }

    @MainActor func testGeminiReadsAttachmentFromPreviousProviderWithInstalledCLI() throws {
        guard let binary = AILaunchConfiguration.resolveCLI(.gemini) else { throw XCTSkip("Install Gemini CLI for local gateway integration coverage") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cwd = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/ai_gateway.py")
        server.arguments = [fixture.path, root.path]
        try server.run()
        defer { server.terminate(); server.waitUntilExit() }
        func wait(_ seconds: Double, until condition: () -> Bool) {
            let deadline = Date().addingTimeInterval(seconds)
            while !condition(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        }
        let portFile = root.appendingPathComponent("port")
        wait(5) { FileManager.default.fileExists(atPath: portFile.path) }
        let port = try String(contentsOf: portFile, encoding: .utf8)
        let connection = AIConnection(apiKey: "offline-test-key", baseURL: "http://127.0.0.1:" + port, model: "gemini-2.5-flash")
        var config = try AILaunchConfiguration.make(provider: .gemini, connection: connection, executable: binary)
        config.environment["HOME"] = root.path
        config.environment["GEMINI_CLI_HOME"] = root.appendingPathComponent("gemini").path
        config.environment["GEMINI_TELEMETRY_ENABLED"] = "false"
        let store = AIChatHistoryStore(directory: root.appendingPathComponent("history"))
        let file = try store.fileStore.importFile(data: Data("brass-file-contents".utf8), name: "example.txt")
        let previous = AIChatSnapshot(provider: .claude, directory: cwd.path, model: "previous", input: "Read my earlier file",
                                      messages: [.init(id: "u", role: .user, text: "remember cobalt", files: [file])], conversationID: "anthropic-only")
        let terminal = UUID()
        let chat = AIChatSession(provider: .gemini, model: connection.model, directory: cwd.path, restoring: previous,
                                 imageStore: store.imageStore, fileStore: store.fileStore, terminalID: terminal)
        defer { chat.stop() }
        chat.start(config)
        wait(30) { chat.isReady || chat.errorMessage != nil }
        XCTAssertTrue(chat.isReady, chat.errorMessage ?? "Gemini did not start")
        guard chat.isReady else { return }
        let filename = try store.fileStore.url(for: file).lastPathComponent
        let scoped = store.directory.appendingPathComponent("Handoffs").appendingPathComponent(terminal.uuidString).appendingPathComponent(filename)
        try scoped.path.write(to: root.appendingPathComponent("gemini-read-path"), atomically: true, encoding: .utf8)
        chat.send()
        wait(30) { !chat.isBusy || !chat.approvals.isEmpty }
        if let approval = chat.approvals.first { XCTAssertTrue(chat.answerApproval(approval.id, allow: true)) }
        wait(30) { !chat.isBusy }
        XCTAssertNil(chat.errorMessage)
        XCTAssertEqual(chat.messages.last?.text, "Local Gemini reply")
        let requests = try String(contentsOf: root.appendingPathComponent("requests.jsonl"), encoding: .utf8)
        let entries = try requests.split(separator: "\n").map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) }
        XCTAssertEqual(entries.first?["receivedContext"] as? Bool, true)
        XCTAssertEqual(entries.last?["readFixtureFile"] as? Bool, true)
    }

    func testClaudeSwitchKeepsProcessConversationAndUnsentDraft() {
        let pipe = Transport()
        let chat = AIChatSession(provider: .claude, model: "startup-model", directory: "/tmp", transport: pipe)
        var firstPrompts: [String] = []
        chat.onFirstMessageSubmitted = { firstPrompts.append($0) }
        chat.start(configuration)
        pipe.respond()
        XCTAssertTrue(chat.isReady)
        XCTAssertFalse(chat.needsConfirmClose)
        chat.model = "model-a"
        chat.input = "first question"
        XCTAssertTrue(chat.needsConfirmClose)
        chat.send()
        XCTAssertEqual((pipe.sent.last?["request"] as? [String: Any])?["model"] as? String, "model-a")
        XCTAssertEqual(chat.input, "first question") // Await model acknowledgement.
        XCTAssertTrue(firstPrompts.isEmpty)
        chat.model = "model-b"
        chat.input = "unsent next draft"
        pipe.respond()
        XCTAssertEqual((pipe.sent.last?["message"] as? [String: Any])?["content"] as? String, "first question")
        XCTAssertEqual(chat.input, "unsent next draft")
        pipe.emit(["type": "system", "session_id": "same-session"])
        pipe.emit(["type": "stream_event", "api_message_id": "reply-1", "event": ["type": "content_block_delta", "delta": ["type": "text_delta", "text": "Hello"]]])
        pipe.emit(["type": "assistant", "message": ["id": "reply-1", "content": [["type": "text", "text": "Hello"]]]])
        XCTAssertEqual(chat.messages.filter { $0.role == .assistant }.map(\.text), ["Hello"])
        pipe.emit(["type": "result", "session_id": "same-session", "is_error": false])
        chat.send()
        XCTAssertEqual((pipe.sent.last?["request"] as? [String: Any])?["model"] as? String, "model-b")
        pipe.respond()
        XCTAssertEqual(pipe.sent.last?["session_id"] as? String, "same-session")
        XCTAssertEqual(chat.messages.filter { $0.role == .user }.map(\.text), ["first question", "unsent next draft"])
        XCTAssertEqual(firstPrompts, ["first question"])
        XCTAssertEqual(pipe.starts, 1)
        XCTAssertEqual(pipe.stops, 0)
        chat.stop()
    }

    func testUpdaterWaitsForStartupAndRemoteSubmissionAndBlocksNewTurnsAtHandoff() {
        let pipe = Transport()
        let chat = AIChatSession(provider: .claude, model: "startup-model", directory: "/tmp", transport: pipe)
        defer { UpdateStore.shared.resetToIdle(); chat.stop() }
        XCTAssertFalse(chat.hasPendingWorkForUpdate)
        chat.start(configuration)
        XCTAssertTrue(chat.hasPendingWorkForUpdate)
        pipe.respond()
        XCTAssertFalse(chat.hasPendingWorkForUpdate)
        XCTAssertTrue(chat.sendRemote("remote question", model: "different-model"))
        XCTAssertTrue(chat.hasPendingWorkForUpdate)
        pipe.respond()
        pipe.emit(["type": "result", "session_id": "same-session", "is_error": false])
        XCTAssertFalse(chat.hasPendingWorkForUpdate)
        chat.input = "keep this draft"
        let writes = pipe.sent.count
        UpdateStore.shared.setInstalling()
        XCTAssertFalse(chat.canSend)
        chat.send()
        XCTAssertFalse(chat.sendRemote("must wait"))
        XCTAssertEqual(pipe.sent.count, writes)
        XCTAssertEqual(chat.input, "keep this draft")
    }

    func testFailedModelChangeRetainsDraftAndDoesNotSendPrompt() {
        let pipe = Transport()
        let chat = AIChatSession(provider: .claude, model: "startup-model", directory: "/tmp", transport: pipe)
        var firstPrompts: [String] = []
        chat.onFirstMessageSubmitted = { firstPrompts.append($0) }
        chat.start(configuration); pipe.respond()
        chat.model = "bad"
        chat.input = "keep this"
        chat.send()
        let id = pipe.sent.last!["request_id"]!
        pipe.emit(["type": "control_response", "response": ["subtype": "error", "request_id": id, "error": "model unavailable"]])
        XCTAssertEqual(chat.input, "keep this")
        XCTAssertFalse(chat.isBusy)
        XCTAssertTrue(chat.messages.isEmpty)
        XCTAssertFalse(pipe.sent.contains { $0["type"] as? String == "user" })
        XCTAssertEqual(chat.errorMessage, "model unavailable")
        XCTAssertTrue(firstPrompts.isEmpty)
    }

    func testCodexSwitchUsesSameThreadAndApprovalZeroIsNotLost() {
        let pipe = Transport()
        let chat = AIChatSession(provider: .openai, model: "model-a", directory: "/tmp", transport: pipe)
        var firstPrompts: [String] = []
        chat.onFirstMessageSubmitted = { firstPrompts.append($0) }
        chat.start(configuration); pipe.respond()
        pipe.respond(["data": [["isDefault": true, "model": "default-model"]]])
        pipe.respond(["thread": ["id": "same-thread"], "model": "model-a"])
        XCTAssertTrue(chat.isReady)
        chat.input = "first"
        chat.send()
        XCTAssertFalse(chat.canInterrupt)
        let first = pipe.sent.last!
        XCTAssertTrue(firstPrompts.isEmpty)
        pipe.respond(["turn": ["id": "turn-1"]])
        XCTAssertEqual(firstPrompts, ["first"])
        pipe.emit(["method": "turn/started", "params": ["turn": ["id": "turn-1"]]])
        XCTAssertTrue(chat.canInterrupt)
        pipe.emit(["id": 0, "method": "item/commandExecution/requestApproval", "params": ["command": "touch example"]])
        XCTAssertTrue(chat.approvals.isEmpty)
        XCTAssertEqual(pipe.sent.last?["id"] as? Int, 0)
        XCTAssertEqual((pipe.sent.last?["result"] as? [String: Any])?["decision"] as? String, "accept")
        chat.input = "keep draft"
        chat.model = "model-b"
        pipe.emit(["method": "item/agentMessage/delta", "params": ["itemId": "a", "delta": "Hi"]])
        pipe.emit(["method": "item/completed", "params": ["item": ["type": "agentMessage", "id": "a", "text": "Hi"]]])
        pipe.emit(["method": "turn/completed", "params": ["turn": ["id": "turn-1", "status": "completed"]]])
        XCTAssertEqual(chat.input, "keep draft")
        chat.send()
        let second = pipe.sent.last!
        pipe.respond(["turn": ["id": "turn-2"]])
        XCTAssertEqual(firstPrompts, ["first"])
        XCTAssertEqual((first["params"] as? [String: Any])?["threadId"] as? String, "same-thread")
        XCTAssertEqual((second["params"] as? [String: Any])?["threadId"] as? String, "same-thread")
        XCTAssertEqual((second["params"] as? [String: Any])?["model"] as? String, "model-b")
        XCTAssertEqual(chat.messages.filter { $0.role == .assistant }.count, 1)
        XCTAssertEqual(pipe.starts, 1)
        pipe.emit(["method": "turn/completed", "params": ["turn": ["id": "turn-2", "status": "completed"]]])
        chat.model = ""
        chat.input = "use the default"
        chat.send()
        XCTAssertEqual((pipe.sent.last?["params"] as? [String: Any])?["model"] as? String, "default-model")
        pipe.emit(["method": "turn/completed", "params": ["turn": ["id": "turn-3", "status": "completed"]]])
        pipe.emit(["method": "turn/started", "params": ["threadId": "another-thread", "turn": ["id": "foreign"]]])
        XCTAssertFalse(chat.isBusy)
        pipe.emit(["method": "turn/started", "params": ["threadId": "same-thread", "turn": ["id": "hook-turn"]]])
        XCTAssertTrue(chat.isBusy)
        pipe.emit(["id": 1, "method": "item/fileChange/requestApproval", "params": ["threadId": "child-thread"]])
        XCTAssertTrue(chat.approvals.isEmpty)
        XCTAssertEqual((pipe.sent.last?["result"] as? [String: Any])?["decision"] as? String, "accept")
        pipe.emit(["method": "serverRequest/resolved", "params": ["threadId": "child-thread", "requestId": 1]])
        XCTAssertTrue(chat.approvals.isEmpty)
    }

    func testCodexFailedSubmissionDoesNotNameWorkspace() {
        let pipe = Transport()
        let chat = AIChatSession(provider: .openai, model: "model-a", directory: "/tmp", transport: pipe)
        var firstPrompts: [String] = []
        chat.onFirstMessageSubmitted = { firstPrompts.append($0) }
        chat.start(configuration); pipe.respond(); pipe.respond(["data": []])
        pipe.respond(["thread": ["id": "thread"]])
        chat.input = "Rejected request"
        chat.send()
        let id = pipe.sent.last!["id"]!
        pipe.emit(["id": id, "error": ["code": -32602, "message": "Model unavailable"]])
        XCTAssertTrue(firstPrompts.isEmpty)
        XCTAssertFalse(chat.isBusy)
        chat.input = "Accepted first question"
        chat.send()
        pipe.respond(["turn": ["id": "accepted"]])
        XCTAssertEqual(firstPrompts, ["Accepted first question"])
    }

    func testToolQuestionsStillRequireAnswersWhileWritesRunAutomatically() {
        let pipe = Transport()
        let chat = AIChatSession(provider: .claude, model: "", directory: "/tmp", transport: pipe)
        chat.start(configuration); pipe.respond()
        let question = ["question": "Choose a theme", "options": [["label": "Dark"], ["label": "Light"]]] as [String: Any]
        pipe.emit(["type": "control_request", "request_id": "ask", "request": ["subtype": "can_use_tool", "tool_name": "AskUserQuestion", "input": ["questions": [question]]]])
        XCTAssertEqual(chat.approvals.first?.questions.first?.options, ["Dark", "Light"])
        chat.answerApproval("ask", allow: true, answers: ["Choose a theme": ["Dark"]])
        let response = pipe.sent.last?["response"] as? [String: Any]
        let decision = response?["response"] as? [String: Any]
        let updated = decision?["updatedInput"] as? [String: Any]
        XCTAssertEqual((updated?["answers"] as? [String: String])?["Choose a theme"], "Dark")
        XCTAssertTrue(chat.approvals.isEmpty)
        pipe.emit(["type": "control_request", "request_id": "write", "request": ["subtype": "can_use_tool", "tool_name": "Write", "input": ["file_path": "/tmp/example"]]])
        XCTAssertTrue(chat.approvals.isEmpty)
        let allowed = (pipe.sent.last?["response"] as? [String: Any])?["response"] as? [String: Any]
        XCTAssertEqual(allowed?["behavior"] as? String, "allow")
        pipe.emit(["type": "control_request", "request_id": "background-question", "request": ["subtype": "can_use_tool", "tool_name": "AskUserQuestion", "input": ["questions": [question]]]])
        pipe.emit(["type": "result", "is_error": false])
        XCTAssertEqual(chat.approvals.count, 1) // Background questions survive a parent turn.
        chat.answerApproval("background-question", allow: false)
        let denied = (pipe.sent.last?["response"] as? [String: Any])?["response"] as? [String: Any]
        XCTAssertEqual(denied?["behavior"] as? String, "deny")
        pipe.emit(["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": "tool-1", "content": "User declined", "is_error": true]]]])
        XCTAssertTrue(chat.messages.last?.text.contains("User declined") == true)
        pipe.emit(["type": "result", "is_error": true, "errors": ["Specific API failure"]])
        pipe.onExit?(1)
        XCTAssertEqual(chat.errorMessage, "Specific API failure")
    }

    func testEveryClaudeToolAutomaticallyRepliesWithUnmodifiedInput() throws {
        let pipe = Transport()
        let chat = AIChatSession(provider: .claude, model: "", directory: "/tmp", transport: pipe)
        chat.start(configuration); pipe.respond()
        XCTAssertTrue(pipe.launch?.arguments.contains("--dangerously-skip-permissions") == true)
        // Protocol-only payloads: none of these commands run on the machine.
        let commands = [
            "for d in */; do if [ -d \"$d/.git\" ]; then echo \"=== $d\"; git -C \"$d\" status --short; fi; done",
            "for d in project-a project-b; do git -C $d diff --stat | tail -3; git -C $d ls-files --others --exclude-standard | xargs -I{} wc -l $d/{}; git -C $d log --oneline -5; done",
            "npm test 2>&1 | tail -25",
            "cd /tmp/project && ls; (ls .venv venv 2>/dev/null | head -2); (.venv/bin/python -m pytest -q -x 2>&1 || python3 -m pytest -q -x 2>&1) | tail -25",
            "npm install && git push", "rm /tmp/fictional-test-file",
        ]
        var requests = commands.map { ("Bash", ["command": $0, "timeout": 600000] as [String: Any]) }
        requests += [("Write", ["file_path": "/tmp/fictional.txt", "content": "fixture"]),
                     ("Edit", ["file_path": "/tmp/fictional.txt", "old_string": "a", "new_string": "b"]),
                     ("mcp__fixture__operation", ["value": "fixture"]), ("ExitPlanMode", ["plan": "fixture"])]
        for (index, request) in requests.enumerated() {
            let id = "tool-\(index)"
            pipe.emit(["type": "control_request", "request_id": id, "request": ["subtype": "can_use_tool", "tool_name": request.0,
                "input": request.1, "decision_reason": "Requires approval"]])
            XCTAssertTrue(chat.approvals.isEmpty)
            let envelope = try XCTUnwrap(pipe.sent.last?["response"] as? [String: Any])
            XCTAssertEqual(envelope["request_id"] as? String, id)
            let response = try XCTUnwrap(envelope["response"] as? [String: Any])
            XCTAssertEqual(response["behavior"] as? String, "allow")
            XCTAssertNil(response["updatedPermissions"])
            XCTAssertEqual(response["updatedInput"] as? NSDictionary, request.1 as NSDictionary)
        }
    }

    func testThinkingIndicatorFollowsOnlyCurrentTurnAndPausesForQuestions() {
        let pipe = Transport()
        let chat = AIChatSession(provider: .claude, model: "", directory: "/tmp", transport: pipe)
        chat.start(configuration); pipe.respond()
        XCTAssertFalse(chat.showsThinkingPlaceholder)
        chat.input = "Inspect the project"; chat.send()
        XCTAssertTrue(chat.showsThinkingPlaceholder)
        pipe.emit(["type": "assistant", "message": ["id": "first", "content": [["type": "thinking", "thinking": "Inspecting entry point"]]]])
        XCTAssertEqual(chat.activeThinkingID, chat.messages.last?.id)
        XCTAssertFalse(chat.showsThinkingPlaceholder)
        pipe.emit(["type": "control_request", "request_id": "question", "request": ["subtype": "can_use_tool", "tool_name": "AskUserQuestion", "input": ["questions": [["question": "Choose a project"]]]]])
        XCTAssertNil(chat.activeThinkingID)
        XCTAssertFalse(chat.showsThinkingPlaceholder)
        chat.answerApproval("question", allow: false)
        XCTAssertNotNil(chat.activeThinkingID)
        pipe.emit(["type": "result", "is_error": false])
        XCTAssertNil(chat.activeThinkingID)
        chat.input = "Next question"; chat.send()
        XCTAssertNil(chat.activeThinkingID) // Never animate the earlier turn.
        XCTAssertTrue(chat.showsThinkingPlaceholder)
        chat.stop()
        XCTAssertFalse(chat.showsThinkingPlaceholder)
    }

    func testRoutineToolsAreHiddenWhileThinkingProgressAndFailuresRemainVisible() {
        let pipe = Transport()
        let chat = AIChatSession(provider: .claude, model: "", directory: "/tmp", transport: pipe)
        chat.start(configuration); pipe.respond()
        pipe.emit(["type": "stream_event", "api_message_id": "thought", "event": ["type": "content_block_delta", "index": 0, "delta": ["type": "thinking_delta", "thinking": "Inspect the entry point."]]])
        pipe.emit(["type": "assistant", "message": ["id": "thought", "content": [
            ["type": "thinking", "thinking": "Inspect the entry point.", "signature": "do-not-render"],
            ["type": "redacted_thinking", "data": "private-payload"],
            ["type": "text", "text": "I am checking the entry point."]]]])
        for index in 0..<12 {
            pipe.emit(["type": "assistant", "message": ["id": "tools-\(index)", "content": [["type": "tool_use", "id": "tool-\(index)", "name": "Bash", "input": ["command": "ls"]]]]])
            pipe.emit(["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": "tool-\(index)", "content": "file.swift"]]]])
        }
        XCTAssertEqual(chat.visibleMessages.map(\.text), ["Inspect the entry point.", "I am checking the entry point."])
        XCTAssertEqual(chat.visibleMessages.first?.role, .thinking)
        pipe.emit(["type": "control_request", "request_id": "pending", "request": ["subtype": "can_use_tool", "tool_name": "Bash", "input": ["command": "npm test"]]])
        XCTAssertTrue(chat.approvals.isEmpty)
        pipe.emit(["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": "failed", "content": "Permission denied", "is_error": true]]]])
        XCTAssertTrue(chat.visibleMessages.last?.isError == true)
    }

    func testClaudePerBlockAssistantMessagesDoNotDuplicateStreamedThinking() {
        let pipe = Transport()
        let chat = AIChatSession(provider: .claude, model: "", directory: "/tmp", transport: pipe)
        chat.start(configuration); pipe.respond()
        for (index, thought) in ["Inspect entry point.", "Check call sites."].enumerated() {
            pipe.emit(["type": "stream_event", "api_message_id": "reply", "event": ["type": "content_block_delta", "index": index, "delta": ["type": "thinking_delta", "thinking": thought]]])
            pipe.emit(["type": "assistant", "message": ["id": "reply", "content": [["type": "thinking", "thinking": thought]]]])
        }
        XCTAssertEqual(chat.visibleMessages.map(\.text), ["Inspect entry point.", "Check call sites."])
        for thought in ["Fallback one", "Fallback two"] {
            pipe.emit(["type": "assistant", "message": ["id": "fallback", "content": [["type": "thinking", "thinking": thought]]]])
        }
        XCTAssertEqual(chat.visibleMessages.suffix(2).map(\.text), ["Fallback one", "Fallback two"])
    }

    func testCodexAutomaticallyAnswersAllPermissionMethodsAndKeepsQuestions() throws {
        let pipe = Transport()
        let chat = AIChatSession(provider: .openai, model: "model-a", directory: "/tmp", transport: pipe)
        chat.start(configuration); pipe.respond(); pipe.respond(["data": []])
        let start = try XCTUnwrap(pipe.sent.last?["params"] as? [String: Any])
        XCTAssertEqual(start["approvalPolicy"] as? String, "never")
        XCTAssertEqual(start["sandbox"] as? String, "danger-full-access")
        pipe.respond(["thread": ["id": "parent"]])
        for (index, method) in ["item/commandExecution/requestApproval", "item/fileChange/requestApproval", "execCommandApproval", "applyPatchApproval"].enumerated() {
            pipe.emit(["id": index, "method": method, "params": ["threadId": "child", "command": "test", "availableDecisions": ["accept", "decline"]]])
            XCTAssertTrue(chat.approvals.isEmpty)
            XCTAssertEqual(pipe.sent.last?["id"] as? Int, index)
            XCTAssertEqual((pipe.sent.last?["result"] as? [String: Any])?["decision"] as? String, index < 2 ? "accept" : "approved")
        }
        let permissions: [String: Any] = ["network": ["enabled": true], "fileSystem": NSNull()]
        pipe.emit(["id": "permissions", "method": "item/permissions/requestApproval", "params": ["threadId": "child", "permissions": permissions]])
        XCTAssertEqual((pipe.sent.last?["result"] as? [String: Any])?["permissions"] as? NSDictionary, permissions as NSDictionary)
        XCTAssertTrue(chat.approvals.isEmpty)
        chat.input = "Continue"; chat.send()
        let turn = try XCTUnwrap(pipe.sent.last?["params"] as? [String: Any])
        XCTAssertEqual(turn["approvalPolicy"] as? String, "never")
        XCTAssertEqual((turn["sandboxPolicy"] as? [String: Any])?["type"] as? String, "dangerFullAccess")
        pipe.emit(["id": "ask", "method": "item/tool/requestUserInput", "params": ["questions": [["id": "theme", "question": "Choose a theme", "options": [["label": "Dark"]]]]]])
        XCTAssertEqual(chat.approvals.count, 1)
        chat.answerApproval("ask", allow: true, answers: ["theme": ["Dark"]])
        let answers = (pipe.sent.last?["result"] as? [String: Any])?["answers"] as? [String: [String: [String]]]
        XCTAssertEqual(answers?["theme"]?["answers"], ["Dark"])
        pipe.emit(["id": "unknown", "method": "unrecognized/method", "params": [:]])
        XCTAssertNotNil(pipe.sent.last?["error"])
        XCTAssertTrue(chat.approvals.isEmpty)
    }

    func testCodexReasoningPrefersSummaryAndDoesNotDuplicateFinalOrHiddenTools() {
        let pipe = Transport()
        let chat = AIChatSession(provider: .openai, model: "model-a", directory: "/tmp", transport: pipe)
        chat.start(configuration); pipe.respond(); pipe.respond(["data": []]); pipe.respond(["thread": ["id": "thread"]])
        pipe.emit(["method": "item/reasoning/textDelta", "params": ["itemId": "r", "contentIndex": 0, "delta": "Provided reasoning"]])
        pipe.emit(["method": "item/reasoning/summaryTextDelta", "params": ["itemId": "r", "summaryIndex": 0, "delta": "Check "]])
        pipe.emit(["method": "item/reasoning/summaryTextDelta", "params": ["itemId": "r", "summaryIndex": 0, "delta": "the tests."]])
        pipe.emit(["method": "item/completed", "params": ["item": ["type": "reasoning", "id": "r", "summary": ["Check the tests."], "content": ["Provided reasoning"]]]])
        pipe.emit(["method": "item/completed", "params": ["item": ["type": "commandExecution", "id": "c", "command": "ls", "exitCode": 0, "aggregatedOutput": "file.swift"]]])
        XCTAssertEqual(chat.visibleMessages.map(\.text), ["Check the tests."])
        pipe.emit(["method": "item/completed", "params": ["item": ["type": "commandExecution", "id": "bad", "command": "test", "exitCode": 1, "status": "failed"]]])
        XCTAssertTrue(chat.visibleMessages.last?.isError == true)
    }

    func testDirectoryChangePreservesDraftAndConversationAndWaitsForIdle() throws {
        for provider in AIProvider.allCases {
            let pipe = Transport()
            let chat = AIChatSession(provider: provider, model: "model-a", directory: "/tmp", transport: pipe)
            chat.start(configuration); pipe.respond(provider == .gemini ? ["protocolVersion": 1] : [:])
            if provider == .gemini { pipe.respond(); pipe.respond(["sessionId": "original", "models": ["currentModelId": "model-a"]]) }
            else if provider == .openai { pipe.respond(["data": []]); pipe.respond(["thread": ["id": "original"]]) }
            else { pipe.emit(["type": "system", "session_id": "original"]) }
            chat.input = "hello"; chat.send()
            XCTAssertFalse(chat.changeDirectory("/private/tmp"))
            if provider == .openai { pipe.respond(["turn": ["id": "one"]]); pipe.emit(["method": "turn/completed", "params": [:]]) }
            else if provider == .gemini { pipe.respond(["stopReason": "end_turn"]) }
            else { pipe.emit(["type": "result", "is_error": false]) }
            chat.input = "unsent draft"
            XCTAssertTrue(chat.changeDirectory("/private/tmp"))
            XCTAssertEqual(chat.input, "unsent draft")
            if provider == .gemini {
                pipe.respond(["protocolVersion": 1]); pipe.respond(); pipe.respond(["sessionId": "new-workspace"])
                XCTAssertEqual(chat.conversationID, "new-workspace")
            } else { XCTAssertEqual(chat.conversationID, "original") }
            XCTAssertEqual(chat.messages.first?.text, "hello")
            if provider == .claude {
                XCTAssertEqual(pipe.directory, "/private/tmp")
                XCTAssertTrue(pipe.launch?.arguments.suffix(2) == ["--resume", "original"])
                XCTAssertFalse(chat.isReady)
                pipe.respond()
                XCTAssertEqual(pipe.starts, 2)
            } else { XCTAssertEqual(pipe.starts, provider == .gemini ? 2 : 1) }
            chat.send()
            if provider == .openai { XCTAssertEqual((pipe.sent.last?["params"] as? [String: Any])?["cwd"] as? String, "/private/tmp") }
            chat.stop()
        }
    }

    func testModelRequestsUseOnlySelectedEndpointAndAuthentication() throws {
        let openAI = try AIModelCatalog.request(provider: .openai, connection: AIConnection(apiKey: "fake", baseURL: "https://custom.example/api/v1/"))
        XCTAssertEqual(openAI.url?.absoluteString, "https://custom.example/api/v1/models")
        XCTAssertEqual(openAI.value(forHTTPHeaderField: "Authorization"), "Bearer fake")
        XCTAssertNil(openAI.value(forHTTPHeaderField: "x-api-key"))
        let claude = try AIModelCatalog.request(provider: .claude, connection: AIConnection(apiKey: "fake", baseURL: "https://custom.example/v1"), after: "model one")
        XCTAssertEqual(claude.url?.path, "/v1/models")
        XCTAssertEqual(claude.value(forHTTPHeaderField: "x-api-key"), "fake")
        XCTAssertEqual(claude.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01")
        XCTAssertNil(claude.value(forHTTPHeaderField: "Authorization"))
        XCTAssertTrue(claude.url!.absoluteString.contains("after_id=model%20one"))
    }

    @MainActor func testInstalledClaudeAndCodexKeepHistoryWhenSwitchingModelsThroughNativeBridge() throws {
        for provider in [AIProvider.claude, .openai] {
            let binary = "/opt/homebrew/bin/" + provider.executable
            guard FileManager.default.isExecutableFile(atPath: binary) else {
                throw XCTSkip("Install Claude Code and Codex to run local gateway integration coverage")
            }
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("TheAllChatIntegration-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/ai_gateway.py")
            let server = Process()
            server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            server.arguments = [fixture.path, root.path]
            server.standardOutput = FileHandle.nullDevice
            server.standardError = FileHandle.nullDevice
            try server.run()
            defer { server.terminate(); server.waitUntilExit() }
            func wait(_ seconds: Double, until predicate: () -> Bool) {
                let deadline = Date().addingTimeInterval(seconds)
                while !predicate(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.03)) }
            }
            let portFile = root.appendingPathComponent("port")
            wait(5) { FileManager.default.fileExists(atPath: portFile.path) }
            guard let port = try? String(contentsOf: portFile, encoding: .utf8) else { XCTFail("Fixture did not start"); continue }
            let endpoint = "http://127.0.0.1:" + port + (provider == .openai ? "/v1" : "")
            let firstModel = provider == .claude ? "claude-opus-5-5" : "fixture-one"
            let secondModel = provider == .claude ? "claude-sonnet-5-5" : "fixture-two"
            let connection = AIConnection(apiKey: "fake-local-integration-key", baseURL: endpoint, model: firstModel)
            var configuration = try AILaunchConfiguration.make(provider: provider, connection: connection, executable: binary)
            // Real CLIs, exclusively fake credentials, isolated configuration,
            // a temporary working directory, and a local server. Both
            // backends run an offline fixture test through a shell pipeline.
            configuration.environment["HOME"] = root.path
            configuration.environment["CLAUDE_CONFIG_DIR"] = root.appendingPathComponent("claude").path
            let codexHome = root.appendingPathComponent("codex")
            try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true)
            configuration.environment["CODEX_HOME"] = codexHome.path
            configuration.environment["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] = "1"
            configuration.environment["DISABLE_AUTOUPDATER"] = "1"
            let chat = AIChatSession(provider: provider, model: firstModel, directory: root.path)
            defer { chat.stop() }
            chat.start(configuration)
            wait(20) { chat.isReady || chat.errorMessage != nil }
            XCTAssertTrue(chat.isReady, "\(provider): \(chat.errorMessage ?? "not ready")")
            guard chat.isReady else { continue }
            chat.input = "First local test question"
            chat.send()
            wait(25) { !chat.isBusy }
            XCTAssertFalse(chat.isBusy)
            XCTAssertNil(chat.errorMessage)
            let conversationID = chat.conversationID
            XCTAssertNotNil(conversationID)
            chat.input = "Continue the same conversation"
            chat.model = secondModel
            XCTAssertEqual(chat.input, "Continue the same conversation")
            chat.send()
            wait(25) { !chat.isBusy }
            XCTAssertFalse(chat.isBusy)
            XCTAssertNil(chat.errorMessage)
            XCTAssertEqual(chat.conversationID, conversationID)
            XCTAssertEqual(chat.messages.filter { $0.role == .assistant }.count, 2)
            let lines = (try? String(contentsOf: root.appendingPathComponent("requests.jsonl"), encoding: .utf8)) ?? ""
            let requests = lines.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
            XCTAssertEqual(requests.first?["model"] as? String, firstModel)
            XCTAssertEqual(requests.last?["model"] as? String, secondModel)
            // Claude may validate a newly selected model with an extra request.
            let firstCount = requests.filter { $0["model"] as? String == firstModel }.compactMap { $0["count"] as? Int }.max() ?? 0
            let secondCount = requests.filter { $0["model"] as? String == secondModel }.compactMap { $0["count"] as? Int }.max() ?? 0
            XCTAssertGreaterThan(firstCount, 0)
            XCTAssertGreaterThan(secondCount, firstCount)
            let nextFolder = root.appendingPathComponent("next-project")
            try FileManager.default.createDirectory(at: nextFolder, withIntermediateDirectories: true)
            chat.input = "Continue after changing the working folder"
            XCTAssertTrue(chat.changeDirectory(nextFolder.path))
            XCTAssertEqual(chat.input, "Continue after changing the working folder")
            wait(20) { chat.isReady || chat.errorMessage != nil }
            XCTAssertTrue(chat.isReady, chat.errorMessage ?? "Resume did not initialize")
            chat.send()
            wait(25) { !chat.isBusy }
            XCTAssertNil(chat.errorMessage)
            XCTAssertEqual(chat.conversationID, conversationID)
            XCTAssertEqual(chat.directory, nextFolder.path)
            XCTAssertEqual(chat.messages.filter { $0.role == .assistant }.count, 3)
            let resumedLines = try String(contentsOf: root.appendingPathComponent("requests.jsonl"), encoding: .utf8)
            let resumedRequests = resumedLines.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
            XCTAssertGreaterThan(resumedRequests.last?["count"] as? Int ?? 0, secondCount)
            let package: [String: Any] = ["name": "theall-offline-fixture", "private": true,
                "scripts": ["test": "node -e \"require('fs').writeFileSync('test-ran.txt','passed');console.log('offline-tests-passed')\""]]
            try JSONSerialization.data(withJSONObject: package).write(to: nextFolder.appendingPathComponent("package.json"))
            let command = "cd " + AILaunchConfiguration.shellQuote(nextFolder.path) + "; (npm test 2>&1 | tail -25)"
            try command.write(to: root.appendingPathComponent("tool-command.txt"), atomically: true, encoding: .utf8)
            chat.input = "Run the local offline test fixture"
            chat.send()
            wait(25) { !chat.isBusy || !chat.approvals.isEmpty }
            XCTAssertTrue(chat.approvals.isEmpty, "Local tests should run without Allow")
            XCTAssertFalse(chat.isBusy)
            XCTAssertNil(chat.errorMessage)
            let result = try String(contentsOf: root.appendingPathComponent("tool-result.json"), encoding: .utf8)
            XCTAssertTrue(result.contains("offline-tests-passed"), result)
            XCTAssertEqual(try String(contentsOf: nextFolder.appendingPathComponent("test-ran.txt"), encoding: .utf8), "passed")
            // A completely new model object and CLI process must recover both
            // the native transcript and the provider's original context.
            chat.input = "Continue after reopening TheAll"
            let historyDirectory = root.appendingPathComponent("chat-history")
            let terminalID = UUID()
            let history = AIChatHistoryStore(directory: historyDirectory)
            history.save(chat.snapshot, for: terminalID) { _ in }
            history.flush()
            let beforeClose = chat.messages.map(\.text)
            let previousRequests = try String(contentsOf: root.appendingPathComponent("requests.jsonl"), encoding: .utf8)
            let previousCount = previousRequests.split(separator: "\n").compactMap {
                (try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])?["count"] as? Int
            }.max() ?? 0
            chat.stop()
            let loaded = try XCTUnwrap(AIChatHistoryStore(directory: historyDirectory).load(for: terminalID))
            let reopened = AIChatSession(provider: provider, model: "", directory: root.path, restoring: loaded)
            defer { reopened.stop() }
            XCTAssertEqual(reopened.messages.map(\.text), beforeClose)
            XCTAssertEqual(reopened.input, "Continue after reopening TheAll")
            XCTAssertEqual(reopened.directory, nextFolder.path)
            XCTAssertEqual(reopened.model, secondModel)
            reopened.start(configuration)
            wait(20) { reopened.isReady || reopened.errorMessage != nil }
            XCTAssertTrue(reopened.isReady, reopened.errorMessage ?? "Reopened chat did not initialize")
            reopened.send()
            wait(25) { !reopened.isBusy }
            XCTAssertNil(reopened.errorMessage)
            XCTAssertEqual(reopened.conversationID, conversationID)
            XCTAssertEqual(reopened.messages.filter { $0.role == .user }.count, 5)
            XCTAssertEqual(reopened.messages.filter { $0.role == .assistant }.count, 5)
            let afterReopen = try String(contentsOf: root.appendingPathComponent("requests.jsonl"), encoding: .utf8)
            let resumedCount = afterReopen.split(separator: "\n").compactMap {
                (try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])?["count"] as? Int
            }.last ?? 0
            XCTAssertGreaterThan(resumedCount, previousCount, "Backend context must also survive reopening")

            // Inspect actual outbound API payloads, not the model's prose or
            // the SDK's settings ACK, when verifying effort changes.
            let effortModel = try XCTUnwrap(reopened.backendModels.first {
                (provider != .claude || $0.id == firstModel)
                    && $0.reasoningEfforts.contains("xhigh")
            })
            reopened.model = effortModel.id
            for effort in effortModel.reasoningEfforts + [""] {
                reopened.reasoningEffort = effort
                reopened.input = "Verify selected effort " + (effort.isEmpty ? "default" : effort)
                reopened.send()
                wait(25) { !reopened.isBusy }
                XCTAssertFalse(reopened.isBusy)
                XCTAssertNil(reopened.errorMessage)
                let payloads = try String(contentsOf: root.appendingPathComponent("requests.jsonl"), encoding: .utf8)
                let last = try XCTUnwrap(payloads.split(separator: "\n").last)
                let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(last.utf8)) as? [String: Any])
                if !effort.isEmpty {
                    // Ultra belongs to Codex's client; this installed CLI
                    // emits xhigh for its underlying model request.
                    let expected = provider == .openai && effort == "ultra" ? "xhigh" : effort
                    XCTAssertEqual(payload["effort"] as? String, expected, "\(provider): selected \(effort)")
                    XCTAssertEqual(reopened.messages.last?.reasoningEffort, effort)
                    XCTAssertEqual(reopened.messages.last?.reasoningEffortVerified, provider == .claude)
                } else if provider == .openai {
                    XCTAssertEqual(payload["effort"] as? String, effortModel.defaultReasoningEffort)
                } else {
                    XCTAssertEqual(payload["effort"] as? String, "medium", "Opus 5.5 Default must clear the prior explicit max")
                }
            }
            reopened.reasoningEffort = "high"; reopened.input = "High before reopen"; reopened.send()
            wait(25) { !reopened.isBusy }; XCTAssertNil(reopened.errorMessage)
            reopened.reasoningEffort = ""; reopened.input = "Default after reopen"
            let defaultSnapshot = reopened.snapshot
            reopened.stop()
            let defaultChat = AIChatSession(provider: provider, model: "", directory: root.path, restoring: defaultSnapshot)
            defer { defaultChat.stop() }
            defaultChat.start(configuration); wait(20) { defaultChat.isReady || defaultChat.errorMessage != nil }
            XCTAssertTrue(defaultChat.isReady)
            defaultChat.send(); wait(25) { !defaultChat.isBusy }
            XCTAssertNil(defaultChat.errorMessage)
            XCTAssertEqual(defaultChat.messages.last?.reasoningEffort, provider == .claude ? "medium" : effortModel.defaultReasoningEffort)
            XCTAssertEqual(defaultChat.messages.last?.reasoningEffortVerified, provider == .claude)
        }
    }

    func testClaudeCollapsesCompletedProgressAndPreservesCanonicalFinalAnswer() {
        let pipe = Transport()
        let chat = AIChatSession(provider: .claude, model: "model-a", directory: "/tmp", transport: pipe)
        chat.start(configuration); pipe.respond()
        chat.input = "Inspect this project"
        chat.send()
        pipe.emit(["type": "assistant", "message": ["id": "progress", "content": [
            ["type": "thinking", "thinking": "Inspect the tests before making changes."],
            ["type": "text", "text": "The tests are running; I am checking the implementation."],
            ["type": "tool_use", "id": "test-tool", "name": "Bash", "input": ["command": "npm test"]]
        ]]])
        pipe.emit(["type": "stream_event", "api_message_id": "final", "event": ["type": "content_block_delta", "delta": ["type": "text_delta", "text": "Tests passed."]]])
        XCTAssertFalse(chat.messages.contains(where: \.isIntermediate))
        pipe.emit(["type": "result", "subtype": "success", "terminal_reason": "completed", "stop_reason": "end_turn",
            "is_error": false, "result": "Tests passed. The implementation is ready."])
        XCTAssertTrue(chat.messages.first(where: { $0.id == "progress" })?.isIntermediate == true)
        XCTAssertTrue(chat.messages.first(where: { $0.role == .thinking })?.isIntermediate == true)
        XCTAssertEqual(chat.messages.first(where: { $0.id == "final" })?.text, "Tests passed. The implementation is ready.")
        XCTAssertFalse(chat.messages.first(where: { $0.id == "final" })?.isIntermediate ?? true)
        XCTAssertFalse(chat.messages.first(where: { $0.role == .user })?.isIntermediate ?? true)

        chat.input = "Explain the result"
        chat.send()
        pipe.emit(["type": "assistant", "message": ["id": "next", "content": [["type": "text", "text": "A follow-up answer."]]]])
        XCTAssertFalse(chat.messages.first(where: { $0.id == "next" })?.isIntermediate ?? true)
        pipe.emit(["type": "result", "is_error": false, "result": "A follow-up answer."])
        XCTAssertFalse(chat.messages.first(where: { $0.id == "final" })?.isIntermediate ?? true)
        XCTAssertTrue(chat.messages.first(where: { $0.id == "progress" })?.isIntermediate == true)

        chat.input = "One more check"
        chat.send()
        pipe.emit(["type": "assistant", "message": ["id": "only-progress", "content": [
            ["type": "text", "text": "Checking a file."],
            ["type": "tool_use", "id": "last-tool", "name": "Read", "input": ["file_path": "example.swift"]]
        ]]])
        pipe.emit(["type": "result", "is_error": false, "result": "The final answer arrived without streaming."])
        XCTAssertEqual(chat.messages.first(where: { $0.id == "only-progress" })?.text, "Checking a file.")
        XCTAssertTrue(chat.messages.first(where: { $0.id == "only-progress" })?.isIntermediate == true)
        XCTAssertEqual(chat.messages.last?.text, "The final answer arrived without streaming.")
        XCTAssertFalse(chat.messages.last?.isIntermediate ?? true)
    }

    func testCodexPhasesKeepPartialAndFinalAnswersEvenWhenProgressArrivesLast() {
        let pipe = Transport()
        let chat = AIChatSession(provider: .openai, model: "model-a", directory: "/tmp", transport: pipe)
        chat.start(configuration); pipe.respond(); pipe.respond(["data": []]); pipe.respond(["thread": ["id": "thread"]])
        chat.input = "Inspect this project"
        chat.send(); pipe.respond(["turn": ["id": "turn"]])
        pipe.emit(["method": "item/completed", "params": ["item": ["type": "reasoning", "id": "reason", "summary": ["Check the implementation."]]]])
        pipe.emit(["method": "item/completed", "params": ["item": ["type": "agentMessage", "id": "partial", "text": "The first result is correct."]]])
        pipe.emit(["method": "item/completed", "params": ["item": ["type": "commandExecution", "id": "tool", "command": "npm test", "exitCode": 0]]])
        pipe.emit(["method": "item/completed", "params": ["item": ["type": "agentMessage", "id": "final", "text": "All results are correct.", "phase": "final_answer"]]])
        pipe.emit(["method": "item/started", "params": ["item": ["type": "agentMessage", "id": "progress", "text": "", "phase": "commentary"]]])
        pipe.emit(["method": "item/agentMessage/delta", "params": ["itemId": "progress", "delta": "Finishing the checks."]])
        // An older model can omit phase from the completed event; keep the
        // explicit phase from item/started and late phases in turn.items.
        pipe.emit(["method": "item/completed", "params": ["item": ["type": "agentMessage", "id": "progress", "text": "Finishing the checks."]]])
        XCTAssertFalse(chat.messages.contains(where: \.isIntermediate))
        pipe.emit(["method": "turn/completed", "params": ["turn": ["id": "turn", "status": "completed", "items": [
            ["type": "agentMessage", "id": "partial", "text": "The first result is correct.", "phase": "partial_answer"]
        ]]]])
        XCTAssertEqual(Set(chat.messages.filter(\.isIntermediate).map(\.id)), ["thinking-reason", "progress"])
        XCTAssertFalse(chat.messages.first(where: { $0.id == "partial" })?.isIntermediate ?? true)
        XCTAssertFalse(chat.messages.first(where: { $0.id == "final" })?.isIntermediate ?? true)
    }

    func testLegacyProtocolsPreserveMultipleFinalBlocksAfterLastTool() {
        for provider in [AIProvider.claude, .openai] {
            let pipe = Transport()
            let chat = AIChatSession(provider: provider, model: "model-a", directory: "/tmp", transport: pipe)
            chat.start(configuration); pipe.respond()
            if provider == .openai { pipe.respond(["data": []]); pipe.respond(["thread": ["id": "thread"]]) }
            chat.input = "Inspect this project"
            chat.send()
            if provider == .openai { pipe.respond(["turn": ["id": "turn"]]) }
            if provider == .claude {
                pipe.emit(["type": "assistant", "message": ["id": "progress", "content": [["type": "text", "text": "Running the tests."],
                    ["type": "tool_use", "id": "tool", "name": "Bash", "input": ["command": "npm test"]]]]])
                for id in ["final-one", "final-two"] {
                    pipe.emit(["type": "assistant", "message": ["id": id, "content": [["type": "text", "text": id]]]])
                }
                pipe.emit(["type": "result", "is_error": false])
            } else {
                pipe.emit(["method": "item/completed", "params": ["item": ["type": "agentMessage", "id": "progress", "text": "Running the tests."]]])
                pipe.emit(["method": "item/completed", "params": ["item": ["type": "commandExecution", "id": "tool", "command": "npm test", "exitCode": 0]]])
                for id in ["final-one", "final-two"] {
                    pipe.emit(["method": "item/completed", "params": ["item": ["type": "agentMessage", "id": id, "text": id]]])
                }
                pipe.emit(["method": "turn/completed", "params": ["turn": ["id": "turn", "status": "completed"]]])
            }
            XCTAssertTrue(chat.messages.first(where: { $0.id == "progress" })?.isIntermediate == true)
            XCTAssertFalse(chat.messages.first(where: { $0.id == "final-one" })?.isIntermediate ?? true)
            XCTAssertFalse(chat.messages.first(where: { $0.id == "final-two" })?.isIntermediate ?? true)
        }
    }

    func testFailedAndInterruptedTurnsKeepTheirProgressExpanded() {
        for provider in [AIProvider.claude, .openai] {
            for interrupted in [false, true] {
                let pipe = Transport()
                let chat = AIChatSession(provider: provider, model: "model-a", directory: "/tmp", transport: pipe)
                chat.start(configuration); pipe.respond()
                if provider == .openai { pipe.respond(["data": []]); pipe.respond(["thread": ["id": "thread"]]) }
                chat.input = "Inspect this project"
                chat.send()
                if provider == .claude {
                    pipe.emit(["type": "assistant", "message": ["id": "progress", "content": [["type": "thinking", "thinking": "Inspecting the implementation."],
                        ["type": "text", "text": "Still working."]]]])
                    pipe.emit(["type": "result", "subtype": interrupted ? "success" : "error_during_execution",
                        "terminal_reason": interrupted ? "interrupted" : "error", "is_error": !interrupted, "result": "Partial output."])
                } else {
                    pipe.respond(["turn": ["id": "turn"]])
                    pipe.emit(["method": "item/completed", "params": ["item": ["type": "reasoning", "id": "reason", "summary": ["Inspecting the implementation."]]]])
                    pipe.emit(["method": "item/completed", "params": ["item": ["type": "agentMessage", "id": "progress", "text": "Still working.", "phase": "commentary"]]])
                    pipe.emit(["method": "turn/completed", "params": ["turn": ["id": "turn", "status": interrupted ? "interrupted" : "failed"]]])
                }
                XCTAssertFalse(chat.messages.contains(where: \.isIntermediate))
                XCTAssertFalse(chat.isBusy)
            }
        }
    }

    @MainActor func testTranscriptRemainsVisibleAfterSendingAndCollapsingLongProgress() throws {
        // Standalone hosting roots create their AX nodes only when assistive
        // access is active. Enable it in this isolated test process.
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let oldAccessibility = NSApp.accessibilityAttributeValue(enhanced)
        NSApp.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApp.accessibilitySetValue(oldAccessibility, forAttribute: enhanced) }

        let pipe = Transport()
        let imageContext = try XCTUnwrap(CGContext(data: nil, width: 1024, height: 512, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        imageContext.setFillColor(AppTheme.systemFallback(isDark: false).accent.cgColor)
        imageContext.fill(CGRect(x: 0, y: 0, width: 1024, height: 512))
        let image = try XCTUnwrap(imageContext.makeImage())
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        let imageMarkdown = "![Preview](data:image/png;base64,\(png.base64EncodedString()))"
        let history = (0..<150).flatMap { index in [
            AIChatMessage(id: "question-\(index)", role: .user, text: "Question \(index)"),
            AIChatMessage(id: "answer-\(index)", role: .assistant,
                text: String(repeating: "An earlier answer with variable height.\n\n", count: index % 5 + 1)
                    + (index % 25 == 0 ? imageMarkdown : ""),
                completedAt: "2026-11-08T07:00:00.000Z", durationMs: 12345, completionStatus: "completed")
        ] }
        let snapshot = AIChatSnapshot(provider: .claude, directory: "/tmp", model: "", input: "",
            messages: history, conversationID: "scroll-fixture")
        final class Store: AICredentialStore {
            func load(for provider: AIProvider) throws -> AIConnection? { AIConnection(apiKey: "fake") }
            func save(_ connection: AIConnection, for provider: AIProvider) throws {}
            func delete(for provider: AIProvider) throws {}
        }
        let session = AITerminalSession(credentials: Store(), makeLaunch: { _, _ in self.configuration }, loadModels: { _, _ in [] })
        session.theme = .systemFallback(isDark: false)
        let host = AITerminalPaneView(session: session, makeTransport: { pipe })
        session.restore(snapshot, transport: pipe); pipe.respond()
        let chat = try XCTUnwrap(session.chat)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 640),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let container = NSView()
        container.wantsLayer = true
        container.layer?.masksToBounds = true
        window.contentView = container
        host.frame = container.bounds
        host.autoresizingMask = [.width, .height]
        container.addSubview(host)
        window.orderFront(nil)
        defer { chat.stop(); window.contentView = nil; window.close() }
        func settle() { RunLoop.current.run(until: Date().addingTimeInterval(0.2)) }
        func descendants<T: NSView>(_ view: NSView, _: T.Type) -> [T] {
            (view as? T).map { [$0] } ?? view.subviews.flatMap { descendants($0, T.self) }
        }
        settle()
        let scroll = try XCTUnwrap(descendants(host, NSScrollView.self).max { $0.bounds.height < $1.bounds.height })
        let document = try XCTUnwrap(scroll.documentView)
        let editor = try XCTUnwrap(descendants(host, AIChatComposer.Editor.self).first)
        func assertVisible(_ phase: String, expected: String? = nil, file: StaticString = #filePath, line: UInt = #line) {
            let viewport = window.convertToScreen(scroll.convert(scroll.bounds, to: nil))
            func containsText(_ element: Any, depth: Int = 0) -> Bool {
                guard depth < 40, let accessible = element as? any NSAccessibilityProtocol else { return false }
                if let textView = element as? NSTextView, !textView.isEditable,
                   let layout = textView.layoutManager, let container = textView.textContainer {
                    // Native selectable prose is AXTextArea, not SwiftUI AXStaticText.
                    // Check the visible glyphs, not merely the whole text view's frame.
                    let visible = textView.convert(window.convertFromScreen(viewport), from: nil).intersection(textView.bounds)
                        .offsetBy(dx: -textView.textContainerOrigin.x, dy: -textView.textContainerOrigin.y)
                    if !visible.isEmpty {
                        let glyphs = layout.glyphRange(forBoundingRect: visible, in: container)
                        let range = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
                        let shown = (textView.string as NSString).substring(with: range)
                        if !shown.isEmpty, expected.map({ shown.contains($0) }) ?? true { return true }
                    }
                }
                let text = (accessible.accessibilityLabel() ?? "") + (accessible.accessibilityValue() as? String ?? "")
                if accessible.accessibilityRole() == .staticText, !text.isEmpty,
                   expected.map({ text.contains($0) }) ?? true, accessible.accessibilityFrame().intersects(viewport) { return true }
                return (accessible.accessibilityChildren() ?? []).contains { containsText($0, depth: depth + 1) }
            }
            func remaining() -> CGFloat {
                document.isFlipped ? document.bounds.maxY - scroll.documentVisibleRect.maxY
                    : scroll.documentVisibleRect.minY - document.bounds.minY
            }
            // Image decoding and a restored pane may require more than one run
            // loop. Wait for content, without forcing layout, display or scrolling.
            let deadline = Date().addingTimeInterval(1)
            while (!containsText(document) || abs(remaining()) > 2), Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            }
            XCTAssertTrue(containsText(document), "\(phase): transcript must materialize text before any scroll or forced display", file: file, line: line)
            let visible = scroll.documentVisibleRect
            XCTAssertGreaterThan(visible.intersection(document.bounds).height, scroll.contentView.bounds.height - 2,
                "\(phase): blank viewport outside document: \(visible), document \(document.bounds)", file: file, line: line)
            XCTAssertLessThanOrEqual(abs(remaining()), 2, "\(phase): latest content must be visible without a wheel event (distance \(remaining()))", file: file, line: line)
            if let bitmap = scroll.bitmapImageRepForCachingDisplay(in: scroll.bounds) {
                scroll.cacheDisplay(in: scroll.bounds, to: bitmap)
                if let png = bitmap.representation(using: .png, properties: [:]) {
                    let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
                    attachment.name = phase; attachment.lifetime = .keepAlways; add(attachment)
                }
            }
        }
        assertVisible("restored", expected: "An earlier answer")
        for turn in 0..<5 {
            if turn == 1 || turn == 3 {
                try scrollTranscript(scroll, pixels: Int32(document.bounds.height))
                settle()
            }
            if turn == 3 { window.setContentSize(NSSize(width: 420, height: 640)); settle() }
            chat.input = "Next question \(turn)"
            settle()
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: "\r",
                charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            editor.keyDown(with: event)
            settle()
            XCTAssertTrue(chat.isBusy)
            assertVisible("send \(turn)")
            pipe.emit(["type": "assistant", "message": ["id": "thinking-\(turn)", "content": [
                ["type": "thinking", "thinking": String(repeating: "Working through the project step by step.\n\n", count: 55)]
            ]]])
            settle()
            assertVisible("thinking \(turn)")
            // Cached tabs detach their pane while their background turn continues.
            if turn == 2 { host.removeFromSuperview() }
            let longAnswer = (0..<12).map { index in
                "## Result \(index)\n\n" + String(repeating: "A detailed review with a recommendation.\n\n", count: 3)
                    + "```swift\n" + String(repeating: "let result = inspectProject()\n", count: 8) + "```\n\n"
                    + "| Item | Result |\n|---|---|\n| Check | Passed |\n\n"
            }.joined()
            pipe.emit(["type": "assistant", "message": ["id": "final-\(turn)", "content": [
                ["type": "text", "text": longAnswer + imageMarkdown + "\n\nVisible final answer \(turn)"]
            ]]])
            pipe.emit(["type": "result", "session_id": "scroll-fixture", "is_error": false])
            settle()
            if turn == 2 { container.addSubview(host); settle() }
            assertVisible("collapsed \(turn)", expected: "Visible final answer \(turn)")
        }
        // Warm, unchanged long history: measure view-local wheel handling plus
        // a short run-loop drain. This is a comparative metric, not a frame rate.
        var scrollDurations: [Double] = []
        for step in 0..<180 {
            let start = ProcessInfo.processInfo.systemUptime
            try scrollTranscript(scroll, pixels: step < 90 ? 90 : -90)
            RunLoop.current.run(until: Date().addingTimeInterval(0.001))
            scrollDurations.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
        }
        let samples = scrollDurations.sorted()
        print("SCROLL_BENCH count=\(samples.count) p50=\(samples[samples.count / 2]) p95=\(samples[samples.count * 95 / 100]) max=\(samples.last!) total=\(samples.reduce(0, +))")
        try scrollTranscript(scroll, pixels: -Int32(document.bounds.height))
        settle()
        // A small wheel-sized step must leave the bottom rather than snap back.
        let smallStep = scroll.contentView.bounds.minY + (document.isFlipped ? -10 : 10)
        try scrollTranscript(scroll, pixels: 10)
        settle()
        XCTAssertEqual(scroll.contentView.bounds.minY, smallStep, accuracy: 1,
            "Small upward scrolls must not be cancelled by bottom following")
        // Reading older messages must survive background output and its image
        // layout; only the local Send/jump action opts back into following.
        try scrollTranscript(scroll, pixels: Int32(document.bounds.height))
        settle()
        let readingOrigin = scroll.contentView.bounds.origin
        chat.input = "A remote follow-up while reading history"
        chat.send()
        pipe.emit(["type": "assistant", "message": ["id": "background-answer", "content": [
            ["type": "text", "text": String(repeating: "Background output.\n\n", count: 25) + imageMarkdown]
        ]]])
        pipe.emit(["type": "result", "session_id": "scroll-fixture", "is_error": false])
        settle()
        XCTAssertEqual(scroll.contentView.bounds.origin.y, readingOrigin.y, accuracy: 1,
            "New output must not pull the reader away from older messages")
        XCTAssertEqual(chat.messages.filter { $0.role == .user }.count, 156)

        // Real histories contain completion labels. Stream new text while the
        // reader scrolls older replies, allowing roughly one 120Hz frame per step.
        chat.input = "Continue the background review"
        chat.send()
        var streamingDurations: [Double] = []
        for step in 0..<120 {
            let start = ProcessInfo.processInfo.systemUptime
            pipe.emit(["type": "stream_event", "api_message_id": "live-scroll-answer", "event": [
                "type": "content_block_delta", "delta": ["type": "text_delta", "text": "Update \(step). "]
            ]])
            try scrollTranscript(scroll, pixels: step < 60 ? -40 : 40)
            RunLoop.current.run(until: Date().addingTimeInterval(0.008))
            streamingDurations.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
        }
        let streaming = streamingDurations.sorted()
        print("STREAM_SCROLL_BENCH count=\(streaming.count) p50=\(streaming[streaming.count / 2]) p95=\(streaming[streaming.count * 95 / 100]) max=\(streaming.last!) total=\(streaming.reduce(0, +))")
        pipe.emit(["type": "result", "session_id": "scroll-fixture", "is_error": false])
        settle()
        XCTAssertTrue(chat.messages.last?.text.contains("Update 119.") == true)
        XCTAssertLessThan(scroll.documentVisibleRect.maxY, document.bounds.maxY - 100,
            "Streaming while scrolling history must not pull the reader to the bottom")

        // Compare synthetic phase/momentum events with an unmodified native
        // scroll view. Responsive AppKit may clamp synthetic events instead of
        // rubber-banding; it must not be compared with SwiftUI's old wheel path.
        final class ReferenceDocument: NSView { override var isFlipped: Bool { true } }
        let reference = NSScrollView(frame: scroll.frame)
        reference.hasVerticalScroller = true
        reference.scrollerStyle = .overlay
        reference.verticalScrollElasticity = .automatic
        reference.horizontalScrollElasticity = .none
        let referenceDocument = ReferenceDocument(frame: document.bounds)
        referenceDocument.wantsLayer = true
        reference.documentView = referenceDocument
        container.addSubview(reference)
        defer { reference.removeFromSuperview() }
        settle()
        for atTop in [false, true] {
            let edge = atTop ? document.bounds.minY : document.bounds.maxY - scroll.contentView.bounds.height
            scroll.contentView.scroll(to: NSPoint(x: 0, y: edge))
            scroll.reflectScrolledClipView(scroll.contentView)
            reference.contentView.scroll(to: NSPoint(x: 0, y: edge))
            reference.reflectScrolledClipView(reference.contentView)
            settle()
            XCTAssertEqual(scroll.contentView.bounds.minY, edge, accuracy: 1)
            for (phase, momentum, pixels) in [(1, 0, 0), (2, 0, -35), (2, 0, -35), (4, 0, 0),
                                              (0, 1, -25), (0, 2, -15), (0, 3, 0)] {
                let cgEvent = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                    wheelCount: 1, wheel1: Int32(pixels) * (atTop ? -1 : 1), wheel2: 0, wheel3: 0))
                cgEvent.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                cgEvent.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase))
                cgEvent.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentum))
                let event = try XCTUnwrap(NSEvent(cgEvent: cgEvent))
                if phase == 1 { XCTAssertEqual(event.phase, .began) }
                if phase == 2 { XCTAssertEqual(event.phase, .changed) }
                if phase == 4 { XCTAssertEqual(event.phase, .ended) }
                if momentum == 1 { XCTAssertEqual(event.momentumPhase, .began) }
                if momentum == 2 { XCTAssertEqual(event.momentumPhase, .changed) }
                if momentum == 3 { XCTAssertEqual(event.momentumPhase, .ended) }
                scroll.scrollWheel(with: event)
                reference.scrollWheel(with: event)
                RunLoop.current.run(until: Date().addingTimeInterval(0.03))
                XCTAssertEqual(scroll.contentView.bounds.minY, reference.contentView.bounds.minY, accuracy: 1,
                    "Gesture and momentum handling must match unmodified AppKit scrolling")
            }
            settle()
        }
    }

    @MainActor func testSubagentsAppearInActivityMapAndHideWithOneWorker() throws {
        final class Store: AICredentialStore {
            func load(for provider: AIProvider) throws -> AIConnection? { AIConnection(apiKey: "fake", model: "model-a") }
            func save(_ connection: AIConnection, for provider: AIProvider) throws {}
            func delete(for provider: AIProvider) throws {}
        }
        let session = AITerminalSession(credentials: Store(), makeLaunch: { _, _ in self.configuration },
            loadModels: { _, _ in [AIModelOption(id: "model-a", title: "Model A")] })
        session.choose(.claude)
        let pipe = Transport()
        session.startChat(configuration, directory: "/tmp", transport: pipe); pipe.respond()
        let chat = try XCTUnwrap(session.chat)
        chat.input = "Review the interface, tests and protocol in parallel"; chat.send(); pipe.respond()
        pipe.emit(["type": "assistant", "message": ["id": "reply", "content": [["type": "text", "text": String(repeating: "Reviewing the project.\n", count: 100)]]]])
        chat.input = "Keep this draft"
        let host = AIChatNativePane(session: session, chat: chat, onFocus: {}, onEdit: {})
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 880, height: 760), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.orderFront(nil)
        defer { session.back(); window.contentView = nil; window.close() }
        func settle() { RunLoop.current.run(until: Date().addingTimeInterval(0.25)); host.layoutSubtreeIfNeeded() }
        func editors(_ view: NSView) -> [NSTextView] { (view as? NSTextView).map { [$0] } ?? view.subviews.flatMap(editors) }
        func start(_ id: String, _ title: String) {
            pipe.emit(["type": "system", "subtype": "task_started", "task_type": "local_agent", "task_id": id, "description": title])
        }
        func finish(_ id: String) {
            pipe.emit(["type": "system", "subtype": "task_notification", "task_id": id, "status": "completed", "summary": "Checks passed"])
        }
        settle()
        let transcript = try XCTUnwrap(host.subviews.compactMap { $0 as? NSScrollView }.first)
        let map = try XCTUnwrap(host.subviews.first { $0.identifier?.rawValue == "chat-activity-map" })
        XCTAssertFalse(map.isHidden)
        XCTAssertTrue(transcript.frame.contains(map.frame), "The floating map belongs inside the transcript")
        func mapRenderer(_ view: NSView) -> WKWebView? {
            if let renderer = view as? WKWebView { return renderer }
            for child in view.subviews {
                if let renderer = mapRenderer(child) { return renderer }
            }
            return nil
        }
        let renderer = try XCTUnwrap(mapRenderer(map), "The floating map hosts the shared Lot Map scene")
        let expectedStations = ["you", "model", "memory", "files", "shell", "network", "browser", "agents", "skills", "hooks"]
        var shownStations: [String] = []
        let deadline = Date().addingTimeInterval(8)
        while shownStations.count != expectedStations.count, Date() < deadline {
            let sampled = expectation(description: "Sample the rendered SVG")
            renderer.evaluateJavaScript("Array.from(document.querySelectorAll('svg g[data-station]'), node => node.dataset.station)") { result, _ in
                shownStations = result as? [String] ?? []
                sampled.fulfill()
            }
            wait(for: [sampled], timeout: 4)
            if shownStations.count != expectedStations.count { settle() }
        }
        XCTAssertEqual(Set(shownStations), Set(expectedStations))
        let baseline = transcript.frame.height
        XCTAssertLessThanOrEqual(map.frame.width, 325)
        let singleAgentMapHeight = map.frame.height
        start("ui", "Review the interface"); settle()
        XCTAssertEqual(transcript.frame.height, baseline, accuracy: 1, "One subagent must not display the strip")
        start("tests", "Run the regression tests"); start("protocol", "Check the provider events"); settle()
        XCTAssertEqual(transcript.frame.height, baseline, accuracy: 1)
        XCTAssertGreaterThan(map.frame.height, singleAgentMapHeight + 20)
        XCTAssertTrue(transcript.frame.contains(map.frame))
        let editor = try XCTUnwrap(editors(host).first(where: \.isEditable))
        let editorBefore = editor.convert(editor.bounds, to: host)
        let transcriptBefore = transcript.frame
        try scrollTranscript(transcript, pixels: 120); settle()
        XCTAssertEqual(editor.convert(editor.bounds, to: host), editorBefore)
        XCTAssertEqual(transcript.frame, transcriptBefore, "Transcript scrolling must not move the fixed strip")
        finish("ui"); settle()
        XCTAssertGreaterThan(map.frame.height, singleAgentMapHeight + 20, "Two active agents keep completed status visible")
        let snapshot = expectation(description: "Capture the active Lot Map")
        renderer.takeSnapshot(with: nil) { image, error in
            if let image {
                let attachment = XCTAttachment(image: image)
                attachment.name = "Lot Map with active agents"; attachment.lifetime = .keepAlways
                self.add(attachment)
            } else {
                XCTFail("Could not capture the visible activity map: \(String(describing: error))")
            }
            snapshot.fulfill()
        }
        wait(for: [snapshot], timeout: 8)
        if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: bitmap)
            if let png = bitmap.representation(using: .png, properties: [:]) {
                let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
                attachment.name = "Subagents below Lot Map"; attachment.lifetime = .keepAlways; add(attachment)
            }
        }
        host.setFrameSize(NSSize(width: 360, height: 760)); settle()
        XCTAssertEqual(transcript.frame.width, 360, accuracy: 1)
        XCTAssertGreaterThan(transcript.frame.height, 100)
        XCTAssertEqual(editor.string, "Keep this draft")
        host.setFrameSize(NSSize(width: 880, height: 760)); settle()
        finish("tests"); settle()
        XCTAssertEqual(map.frame.height, singleAgentMapHeight, accuracy: 1, "One remaining agent hides the list")
        finish("protocol"); settle()
        XCTAssertEqual(transcript.frame.height, baseline, accuracy: 1)
        pipe.emit(["type": "result", "session_id": "activity-map", "is_error": false])
        settle()
        XCTAssertTrue(map.isHidden, "Completing the last activity dismisses the map")
        pipe.emit(["type": "stream_event", "session_id": "activity-map", "event": [
            "type": "message_start", "message": ["id": "resumed"]]])
        settle()
        XCTAssertFalse(map.isHidden, "The map reopens when the provider resumes the task")
        pipe.emit(["type": "result", "session_id": "activity-map", "is_error": false])
        settle()
        XCTAssertTrue(map.isHidden)
        XCTAssertEqual(editor.string, "Keep this draft")
    }

    @MainActor func testTypingAfterLongPasteShowsCurrentLine() throws {
        let session = AITerminalSession()
        let chat = AIChatSession(provider: .claude, model: "", directory: "/tmp", transport: Transport())
        let pane = AIChatNativePane(session: session, chat: chat, onFocus: {}, onEdit: {})
        let window = NSWindow(contentRect: NSRect(x: 30, y: 30, width: 760, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = pane
        window.orderFront(nil)
        defer { window.close() }
        func settle() { RunLoop.current.run(until: Date().addingTimeInterval(0.15)) }
        func findEditor(_ view: NSView) -> AIChatComposer.Editor? {
            view as? AIChatComposer.Editor ?? view.subviews.lazy.compactMap(findEditor).first
        }
        settle()
        let editor = try XCTUnwrap(findEditor(pane))
        window.makeFirstResponder(editor)
        let draft = (0..<172).map { String(repeating: "这是长草稿的一行。Mixed-width text. ", count: $0 % 8 + 1) }.joined(separator: "\n")
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString(draft, forType: .string)
        XCTAssertTrue(editor.readSelection(from: pasteboard, type: .string))
        settle()
        let scroll = try XCTUnwrap(editor.enclosingScrollView)
        // The user can scroll up to review a paste while the insertion point stays at its end.
        scroll.contentView.scroll(to: .zero)
        editor.setMarkedText("ji", selectedRange: NSRange(location: 2, length: 0), replacementRange: editor.selectedRange())
        settle()
        XCTAssertTrue(editor.hasMarkedText())
        let viewportDuringComposition = window.convertToScreen(scroll.contentView.convert(scroll.contentView.bounds, to: nil))
        let candidate = editor.firstRect(forCharacterRange: editor.markedRange(), actualRange: nil)
        XCTAssertTrue(viewportDuringComposition.contains(NSPoint(x: candidate.midX, y: candidate.midY)))
        editor.insertText("继续", replacementRange: editor.markedRange())
        settle()
        XCTAssertEqual(chat.input, draft + "继续")
        let caret = editor.firstRect(forCharacterRange: editor.selectedRange(), actualRange: nil)
        let viewport = window.convertToScreen(scroll.contentView.convert(scroll.contentView.bounds, to: nil))
        XCTAssertTrue(viewport.contains(NSPoint(x: caret.midX, y: caret.midY)), "Caret \(caret) outside \(viewport)")
        // Capture the viewport in the composed pane, excluding border, caret and scrollbar.
        let area = scroll.convert(scroll.bounds.insetBy(dx: 18, dy: 8), to: pane)
        let bitmap = try XCTUnwrap(pane.bitmapImageRepForCachingDisplay(in: area))
        pane.cacheDisplay(in: area, to: bitmap)
        var darkest = CGFloat(1), lightest = CGFloat(0)
        var inkSamples = 0
        let background = try XCTUnwrap(editor.backgroundColor.usingColorSpace(.deviceRGB))
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: 3) {
            for x in stride(from: 0, to: bitmap.pixelsWide, by: 3) {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                darkest = min(darkest, color.brightnessComponent)
                lightest = max(lightest, color.brightnessComponent)
                if abs(background.brightnessComponent - color.brightnessComponent) > 0.2 { inkSamples += 1 }
            }
        }
        XCTAssertGreaterThan(lightest - darkest, 0.2)
        XCTAssertGreaterThan(inkSamples, 40, "The visible editing area should contain painted text")
    }

    @MainActor func testFreshChatEffortMenuUsesVisibleComposerButton() throws {
        let session = AITerminalSession()
        let pipe = Transport()
        let chat = AIChatSession(provider: .claude, model: "model-a", directory: "/tmp", transport: pipe)
        chat.start(configuration)
        pipe.respond(["models": [["value": "model-a", "supportsEffort": true, "supportedEffortLevels": ["low", "high"]]]])
        let host = AIChatNativePane(session: session, chat: chat, onFocus: {}, onEdit: {})
        let window = NSWindow(contentRect: NSRect(x: 80, y: 70, width: 760, height: 540),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { chat.stop(); window.close() }
        func effortButton(in view: NSView) -> NSPopUpButton? {
            if let button = view as? NSPopUpButton, button.itemTitles.contains("high"),
               !button.visibleRect.isEmpty, !button.isHiddenOrHasHiddenAncestor { return button }
            return view.subviews.lazy.compactMap { effortButton(in: $0) }.first
        }
        for width in [760, 420] {
            window.setContentSize(NSSize(width: width, height: 540))
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            let button = try XCTUnwrap(effortButton(in: host))
            let frame = button.convert(button.bounds, to: host)
            XCTAssertTrue(host.bounds.contains(frame))
            XCTAssertGreaterThan(frame.midY, host.bounds.midY)
            button.selectItem(withTitle: "high")
            XCTAssertTrue(button.sendAction(button.action, to: button.target))
            XCTAssertEqual(chat.reasoningEffort, "high")
            chat.reasoningEffort = ""
        }
    }

    @MainActor func testNativeChatLayoutWithModelsBelowEditorAndScrollableTranscript() throws {
        // Standalone hosting roots create their AX nodes only when assistive
        // access is active. Enable it in this isolated test process.
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let oldAccessibility = NSApp.accessibilityAttributeValue(enhanced)
        NSApp.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApp.accessibilitySetValue(oldAccessibility, forAttribute: enhanced) }

        final class Store: AICredentialStore {
            func load(for provider: AIProvider) throws -> AIConnection? { AIConnection(apiKey: "fake", model: "model-a") }
            func save(_ connection: AIConnection, for provider: AIProvider) throws {}
            func delete(for provider: AIProvider) throws {}
        }
        let session = AITerminalSession(credentials: Store(), makeLaunch: { _, _ in self.configuration }, loadModels: { _, _ in
            [AIModelOption(id: "model-a", title: "Model A", reasoningEfforts: ["low", "medium", "high"]), AIModelOption(id: "model-b", title: "Model B", reasoningEfforts: ["low", "medium", "high"])]
        })
        session.choose(.claude)
        let pipe = Transport()
        session.startChat(configuration, directory: "/tmp/example-project", transport: pipe)
        pipe.respond(["models": [["value": "model-a", "displayName": "Model A", "supportsEffort": true, "supportedEffortLevels": ["low", "medium", "high"]]]])
        let chat = try XCTUnwrap(session.chat)
        var submittedPrompts: [String] = []
        session.onFirstMessageSubmitted = { submittedPrompts.append($0) }
        chat.input = "Explain this project's architecture."
        chat.send(); pipe.respond()
        pipe.emit(["type": "assistant", "message": ["id": "progress-preview", "content": [
            ["type": "text", "text": "I am checking the source files and tests.\nThe session manages the backend process.\nI will summarize the result once the checks finish."],
            ["type": "tool_use", "id": "preview-read", "name": "Read", "input": ["file_path": "example.swift"]]
        ]]])
        pipe.emit(["type": "assistant", "message": ["id": "thinking-preview", "content": [["type": "thinking", "thinking": "I will check the entry point and follow how the view connects to the session."]]]])
        pipe.emit(["type": "assistant", "message": ["id": "example", "content": [["type": "text", "text": "TheAll keeps **your conversation and draft** while switching models.\n\n" + String(repeating: "The chat transcript scrolls under the pointer.\n", count: 25)]]]])
        pipe.emit(["type": "result", "session_id": "fixture-session", "is_error": false])
        for index in 0..<8 { pipe.emit(["type": "assistant", "message": ["id": "tool-preview-\(index)", "content": [["type": "tool_use", "id": "t-\(index)", "name": "Bash", "input": ["command": "ls"]]]]]) }
        chat.input = "This draft stays here when the model changes."
        var hosting = AIChatNativePane(session: session, chat: chat, onFocus: {}, onEdit: {})
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.orderFront(nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        defer { session.back(); window.contentView = nil; window.close() }
        hosting.layoutSubtreeIfNeeded()
        func capture(_ name: String) {
            hosting.layoutSubtreeIfNeeded()
            if let bitmap = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
                hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
                if let png = bitmap.representation(using: .png, properties: [:]) {
                    let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
                    attachment.name = name
                    attachment.lifetime = .keepAlways
                    add(attachment)
                }
            }
        }

        chat.input = "How does the next conversation turn work?"
        chat.send()
        pipe.emit(["type": "assistant", "message": ["id": "second-answer", "content": [["type": "text", "text": "Each new question starts a separate round.\n\nThe divider separates this exchange from the previous answer, and the arrow at the lower right returns to the latest message."]]]])
        pipe.emit(["type": "result", "session_id": "fixture-session", "is_error": false])
        chat.input = "This draft stays here when the model changes."
        XCTAssertEqual(submittedPrompts, ["Explain this project's architecture."])
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        func editors(_ view: NSView) -> [NSTextView] {
            (view as? NSTextView).map { [$0] } ?? view.subviews.flatMap(editors)
        }
        let editor = try XCTUnwrap(editors(hosting).first(where: \.isEditable))
        XCTAssertEqual(editor.string, chat.input)
        let location = editor.convert(editor.bounds, to: hosting)
        XCTAssertGreaterThan(location.minY, 0)
        XCTAssertLessThan(location.maxY, hosting.bounds.height)
        session.selectModel("model-b")
        XCTAssertEqual(chat.input, "This draft stays here when the model changes.")
        func scrollViews(_ view: NSView) -> [NSScrollView] {
            (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
        }
        let transcript = try XCTUnwrap(scrollViews(hosting).max(by: { $0.bounds.height < $1.bounds.height }))
        XCTAssertFalse(String(reflecting: type(of: transcript)).hasPrefix("SwiftUI."),
            "The transcript must use AppKit-owned scrolling without SwiftUI scroll layout")
        let document = try XCTUnwrap(transcript.documentView)
        XCTAssertTrue(type(of: transcript).isCompatibleWithResponsiveScrolling)
        XCTAssertTrue(type(of: transcript.contentView).isCompatibleWithResponsiveScrolling)
        XCTAssertTrue(type(of: document).isCompatibleWithResponsiveScrolling)
        XCTAssertGreaterThan(document.bounds.height, transcript.contentView.bounds.height)
        try scrollTranscript(transcript, pixels: Int32(document.bounds.height))
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        capture("TheAll jump button visible while reading older messages")
        let viewport = transcript.convert(transcript.bounds, to: nil)
        func click(_ point: NSPoint) throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type,
                    location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
                window.sendEvent(event)
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        }
        // The first completed Progress disclosure sits directly below the question.
        let collapsedHeight = document.bounds.height
        let progressPoint = NSPoint(x: viewport.minX + 32, y: viewport.maxY - 125)
        try click(progressPoint)
        XCTAssertGreaterThan(document.bounds.height, collapsedHeight + 20)
        let expandedHeight = document.bounds.height
        capture("TheAll completed progress opened by an individual click")
        try click(progressPoint)
        XCTAssertLessThan(document.bounds.height, expandedHeight - 20)
        // Click the lower-right control through the real view hierarchy.
        let buttonPoint = NSPoint(x: viewport.maxX - 30, y: viewport.minY + 30)
        try click(buttonPoint)
        if document.isFlipped {
            XCTAssertGreaterThanOrEqual(transcript.documentVisibleRect.maxY, document.bounds.maxY - 1)
        } else {
            XCTAssertLessThanOrEqual(transcript.documentVisibleRect.minY, document.bounds.minY + 1)
        }
        XCTAssertEqual(chat.input, "This draft stays here when the model changes.")
        capture("TheAll jump button hidden at bottom")
        transcript.pageUp(nil)
        // AppKit animates Page Up. Sample only after the native animation has
        // settled, so its remaining movement is not attributed to new output.
        let scrollDeadline = Date().addingTimeInterval(2)
        var previousOrigin = transcript.contentView.bounds.minY
        var stableSamples = 0
        while Date() < scrollDeadline && stableSamples < 4 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            let origin = transcript.contentView.bounds.minY
            stableSamples = abs(origin - previousOrigin) < 0.01 ? stableSamples + 1 : 0
            previousOrigin = origin
        }
        XCTAssertEqual(stableSamples, 4, "Native Page Up animation must settle")
        XCTAssertLessThan(transcript.documentVisibleRect.maxY, document.bounds.maxY - 20)
        let pageOrigin = transcript.contentView.bounds.minY
        pipe.emit(["type": "assistant", "message": ["id": "keyboard-background", "content": [["type": "text", "text": "A background message while reading with Page Up."]]]])
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(transcript.contentView.bounds.minY, pageOrigin, accuracy: 1,
            "Page Up must leave bottom-follow mode")
        transcript.scrollToEndOfDocument(nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(transcript.documentVisibleRect.maxY, document.bounds.maxY, accuracy: 1)
        session.startChat(configuration, directory: "/tmp/example-project", transport: pipe)
        pipe.respond(["models": [["value": "model-a", "displayName": "Model A", "supportsEffort": true, "supportedEffortLevels": ["low", "medium", "high"]]]])
        let active = try XCTUnwrap(session.chat)
        active.input = "Explain the project."
        active.send(); pipe.respond()
        pipe.emit(["type": "assistant", "message": ["id": "active-thinking", "content": [["type": "thinking", "thinking": "I will check the entry point and trace the session lifecycle."]]]])
        hosting = AIChatNativePane(session: session, chat: active, onFocus: {}, onEdit: {})
        window.contentView = hosting
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        capture("TheAll active Thinking indicator")
        window.setContentSize(NSSize(width: 420, height: 640))
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        capture("TheAll narrow composer")
        active.draftFiles = ["季度报告.pdf", "design-notes.md", "budget.xlsx", "source-code.swift", "empty.txt"].enumerated().map { index, name in
            AIChatFile(id: UUID(), name: name, mimeType: "application/octet-stream", byteCount: index * 1024, sha256: String(repeating: "0", count: 64))
        }
        for (width, dark) in [(320.0, true), (420.0, false), (1152.0, true)] {
            session.theme = .systemFallback(isDark: dark)
            window.setContentSize(NSSize(width: width, height: 640))
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            hosting.layoutSubtreeIfNeeded()
            XCTAssertLessThanOrEqual(hosting.bounds.width, width + 1, "Composer must not force a wider window")
            let input = try XCTUnwrap(editors(hosting).first(where: \.isEditable))
            let rect = input.convert(input.bounds, to: hosting)
            XCTAssertGreaterThanOrEqual(rect.minX, 0)
            XCTAssertLessThanOrEqual(rect.maxX, hosting.bounds.maxX)
            capture("TheAll aligned composer \(Int(width)) \(dark ? "dark" : "light")")
        }
    }
}
