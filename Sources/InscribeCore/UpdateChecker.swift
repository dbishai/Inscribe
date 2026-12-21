import Foundation
import Observation

/// A release version such as `0.2.0`, compared number by number (so 0.10.0 is newer than 0.9.0).
public struct AppVersion: Comparable, Hashable, Sendable, CustomStringConvertible {
    /// Without trailing zeros, so 1.0 and 1.0.0 are equal.
    private let components: [Int]

    /// Reads `0.2.0` or a tag like `v0.2.0`. Anything after a `-` or `+` (a pre-release or build
    /// suffix) is ignored. Returns nil unless what's left is dot-separated whole numbers.
    public init?(_ text: String) {
        var core = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        if core.first == "v" || core.first == "V" { core = core.dropFirst() }
        if let end = core.firstIndex(where: { $0 == "-" || $0 == "+" }) { core = core[..<end] }
        let parts = core.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { Int($0) }
        guard !parts.isEmpty, numbers.count == parts.count else { return nil }
        components = Array(numbers.reversed().drop { $0 == 0 }.reversed())
    }

    /// At least three numbers, such as `0.3.0`.
    public var description: String {
        (components + Array(repeating: 0, count: max(0, 3 - components.count))).map(String.init)
            .joined(separator: ".")
    }

    public static func < (lhs: AppVersion, rhs: AppVersion) -> Bool {
        lhs.components.lexicographicallyPrecedes(rhs.components)
    }
}

/// Tells the person when a newer release of Inscribe is on GitHub. It only tells: nothing is
/// downloaded or installed, and they download the new disk image themselves, as for the first
/// install. The window shows `notice` and the progress of a check from the menu.
@MainActor
@Observable
public final class UpdateChecker {
    public enum Notice: Equatable, Sendable {
        case available(AppVersion, current: AppVersion)
        /// Only for a check the person asked for.
        case upToDate(AppVersion)
        /// Only for a check the person asked for. Says why.
        case failed(String)

        public var title: String {
            switch self {
            case .available: "A new version of Inscribe is available"
            case .upToDate: "You’re up to date"
            case .failed: "Couldn’t check for updates"
            }
        }

        public var message: String {
            switch self {
            case .available(let latest, let current):
                "Inscribe \(latest) is available. You have \(current). Download its disk image from the "
                    + "release page and drag Inscribe to Applications, as before."
            case .upToDate(let current): "Inscribe \(current) is the latest version."
            case .failed(let reason): reason
            }
        }
    }

    public enum Failure: Error, LocalizedError {
        case network(String)
        /// GitHub has no published release (HTTP 404).
        case noReleases
        /// GitHub's limit on requests without an account was reached (HTTP 403 or 429).
        case rateLimited
        case badResponse

        public var errorDescription: String? {
            switch self {
            case .network(let message): message
            case .noReleases: "No version of Inscribe has been published on GitHub yet."
            case .rateLimited: "GitHub is limiting how often it can be asked. Try again later."
            case .badResponse: "The response from GitHub couldn’t be read."
            }
        }
    }

    public typealias Fetch = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    /// What View Release opens: always this page, never an address from GitHub's response.
    public static let releasePage = URL(string: "https://github.com/dbishai/Inscribe/releases/latest")!
    /// `/releases/latest` leaves out drafts and pre-releases.
    static let latestRelease = URL(string: "https://api.github.com/repos/dbishai/Inscribe/releases/latest")!
    /// Automatic checks happen at most this often.
    static let automaticInterval: TimeInterval = 24 * 60 * 60

    static let automaticKey = "CheckForUpdatesAutomatically"
    static let lastCheckedKey = "LastUpdateCheck"
    static let skippedKey = "SkippedUpdateVersion"

    /// What to show, once nothing else is on screen.
    public private(set) var notice: Notice?
    /// True while a check the person asked for runs: the window shows its progress.
    public private(set) var isCheckingManually = false
    /// On unless turned off in the app menu. Turning it on checks, if a check is due.
    public var checksAutomatically: Bool {
        didSet {
            defaults.set(checksAutomatically, forKey: Self.automaticKey)
            checkAutomaticallyIfDue()
        }
    }

    /// The running check, if any. Internal so tests can wait for it.
    @ObservationIgnored private(set) var task: Task<Void, Never>?
    /// Nil when the app has no version number to compare.
    @ObservationIgnored private let current: AppVersion?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let fetch: Fetch

    public init(current: AppVersion?, defaults: UserDefaults = .standard, fetch: @escaping Fetch) {
        self.current = current
        self.defaults = defaults
        self.fetch = fetch
        defaults.register(defaults: [Self.automaticKey: true])
        checksAutomatically = defaults.bool(forKey: Self.automaticKey)
    }

    /// For the running app: its own version, and a session that keeps no cookies or cache.
    public static func live() -> UpdateChecker {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let session = URLSession(configuration: .ephemeral)
        return UpdateChecker(current: version.flatMap(AppVersion.init)) { try await session.data(for: $0) }
    }

    /// At launch: checks quietly, at most once a day. Failures, an up-to-date result and a
    /// skipped version say nothing.
    public func checkAutomaticallyIfDue() {
        guard checksAutomatically, Self.isDue(lastChecked: lastChecked, now: .now) else { return }
        start(manual: false)
    }

    /// From the menu: always answers. If an automatic check is already running, it answers that one.
    public func checkNow() {
        if task != nil {
            isCheckingManually = true
        } else {
            start(manual: true)
        }
    }

    /// Stops a running check, without a notice.
    public func cancel() {
        task?.cancel()
        task = nil
        isCheckingManually = false
    }

    /// When quitting: nothing more is shown.
    public func stop() {
        cancel()
        notice = nil
    }

    /// The person closed the notice. Skip This Version keeps automatic checks quiet until a later one.
    public func dismiss(skipping: Bool = false) {
        if skipping, case .available(let latest, _) = notice { skippedVersion = latest }
        notice = nil
    }

    private func start(manual: Bool) {
        guard task == nil else { return }
        guard let current else {
            if manual { notice = .failed("This copy of Inscribe has no version number.") }
            return
        }
        isCheckingManually = manual
        task = Task { await check(current) }
    }

    private func check(_ current: AppVersion) async {
        var answer: Notice?
        do {
            let latest = try await Self.latestVersion(current: current, fetch: fetch)
            guard !Task.isCancelled else { return }
            lastChecked = .now
            if latest > current, isCheckingManually || skippedVersion.map({ latest > $0 }) ?? true {
                answer = .available(latest, current: current)
            } else if isCheckingManually {
                answer = .upToDate(current)
            }
        } catch {
            // Cancelled: `cancel()` has already tidied up. Automatic checks fail silently (for
            // example when offline) and try again next launch.
            guard !Task.isCancelled else { return }
            if isCheckingManually { answer = .failed(error.localizedDescription) }
        }
        if let answer { notice = answer }
        task = nil
        isCheckingManually = false
    }

    /// Asks GitHub for the latest release's version.
    static func latestVersion(current: AppVersion, fetch: Fetch) async throws -> AppVersion {
        var request = URLRequest(url: latestRelease)
        request.timeoutInterval = 20
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        // GitHub's API rejects requests without a User-Agent.
        request.setValue("Inscribe/\(current)", forHTTPHeaderField: "User-Agent")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await fetch(request)
        } catch {
            throw Failure.network(error.localizedDescription)
        }
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200: break
        case 404: throw Failure.noReleases
        case 403, 429: throw Failure.rateLimited
        default: throw Failure.badResponse
        }

        struct Release: Decodable { let tagName: String }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let release = try? decoder.decode(Release.self, from: data), let version = AppVersion(release.tagName)
        else { throw Failure.badResponse }
        return version
    }

    /// Whether an automatic check is due. A clock set back (a last check in the future) counts as due.
    static func isDue(lastChecked: Date?, now: Date) -> Bool {
        guard let lastChecked else { return true }
        return lastChecked > now || now.timeIntervalSince(lastChecked) >= automaticInterval
    }

    private var lastChecked: Date? {
        get { defaults.object(forKey: Self.lastCheckedKey) as? Date }
        set { defaults.set(newValue, forKey: Self.lastCheckedKey) }
    }

    private var skippedVersion: AppVersion? {
        get { (defaults.object(forKey: Self.skippedKey) as? String).flatMap(AppVersion.init) }
        set { defaults.set(newValue?.description, forKey: Self.skippedKey) }
    }
}
