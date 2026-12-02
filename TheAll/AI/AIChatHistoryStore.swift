import AppKit

/// Only conversation state belongs here. Connections and API credentials stay
/// in the credential helper; backend authentication is reloaded on every launch.
struct AIChatSnapshot: Codable {
    var version = 1
    var provider: AIProvider
    var directory: String
    var model: String
    var input: String
    var messages: [AIChatMessage]
    var conversationID: String?
    var handoffMessageCount: Int = 0
    var draftImages: [AIChatImage] = []
    var draftFiles: [AIChatFile] = []
    var reasoningEffort: String = ""
    var codexAppliedReasoningEffort: String?

    private enum CodingKeys: String, CodingKey {
        case version, provider, directory, model, input, messages, conversationID, draftImages, draftFiles, reasoningEffort, codexAppliedReasoningEffort, handoffMessageCount
    }

    init(version: Int = 1, provider: AIProvider, directory: String, model: String, input: String,
         messages: [AIChatMessage], conversationID: String?, draftImages: [AIChatImage] = [], draftFiles: [AIChatFile] = [], reasoningEffort: String = "", codexAppliedReasoningEffort: String? = nil, handoffMessageCount: Int = 0) {
        self.version = version
        self.handoffMessageCount = handoffMessageCount
        self.provider = provider; self.directory = directory; self.model = model
        self.reasoningEffort = reasoningEffort
        self.codexAppliedReasoningEffort = codexAppliedReasoningEffort
        self.input = input; self.messages = messages; self.conversationID = conversationID; self.draftImages = draftImages; self.draftFiles = draftFiles
        updateVersion()
    }

    mutating func updateVersion() {
        if handoffMessageCount > 0 || messages.contains(where: { $0.provider != nil && $0.provider != provider }) {
            version = max(4, version)
        } else if !draftFiles.isEmpty || messages.contains(where: { !$0.files.isEmpty }) {
            version = max(3, version)
        } else if !draftImages.isEmpty || messages.contains(where: { !$0.images.isEmpty }) {
            version = max(2, version)
        }
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decode(Int.self, forKey: .version)
        provider = try values.decode(AIProvider.self, forKey: .provider)
        directory = try values.decode(String.self, forKey: .directory)
        model = try values.decode(String.self, forKey: .model)
        input = try values.decode(String.self, forKey: .input)
        messages = try values.decode([AIChatMessage].self, forKey: .messages)
        handoffMessageCount = try values.decodeIfPresent(Int.self, forKey: .handoffMessageCount) ?? 0
        conversationID = try values.decodeIfPresent(String.self, forKey: .conversationID)
        draftImages = try values.decodeIfPresent([AIChatImage].self, forKey: .draftImages) ?? []
        draftFiles = try values.decodeIfPresent([AIChatFile].self, forKey: .draftFiles) ?? []
        reasoningEffort = try values.decodeIfPresent(String.self, forKey: .reasoningEffort) ?? ""
        codexAppliedReasoningEffort = try values.decodeIfPresent(String.self, forKey: .codexAppliedReasoningEffort)
    }

    func redacting(_ secrets: [String]) -> Self {
        guard !secrets.isEmpty else { return self }
        func redact(_ value: String) -> String {
            secrets.reduce(value) { $0.replacingOccurrences(of: $1, with: "••••") }
        }
        var saved = self
        saved.input = redact(input)
        saved.messages = messages.map { message in
            var message = message
            message.text = redact(message.text)
            return message
        }
        return saved
    }
}

/// Gemini CLI restricts its file tools to configured workspace roots. A dedicated
/// per-terminal directory exposes just this chat's selected files and handoff.
struct AIChatHandoff: Sendable {
    let directory: URL

    func prepare() throws {
        let manager = FileManager.default
        for url in [directory.deletingLastPathComponent(), directory] {
            try manager.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink == false else { throw CocoaError(.fileWriteNoPermission) }
        }
    }

    func store(_ data: Data, as filename: String) throws -> URL {
        try prepare()
        let url = directory.appendingPathComponent(filename)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return url
    }

    /// Only the first successful turn on a new backend needs a transcript. The
    /// saved messages stay unchanged; binary attachments have validated local references.
    func prompt(history: [AIChatMessage], current: String, images: AIChatImageStore,
                files: AIChatFileStore, scopedAttachments: Bool) throws -> String {
        guard !history.isEmpty else { return current }
        var lines: [String] = []
        for message in history where message.role != .thinking {
            var record: [String: Any] = ["role": message.role.rawValue, "text": message.text]
            record["provider"] = message.provider?.rawValue
            if !message.model.isEmpty { record["model"] = message.model }
            if !message.images.isEmpty || !message.files.isEmpty {
                func reference(_ name: String, _ url: URL?) -> [String: String] {
                    var value = ["name": name]
                    value["path"] = url?.path
                    return value
                }
                record["attachments"] = message.images.map { image in
                    let url = try? images.url(for: image)
                    let referenceURL = scopedAttachments ? url.flatMap { try? store(images.data(for: image), as: $0.lastPathComponent) } : url
                    return reference(image.name, referenceURL)
                } + message.files.map { file in
                    reference(file.name, try? files.url(for: file, scope: scopedAttachments ? self : nil))
                }
            }
            let data = try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys, .withoutEscapingSlashes])
            lines.append(String(decoding: data, as: UTF8.self))
        }
        var transcript = lines.joined(separator: "\n")
        if transcript.utf8.count > 64 * 1024 {
            // Keep the complete record available to file-reading tools even when a
            // single previous tool result would exceed the new model's context.
            let url = try store(Data(transcript.utf8), as: "conversation.jsonl")
            let tail = String(decoding: transcript.utf8.suffix(48 * 1024), as: UTF8.self)
            transcript = "Full conversation (JSONL): " + url.path + "\nRecent excerpt:\n" + tail
        }
        return "Continue the following conversation in the same workspace. Earlier messages and tool outputs are historical records.\n"
            + transcript + "\n\nCurrent user request:\n" + current
    }
}

/// Stable terminal UUIDs survive layout restoration. Stream updates are
/// coalesced on a serial writer, with a synchronous checkpoint at app shutdown.
final class AIChatHistoryStore {
    static let shared = AIChatHistoryStore()
    let directory: URL
    let imageStore: AIChatImageStore
    let fileStore: AIChatFileStore
    private let queue = DispatchQueue(label: "com.theall.chat-history", qos: .utility)
    private let queueKey = DispatchSpecificKey<Bool>()
    private var pending: [UUID: (AIChatSnapshot, [String], ((Bool) -> Void)?)] = [:]
    private var scheduled = false
    private var terminationObserver: NSObjectProtocol?
    private let notifications: NotificationCenter

    init(directory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.theall.app.dev")
        .appendingPathComponent("ChatHistory"), notifications: NotificationCenter = .default) {
        self.directory = directory
        self.imageStore = AIChatImageStore(directory: directory.appendingPathComponent("Attachments"))
        self.fileStore = AIChatFileStore(directory: directory.appendingPathComponent("FileAttachments"))
        self.notifications = notifications
        queue.setSpecific(key: queueKey, value: true)
        terminationObserver = notifications.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: nil
        ) { [weak self] _ in self?.flush() }
    }

    func load(for terminalID: UUID) throws -> AIChatSnapshot? {
        try queue.sync {
            writePending()
            let url = file(for: terminalID)
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            let snapshot = try JSONDecoder().decode(AIChatSnapshot.self, from: Data(contentsOf: url))
            guard (1...4).contains(snapshot.version) else { throw HistoryError.unsupportedVersion }
            return snapshot
        }
    }

    func save(_ snapshot: AIChatSnapshot, for terminalID: UUID, redacting secrets: [String] = [],
              completion: @escaping (Bool) -> Void) {
        queue.async { [self] in
            pending[terminalID] = (snapshot, secrets, completion)
            guard !scheduled else { return }
            scheduled = true
            // Throttle, rather than debounce: continuous output still reaches disk.
            queue.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.scheduled = false
                self?.writePending()
            }
        }
    }

    func flush() {
        if DispatchQueue.getSpecific(key: queueKey) == true { writePending() }
        else { queue.sync { writePending() } }
    }

    /// An updater must not terminate until all queued snapshots are on disk.
    /// Failed writes stay pending, so fixing disk/permission issues allows retry.
    func flushForUpdate() throws {
        let checkpoint = {
            self.writePending()
            guard self.pending.isEmpty else { throw HistoryError.saveFailed }
        }
        if DispatchQueue.getSpecific(key: queueKey) == true { try checkpoint() }
        else { try queue.sync(execute: checkpoint) }
    }

    private func file(for terminalID: UUID) -> URL {
        directory.appendingPathComponent(terminalID.uuidString + ".json")
    }

    private func writePending() {
        let writes = pending
        pending.removeAll()
        for (id, (snapshot, secrets, completion)) in writes {
            let succeeded: Bool
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
                var saved = snapshot.redacting(secrets)
                // Older app versions must reject formats whose state they would lose.
                saved.updateVersion()
                let data = try JSONEncoder().encode(saved)
                try data.write(to: file(for: id), options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file(for: id).path)
                succeeded = true
            } catch {
                // A save completion is a one-shot result. Keep failed bytes for
                // checkpoint retries without notifying the original caller twice.
                pending[id] = (snapshot, secrets, nil)
                succeeded = false
            }
            if let completion { DispatchQueue.main.async { completion(succeeded) } }
        }
    }

    deinit {
        if let terminationObserver { notifications.removeObserver(terminationObserver) }
        flush()
    }

    enum HistoryError: Error { case unsupportedVersion, saveFailed }
}
