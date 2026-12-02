import Foundation

/// Main-thread operations on the same sessions used by desktop windows.
final class MobileChatAPI {
    let registry: AIChatSessionRegistry
    private struct Receipt { let fingerprint: String; let response: MobileHTTPResponse; let conversationID: UUID? }
    private var receipts: [String: Receipt] = [:]
    private var pending: Set<String> = []
    let bootID = UUID().uuidString

    init(registry: AIChatSessionRegistry) { self.registry = registry }

    @MainActor
    func handle(_ request: MobileHTTPRequest, device: MobilePairingStore.Device,
                stillAuthorized: @escaping () -> Bool) async -> MobileHTTPResponse {
        do {
            guard stillAuthorized() else { throw APIError(401, "mobile.error.authorization") }
            if request.method == "GET", request.path == "/api/workspaces" { return try workspaces(access: device.access) }
            let parts = request.path.split(separator: "/").map(String.init)
            if request.method == "GET", parts.count == 5, parts[0] == "api", parts[1] == "chats",
               parts[3] == "images", let id = UUID(uuidString: parts[2]), let imageID = UUID(uuidString: parts[4]) {
                return try image(id, imageID: imageID, access: device.access)
            }
            if request.method == "GET", parts.count == 5, parts[0] == "api", parts[1] == "chats",
               parts[3] == "files", let id = UUID(uuidString: parts[2]), let fileID = UUID(uuidString: parts[4]) {
                return try await file(id, fileID: fileID, access: device.access, stillAuthorized: stillAuthorized)
            }
            if request.method == "GET", parts.count == 3, parts[0] == "api", parts[1] == "chats",
               let id = UUID(uuidString: parts[2]) { return try conversation(id, request: request, access: device.access) }
            if request.method == "POST", !device.access.writable { throw APIError(403, "mobile.error.readOnly") }
            guard request.method == "POST", let body = try JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                  let requestID = body["requestId"] as? String, UUID(uuidString: requestID) != nil
            else { throw APIError(400, "mobile.error.request") }
            // Authorize the current target before consulting receipts, credentials,
            // session restoration, or any other resource-specific state.
            if request.path == "/api/chats" { _ = try createWorkspaceID(body, access: device.access) }
            else if parts.count == 4, parts[0] == "api", parts[1] == "chats",
                    let id = UUID(uuidString: parts[2]), ["send", "steer", "interrupt", "answer", "provider"].contains(parts[3]) {
                _ = try authorizeConversation(id, access: device.access)
            } else { throw APIError(404, "mobile.error.notFound") }
            guard body["bootID"] as? String == bootID else { throw APIError(409, "mobile.error.restarted") }
            let key = device.id.uuidString + ":" + requestID
            let canonical = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
            let fingerprint = MobilePairingStore.hash(request.path + String(decoding: canonical, as: UTF8.self))
            if let cached = receipts[key] {
                guard cached.fingerprint == fingerprint else { throw APIError(409, "mobile.error.requestReuse") }
                if let id = cached.conversationID { _ = try authorizeConversation(id, access: device.access) }
                return cached.response
            }
            guard !pending.contains(key) else {
                return .json(["error": L10n.string("mobile.error.pending"), "code": "request_pending"], status: 409)
            }
            // Bound memory without evicting accepted IDs: a full ledger requires
            // an app restart, rather than silently executing an old retry again.
            guard receipts.count < 10000 else { throw APIError(429, "mobile.error.capacity") }
            pending.insert(key)
            defer { pending.remove(key) }
            let response: MobileHTTPResponse
            do {
                if request.path == "/api/chats" { response = try create(body, access: device.access) }
                else if parts.count == 4, parts[0] == "api", parts[1] == "chats", let id = UUID(uuidString: parts[2]) {
                    response = try await act(parts[3], id: id, body: body, access: device.access, stillAuthorized: stillAuthorized)
                } else { throw APIError(404, "mobile.error.notFound") }
            } catch let error as APIError {
                response = .json(["error": L10n.string(error.key), "code": "operation_failed"], status: error.status)
            }
            // Retain successes and failures: an explicit new action uses a new ID.
            let createdID: UUID?
            if request.path == "/api/chats", response.status == 201,
               let value = try JSONSerialization.jsonObject(with: response.body) as? [String: Any],
               let rawID = value["id"] as? String { createdID = UUID(uuidString: rawID) }
            else { createdID = nil }
            receipts[key] = Receipt(fingerprint: fingerprint, response: response, conversationID: createdID)
            return response
        } catch let error as APIError { return .error(L10n.string(error.key), status: error.status) }
        catch { return .error(L10n.string("mobile.error.history"), status: 500) }
    }

    private func workspaces(access: MobilePairingStore.Access) throws -> MobileHTTPResponse {
        let items: [[String: Any]] = registry.workspaces.workspaces.filter { access.allows(workspaceID: $0.id) }.map { workspace in
            let chats: [[String: Any]] = workspace.tabs.flatMap { tab in
                tab.layout.allTerminalIds().enumerated().map { offset, id in
                    var historyError: String?
                    let snapshot: AIChatSnapshot?
                    do { snapshot = try registry.snapshot(for: id) }
                    catch { snapshot = nil; historyError = L10n.string("mobile.error.history") }
                    let active = registry.sessions[id]?.chat
                    let status = active.map { !$0.approvals.isEmpty ? "needsInput" : ($0.isBusy ? "running" : ($0.isReady ? "idle" : "offline")) }
                        ?? (snapshot == nil ? "setup" : "offline")
                    var value: [String: Any] = ["id": id.uuidString, "workspaceId": workspace.id.uuidString, "tabId": tab.id.uuidString,
                        "title": tab.title + (tab.layout.allTerminalIds().count > 1 ? " · \(offset + 1)" : ""),
                        "directory": snapshot?.directory ?? registry.directories.pwd(for: id) ?? NSHomeDirectory(),
                        "model": snapshot?.model ?? "", "status": status, "messageCount": snapshot?.messages.count ?? 0]
                    if let provider = snapshot?.provider ?? registry.sessions[id]?.provider { value["provider"] = provider.rawValue }
                    if let historyError { value["error"] = historyError; value["status"] = "offline" }
                    return value
                }
            }
            return ["id": workspace.id.uuidString, "name": workspace.name, "conversations": chats]
        }
        return .json(["workspaces": items, "bootID": bootID, "access": access.json])
    }

    private func conversation(_ id: UUID, request: MobileHTTPRequest, access: MobilePairingStore.Access) throws -> MobileHTTPResponse {
        let workspaceID = try authorizeConversation(id, access: access)
        let snapshot = try registry.snapshot(for: id)
        let session = registry.sessions[id], chat = session?.chat
        let messages = snapshot?.messages.filter(\.isVisibleInTranscript) ?? []
        let query = request.components?.queryItems ?? []
        func number(_ key: String, fallback: Int) throws -> Int {
            guard let raw = query.first(where: { $0.name == key })?.value else { return fallback }
            guard let n = Int(raw), n >= 0 else { throw APIError(400, "mobile.error.request") }
            return n
        }
        let end = min(try number("before", fallback: messages.count), messages.count)
        let limit = min(max(try number("limit", fallback: 100), 1), 250)
        let start = max(end - limit, 0)
        let encoded = try JSONEncoder().encode(Array(messages[start..<end]))
        var value: [String: Any] = ["id": id.uuidString, "workspaceId": workspaceID.uuidString, "access": access.json,
            "provider": (snapshot?.provider ?? session?.provider)?.rawValue ?? "",
            "model": snapshot?.model ?? "", "defaultModel": chat?.defaultModel ?? "", "reasoningEffort": snapshot?.reasoningEffort ?? "", "directory": snapshot?.directory ?? registry.directories.pwd(for: id) ?? NSHomeDirectory(),
            "accountQuota": try JSONSerialization.jsonObject(with: JSONEncoder().encode(chat?.accountQuota ?? [])),
            "activityMap": try JSONSerialization.jsonObject(with: JSONEncoder().encode(chat?.activityMap ?? [])),
            "subagents": try JSONSerialization.jsonObject(with: JSONEncoder().encode(chat?.subagents ?? [])),
            "messages": try JSONSerialization.jsonObject(with: encoded), "start": start, "total": messages.count,
            "isReady": chat?.isReady ?? false, "isBusy": chat?.isBusy ?? false, "canInterrupt": access.writable && (chat?.canInterrupt ?? false),
            "canSteer": access.writable && (chat?.canSteer ?? false), "steerToken": chat?.steerToken as Any? ?? NSNull(),
            "canResume": access.writable && snapshot != nil && chat == nil,
            "models": session?.models.map { ["id": $0.id, "title": $0.title, "reasoningEfforts": $0.reasoningEfforts, "defaultReasoningEffort": $0.defaultReasoningEffort as Any? ?? NSNull()] as [String: Any] } ?? [],
            "questions": chat?.approvals.map { approval -> [String: Any] in
                ["id": approval.id, "title": approval.title, "questions": approval.questions.map {
                    ["id": $0.id, "prompt": $0.prompt, "options": $0.options, "multiple": $0.multiple, "secret": $0.secret] as [String: Any]
                }]
            } ?? [], "bootID": bootID]
        if let error = session?.historyError ?? chat?.errorMessage ?? session?.errorMessage { value["error"] = error }
        return .json(value)
    }

    /// A file UUID is not authorization: it must belong to a visible message
    /// in a conversation the current device can read. Browsing never starts a CLI.
    private func image(_ id: UUID, imageID: UUID, access: MobilePairingStore.Access) throws -> MobileHTTPResponse {
        _ = try authorizeConversation(id, access: access)
        guard let snapshot = try registry.snapshot(for: id),
              let image = snapshot.messages.filter(\.isVisibleInTranscript).flatMap(\.images)
                .first(where: { $0.id == imageID }),
              let data = try? registry.history.imageStore.data(for: image)
        else { throw APIError(404, "mobile.error.notFound") }
        return MobileHTTPResponse(status: 200, headers: ["Content-Type": image.mimeType,
            "Content-Disposition": "inline"], body: data)
    }

    private func file(_ id: UUID, fileID: UUID, access: MobilePairingStore.Access, stillAuthorized: @escaping () -> Bool) async throws -> MobileHTTPResponse {
        _ = try authorizeConversation(id, access: access)
        guard let snapshot = try registry.snapshot(for: id),
              let file = snapshot.messages.filter(\.isVisibleInTranscript).flatMap(\.files).first(where: { $0.id == fileID }) else { throw APIError(404, "mobile.error.notFound") }
        let store = registry.history.fileStore
        guard let data = try? await Task.detached(priority: .userInitiated, operation: { try store.data(for: file) }).value else { throw APIError(404, "mobile.error.notFound") }
        guard stillAuthorized() else { throw APIError(401, "mobile.error.authorization") }
        _ = try authorizeConversation(id, access: access)
        guard let current = try registry.snapshot(for: id), current.messages.filter(\.isVisibleInTranscript).flatMap(\.files).contains(file) else { throw APIError(404, "mobile.error.notFound") }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let name = file.name.addingPercentEncoding(withAllowedCharacters: allowed) ?? "attachment"
        return MobileHTTPResponse(status: 200, headers: ["Content-Type": "application/octet-stream",
            "Content-Disposition": "attachment; filename=\"attachment\"; filename*=UTF-8''" + name], body: data)
    }

    private func filePayloads(_ body: [String: Any]) throws -> [(Data, String)] {
        guard let value = body["files"] else { return [] }
        guard let files = value as? [[String: Any]] else { throw APIError(400, "ai.files.invalid") }
        guard files.count <= AIChatFileStore.maximumCount else { throw APIError(400, "ai.files.tooMany") }
        var total = 0
        return try files.map { file in
            guard let name = file["name"] as? String, !name.isEmpty, name.utf8.count <= 255,
                  let encoded = file["data"] as? String,
                  encoded.utf8.count <= 4 * ((AIChatFileStore.maximumBytes + 2) / 3),
                  let data = Data(base64Encoded: encoded), data.count <= AIChatFileStore.maximumBytes,
                  data.base64EncodedString() == encoded else { throw APIError(400, "ai.files.invalid") }
            total += data.count
            guard total <= AIChatFileStore.maximumTotalBytes else { throw APIError(400, "ai.files.totalTooLarge") }
            return (data, name)
        }
    }

    private func imagePayloads(_ body: [String: Any]) throws -> [(Data, String)] {
        guard let value = body["images"] else { return [] }
        guard let images = value as? [[String: Any]] else { throw APIError(400, "ai.images.invalid") }
        guard images.count <= AIChatImageStore.maximumCount else { throw APIError(400, "ai.images.tooMany") }
        let limit = 512 * 1024
        return try images.map { image in
            guard let name = image["name"] as? String, !name.isEmpty, name.utf8.count <= 255,
                  let encoded = image["data"] as? String,
                  encoded.utf8.count <= 4 * ((limit + 2) / 3),
                  let data = Data(base64Encoded: encoded), !data.isEmpty, data.count <= limit,
                  data.base64EncodedString() == encoded
            else { throw APIError(400, "ai.images.invalid") }
            return (data, name)
        }
    }

    private func create(_ body: [String: Any], access: MobilePairingStore.Access) throws -> MobileHTTPResponse {
        let targetWorkspaceID = try createWorkspaceID(body, access: access)
        guard let raw = body["provider"] as? String, let provider = AIProvider(rawValue: raw) else { throw APIError(400, "mobile.error.request") }
        let directory = (body["directory"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()
        var isDirectory: ObjCBool = false
        guard directory.hasPrefix("/"), directory.utf8.count < 4096,
              FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue
        else { throw APIError(400, "mobile.error.directory") }
        let model = try selectedModel(body)
        do { try registry.validateConnection(for: provider) }
        catch { throw APIError(409, "mobile.error.connection") }
        let id: UUID
        if let workspaceID = targetWorkspaceID {
            guard let added = registry.workspaces.addTab(to: workspaceID) else { throw APIError(404, "mobile.error.notFound") }
            id = added.terminalId
        } else { id = registry.workspaces.createWorkspace(name: "Default") }
        registry.directories.setPwd(directory, for: id)
        guard let session = registry.session(for: id) else { throw APIError(500, "mobile.error.request") }
        session.choose(provider)
        if let model { session.chat?.model = model }
        session.refreshModels()
        session.flushHistory()
        let owner = registry.workspaces.workspaces.first { $0.tabs.contains { $0.layout.allTerminalIds().contains(id) } }!
        return .json(["id": id.uuidString, "workspaceId": owner.id.uuidString, "access": access.json], status: 201)
    }

    @MainActor
    private func act(_ action: String, id: UUID, body: [String: Any], access: MobilePairingStore.Access,
                     stillAuthorized: @escaping () -> Bool) async throws -> MobileHTTPResponse {
        guard stillAuthorized() else { throw APIError(401, "mobile.error.authorization") }
        _ = try authorizeConversation(id, access: access)
        guard ["send", "steer", "interrupt", "answer", "provider"].contains(action) else { throw APIError(404, "mobile.error.notFound") }
        if action == "provider" {
            guard let raw = body["provider"] as? String, let target = AIProvider(rawValue: raw) else {
                throw APIError(400, "mobile.error.request")
            }
            guard let session = registry.session(for: id), let chat = session.chat else { throw APIError(409, "mobile.error.notReady") }
            if let expected = body["expectedProvider"] as? String, expected != chat.provider.rawValue {
                throw APIError(409, "mobile.error.changed")
            }
            do {
                guard try session.switchProvider(to: target) else { throw APIError(409, "mobile.error.connection") }
            } catch AIConnectionError.chatBusy { throw APIError(409, "mobile.error.busy") }
            catch { throw APIError(409, "mobile.error.connection") }
            session.refreshModels()
            session.flushHistory()
            return .json(["ok": true, "id": id.uuidString])
        }
        if action == "send" || action == "steer" {
            let steering = action == "steer"
            let expectedToken = body["steerToken"] as? String
            let steeringChat = steering ? registry.sessions[id]?.chat : nil
            if steering {
                guard body["model"] == nil, body["reasoningEffort"] == nil else { throw APIError(400, "mobile.error.request") }
                guard let chat = steeringChat, chat.canSteer, let expectedToken, chat.steerToken == expectedToken
                else { throw APIError(409, "ai.chat.steerUnavailable") }
            }
            guard let text = body["text"] as? String, text.utf8.count <= 128 * 1024
            else { throw APIError(400, "mobile.error.request") }
            let payloads = try imagePayloads(body)
            let files = try filePayloads(body)
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !payloads.isEmpty || !files.isEmpty
            else { throw APIError(400, "mobile.error.request") }
            let model = try selectedModel(body)
            let effort: String?
            if let raw = body["reasoningEffort"] {
                guard let value = raw as? String, value.utf8.count <= 32 else { throw APIError(400, "mobile.error.request") }
                effort = value
            } else { effort = nil }
            let sendingSession = steering ? registry.sessions[id] : registry.session(for: id)
            guard let sendingChat = sendingSession?.chat else { throw APIError(409, "mobile.error.connection") }
            if let expected = body["provider"] as? String, expected != sendingChat.provider.rawValue {
                throw APIError(409, "mobile.error.changed")
            }
            guard registry.beginAttachmentImport() else { throw APIError(409, "mobile.error.busy") }
            defer { registry.endAttachmentImport() }
            let imageStore = registry.history.imageStore
            let fileStore = registry.history.fileStore
            let batch: AIChatAttachmentImport.Batch
            do {
                batch = try await Task.detached(priority: .userInitiated) {
                    var result = AIChatAttachmentImport.Batch()
                    do {
                        for (data, name) in payloads { result.images.append(try imageStore.importImage(data: data, name: name)) }
                        for (data, name) in files { result.files.append(try fileStore.importFile(data: data, name: name)) }
                        return result
                    } catch { result.discard(imageStore: imageStore, fileStore: fileStore); throw error }
                }.value
            } catch { throw APIError(400, "ai.files.invalid") }
            let imported = batch.images
            let importedFiles = batch.files
            var keepImages = false
            defer { if !keepImages { batch.discard(imageStore: imageStore, fileStore: fileStore) } }
            guard stillAuthorized() else { throw APIError(401, "mobile.error.authorization") }
            _ = try authorizeConversation(id, access: access)
            guard let session = registry.sessions[id], let chat = session.chat, chat === sendingChat else { throw APIError(409, "mobile.error.changed") }
            // A newly restored backend needs its protocol handshake. No prompt
            // is queued while disconnected; authorization is checked again after await.
            if !steering, !chat.isReady, !chat.isBusy, chat.errorMessage == nil {
                for _ in 0..<100 {
                    if chat.isReady || chat.errorMessage != nil || !stillAuthorized()
                        || (try? authorizeConversation(id, access: access)) == nil { break }
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
            }
            guard stillAuthorized() else { throw APIError(401, "mobile.error.authorization") }
            _ = try authorizeConversation(id, access: access)
            guard registry.sessions[id]?.chat === chat else { throw APIError(409, "mobile.error.changed") }
            guard chat.isReady else { throw APIError(409, "mobile.error.notReady") }
            if steering {
                guard chat === steeringChat, chat.canSteer, chat.steerToken == expectedToken else { throw APIError(409, "ai.chat.steerUnavailable") }
            } else { guard !chat.isBusy, chat.approvals.isEmpty else { throw APIError(409, "mobile.error.busy") } }
            let submitted: AIChatSession.RemoteSubmissionResult = await withCheckedContinuation { continuation in
                let authorized = { [weak self, weak chat] in
                    guard let self, let chat else { return false }
                    return stillAuthorized() && (try? self.authorizeConversation(id, access: access)) != nil
                        && self.registry.sessions[id]?.chat === chat
                }
                if steering, let expectedToken {
                    chat.steerRemote(text, images: imported, files: importedFiles, expectedToken: expectedToken,
                        stillAuthorized: authorized) { continuation.resume(returning: $0) }
                } else {
                    chat.sendRemote(text, images: imported, files: importedFiles, model: model, reasoningEffort: effort,
                        stillAuthorized: authorized) { continuation.resume(returning: $0) }
                }
            }
            // Once written, keep the files even if acknowledgement or access is
            // lost; the CLI and saved transcript may already reference them.
            keepImages = submitted != .rejected || imported.contains { image in
                chat.messages.contains { $0.images.contains(where: { $0.id == image.id }) }
            } || importedFiles.contains { file in
                chat.messages.contains { $0.files.contains(where: { $0.id == file.id }) }
            }
            guard stillAuthorized() else { throw APIError(401, "mobile.error.authorization") }
            _ = try authorizeConversation(id, access: access)
            guard registry.sessions[id]?.chat === chat else { throw APIError(409, "mobile.error.changed") }
            session.flushHistory()
            switch submitted {
            case .accepted: break
            case .rejected: throw APIError(503, "mobile.error.notReady")
            case .uncertain:
                return .json(["error": L10n.string("mobile.error.pending"), "code": "outcome_unknown"], status: 503)
            }
        } else {
            guard let chat = registry.sessions[id]?.chat else { throw APIError(409, "mobile.error.notReady") }
            if action == "interrupt" {
                guard chat.canInterrupt else { throw APIError(409, "mobile.error.busy") }
                guard chat.interrupt() else { throw APIError(503, "mobile.error.notReady") }
            } else {
                guard let questionID = body["questionId"] as? String,
                      let approval = chat.approvals.first(where: { $0.id == questionID }),
                      let answers = body["answers"] as? [String: [String]], body["allow"] as? Bool == true,
                      Set(answers.keys).isSubset(of: Set(approval.questions.map(\.id)))
                else { throw APIError(409, "mobile.error.question") }
                for question in approval.questions {
                    guard let values = answers[question.id], !values.isEmpty,
                          question.multiple || values.count == 1,
                          values.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.utf8.count <= 16384 })
                    else { throw APIError(400, "mobile.error.question") }
                }
                guard chat.answerApproval(questionID, allow: true, answers: answers) else { throw APIError(503, "mobile.error.notReady") }
            }
        }
        return .json(["id": id.uuidString, "access": access.json])
    }

    /// Recompute ownership each time: tabs can be moved or removed while a CLI
    /// handshake or model change is pending. Do not cache a conversation's grant.
    private func authorizeConversation(_ id: UUID, access: MobilePairingStore.Access) throws -> UUID {
        guard let owner = registry.workspaces.workspaces.first(where: { workspace in
            workspace.tabs.contains { $0.layout.allTerminalIds().contains(id) }
        }) else { throw APIError(404, "mobile.error.notFound") }
        guard access.allows(workspaceID: owner.id) else { throw APIError(403, "mobile.error.scope") }
        return owner.id
    }

    private func createWorkspaceID(_ body: [String: Any], access: MobilePairingStore.Access) throws -> UUID? {
        guard access.writable else { throw APIError(403, "mobile.error.readOnly") }
        let workspaceID: UUID?
        if let raw = body["workspaceId"] {
            guard let text = raw as? String, let parsed = UUID(uuidString: text) else {
                throw APIError(400, "mobile.error.request")
            }
            workspaceID = parsed
        } else { workspaceID = nil }
        if let allowedID = access.workspaceID, workspaceID != allowedID {
            throw APIError(403, "mobile.error.scope")
        }
        if let workspaceID, !registry.workspaces.workspaces.contains(where: { $0.id == workspaceID }) {
            throw APIError(404, "mobile.error.notFound")
        }
        return workspaceID
    }

    private func selectedModel(_ body: [String: Any]) throws -> String? {
        guard let value = body["model"] else { return nil }
        guard let model = value as? String, model.utf8.count <= 200,
              !model.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw APIError(400, "mobile.error.request") }
        return model
    }
    private struct APIError: Error { let status: Int; let key: String; init(_ status: Int, _ key: String) { self.status = status; self.key = key } }
}
