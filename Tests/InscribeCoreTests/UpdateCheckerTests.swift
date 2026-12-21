import Foundation
import Testing

@testable import InscribeCore

private func v(_ text: String) throws -> AppVersion { try #require(AppVersion(text)) }

/// GitHub's answer: `status`, with `json` as the body.
private func github(status: Int = 200, json: String = #"{"tag_name": "v0.3.0"}"#) -> UpdateChecker.Fetch {
    { request in
        (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

@Suite("Versions")
struct AppVersionTests {
    @Test(
        "Reads versions and tags",
        arguments: [
            ("0.2.0", "0.2.0"), ("v0.2.0", "0.2.0"), ("V1.10", "1.10.0"), ("2", "2.0.0"), ("1.2.3.4", "1.2.3.4"),
            ("1.2.3-beta.1", "1.2.3"), ("1.2.3+45", "1.2.3"), (" v3.0\n", "3.0.0"), ("01.002.0", "1.2.0"),
        ]
    )
    func parses(_ text: String, _ expected: String) {
        #expect(AppVersion(text)?.description == expected)
    }

    @Test("Rejects what isn't a version", arguments: ["", "v", "1..2", "1.2.", "a.b", "nightly", "1. 2"])
    func rejects(_ text: String) {
        #expect(AppVersion(text) == nil)
    }

    @Test("Compares number by number")
    func compares() throws {
        #expect(try v("0.10.0") > v("0.9.0"))
        #expect(try v("0.2.1") > v("0.2"))
        #expect(try v("1.0") == v("1.0.0"))
        #expect(try Set([v("1"), v("1.0"), v("1.0.0")]).count == 1)
        #expect(try !(v("0.2.0") < v("0.2.0")))
    }
}

@Suite("Update checks")
@MainActor
struct UpdateCheckerTests {
    let suite = "InscribeTests.Updates.\(UUID().uuidString)"
    let defaults: UserDefaults

    init() throws { defaults = try #require(UserDefaults(suiteName: suite)) }

    func updates(current: String? = "0.2.0", fetch: @escaping UpdateChecker.Fetch = github()) throws
        -> UpdateChecker
    {
        UpdateChecker(current: try current.map(v), defaults: defaults, fetch: fetch)
    }

    /// Runs `action` and waits for the check it started, if any.
    func checked(_ updates: UpdateChecker, _ action: (UpdateChecker) -> Void) async {
        action(updates)
        await updates.task?.value
    }

    @Test("Asks GitHub's API for the latest release, with a User-Agent")
    func request() async throws {
        try await confirmation { asked async throws in
            let fetch: UpdateChecker.Fetch = { request in
                #expect(request.url?.absoluteString == "https://api.github.com/repos/dbishai/Inscribe/releases/latest")
                #expect(request.value(forHTTPHeaderField: "User-Agent") == "Inscribe/0.2.0")
                asked()
                return try await github()(request)
            }
            #expect(try await UpdateChecker.latestVersion(current: v("0.2.0"), fetch: fetch) == v("0.3.0"))
        }
    }

    @Test(
        "Says what went wrong",
        arguments: [
            (404, #"{}"#, .noReleases), (403, #"{}"#, .rateLimited), (429, #"{}"#, .rateLimited),
            (500, #"{}"#, .badResponse), (200, "not json", .badResponse),
            (200, #"{"tag_name": "nightly"}"#, .badResponse),
        ] as [(Int, String, UpdateChecker.Failure)]
    )
    func failures(_ status: Int, _ json: String, _ failure: UpdateChecker.Failure) async throws {
        let updates = try updates(fetch: github(status: status, json: json))
        await checked(updates) { $0.checkNow() }
        #expect(updates.notice == .failed(failure.localizedDescription))
    }

    @Test("A network failure says why")
    func offline() async throws {
        let updates = try updates { _ in throw URLError(.notConnectedToInternet) }
        await checked(updates) { $0.checkNow() }
        #expect(updates.notice == .failed(URLError(.notConnectedToInternet).localizedDescription))
    }

    @Test("Automatic checks happen at most once a day")
    func interval() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        #expect(UpdateChecker.isDue(lastChecked: nil, now: now))
        #expect(!UpdateChecker.isDue(lastChecked: now, now: now))
        #expect(!UpdateChecker.isDue(lastChecked: now.addingTimeInterval(-86_399), now: now))
        #expect(UpdateChecker.isDue(lastChecked: now.addingTimeInterval(-86_400), now: now))
        #expect(UpdateChecker.isDue(lastChecked: now.addingTimeInterval(3600), now: now), "Clock set back")
    }

    @Test("An automatic check announces a newer release, and not again that day")
    func automatic() async throws {
        let updates = try updates()
        await checked(updates) { $0.checkAutomaticallyIfDue() }
        #expect(try updates.notice == .available(v("0.3.0"), current: v("0.2.0")))
        #expect(!updates.isCheckingManually)
        updates.dismiss()

        updates.checkAutomaticallyIfDue()
        #expect(updates.task == nil)
        #expect(updates.notice == nil)
    }

    @Test("Automatic checks say nothing when up to date or failing", arguments: [(200, "0.3.0"), (429, "0.2.0")])
    func automaticQuiet(_ status: Int, _ current: String) async throws {
        let updates = try updates(current: current, fetch: github(status: status))
        await checked(updates) { $0.checkAutomaticallyIfDue() }
        #expect(updates.notice == nil)
    }

    @Test("A check from the menu says when it's up to date")
    func upToDate() async throws {
        let updates = try updates(current: "0.3.0")
        await checked(updates) { $0.checkNow() }
        #expect(try updates.notice == .upToDate(v("0.3.0")))
    }

    @Test("Skipping silences automatic checks for that version, not later ones or the menu")
    func skipping() async throws {
        let updates = try updates()
        await checked(updates) { $0.checkAutomaticallyIfDue() }
        updates.dismiss(skipping: true)

        defaults.removeObject(forKey: UpdateChecker.lastCheckedKey)
        await checked(updates) { $0.checkAutomaticallyIfDue() }
        #expect(updates.notice == nil)

        await checked(updates) { $0.checkNow() }
        #expect(try updates.notice == .available(v("0.3.0"), current: v("0.2.0")))
        updates.dismiss()

        defaults.removeObject(forKey: UpdateChecker.lastCheckedKey)
        let later = try self.updates(fetch: github(json: #"{"tag_name": "v0.3.1"}"#))
        await checked(later) { $0.checkAutomaticallyIfDue() }
        #expect(try later.notice == .available(v("0.3.1"), current: v("0.2.0")))
    }

    @Test("Turning automatic checks off stops them; turning them on checks")
    func toggle() async throws {
        let updates = try updates()
        updates.checksAutomatically = false
        updates.checkAutomaticallyIfDue()
        #expect(updates.task == nil)
        #expect(try !self.updates().checksAutomatically, "Remembered")

        await checked(updates) { $0.checksAutomatically = true }
        #expect(updates.notice != nil)
    }

    @Test("Asking from the menu during an automatic check answers that check")
    func upgrade() async throws {
        try await confirmation(expectedCount: 1) { asked async throws in
            let updates = try updates { request in
                asked()
                return try await github()(request)
            }
            updates.checkAutomaticallyIfDue()
            await checked(updates) { $0.checkNow() }
            #expect(try updates.notice == .available(v("0.3.0"), current: v("0.2.0")))
            #expect(!updates.isCheckingManually)
        }
    }

    @Test("Without a version number, a check from the menu says so and automatic checks don't run")
    func noVersion() throws {
        let updates = try updates(current: nil)
        updates.checkAutomaticallyIfDue()
        #expect(updates.notice == nil)
        updates.checkNow()
        #expect(updates.notice == .failed("This copy of Inscribe has no version number."))
    }

    @Test("Cancelling or quitting leaves nothing to show")
    func cancel() async throws {
        let updates = try updates { request in
            try await Task.sleep(for: .seconds(60))
            return try await github()(request)
        }
        updates.checkNow()
        #expect(updates.isCheckingManually)
        let task = try #require(updates.task)
        updates.cancel()
        await task.value
        #expect(!updates.isCheckingManually)
        #expect(updates.notice == nil)

        let quitting = try self.updates()
        await checked(quitting) { $0.checkNow() }
        quitting.stop()
        #expect(quitting.notice == nil)
    }
}
