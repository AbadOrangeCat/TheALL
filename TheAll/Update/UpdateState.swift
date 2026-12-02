import Foundation

/// Drives the entire UpdateSectionView UI and the sidebar red-dot visibility.
/// Single source of truth for the user-visible auto-update flow.
enum UpdateState: Equatable {
    /// Default. Shows current version + "Check for Updates" button.
    case idle

    /// Network request in flight.
    case checking

    /// Confirmed no update. Auto-transitions back to `.idle` after 3 s.
    case upToDate

    /// Update found and ready to download.
    /// - version: e.g. "0.2.0"
    /// - releaseNotes: plain text body from appcast `<description>` CDATA; may be nil.
    case updateAvailable(version: String, releaseNotes: String?)

    /// Download in progress.
    /// - progress: 0.0 ... 1.0
    case downloading(progress: Double)

    /// Download verified. A restart can now be requested.
    case readyToInstall

    /// Hold the installation until every active AI turn has finished.
    case waitingToInstall

    /// Sparkle is performing the normal quit/install/relaunch handoff.
    case installing

    /// Any failure. Shows red card + Retry.
    case error(String)
}

/// All main windows share the installation's highest presented marketing version.
struct ReleaseHighlights {
    struct Copy: Decodable {
        let title: String
        let dismiss: String
        private let items: [String]
        private let macos: [String]?

        var bullets: [String] { Array((items + (macos ?? [])).prefix(3)) }
    }

    private struct Manifest: Decodable {
        let version: String
        let locales: [String: Copy]
    }

    let version: String
    private let defaults: UserDefaults
    private static let lastVersionKey = "theall.releaseHighlights.lastVersion"

    init(version: String, defaults: UserDefaults, hasPreviousWorkspaces: Bool) {
        self.version = version
        self.defaults = defaults
        if !hasPreviousWorkspaces && defaults.string(forKey: Self.lastVersionKey) == nil {
            defaults.set(version, forKey: Self.lastVersionKey)
        }
    }

    /// Claim the notes only when a window can immediately present them.
    @MainActor func take(language: String, manifest: () -> Data? = bundledManifest) -> Copy? {
        if let previous = defaults.string(forKey: Self.lastVersionKey),
           version.compare(previous, options: .numeric) != .orderedDescending { return nil }
        guard let data = manifest(),
              let release = try? JSONDecoder().decode(Manifest.self, from: data),
              release.version == version,
              let copy = release.locales[LanguageStore.supportedLanguage(for: language)] ?? release.locales["en"],
              !copy.bullets.isEmpty else { return nil }
        defaults.set(version, forKey: Self.lastVersionKey)
        return copy
    }

    private static func bundledManifest() -> Data? {
        guard let root = Bundle.main.url(forResource: "MobileWeb", withExtension: "bundle") else { return nil }
        return try? Data(contentsOf: root.appendingPathComponent("release-highlights.json"))
    }
}
