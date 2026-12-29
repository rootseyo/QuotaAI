import XCTest
@testable import QuotaAI

final class ClaudeCLIClientTests: XCTestCase {
    private let seoul = TimeZone(identifier: "Asia/Seoul")!

    private func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int, _ min: Int = 0) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = seoul
        return calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
    }

    /// Captured from `claude -p /usage --output-format json` (Claude Code 2.1.332).
    private let sample = """
    You are currently using your subscription to power your Claude Code usage

    Current session: 25% used · resets Nov 28 at 9:40pm (Asia/Seoul)
    Current week (all models): 4% used · resets Dec 5 at 9am (Asia/Seoul)

    What's contributing to your usage?
    Approximate · sessions on this machine only · shares overlap

    Last 24h · 105 requests · 5 sessions
      38%  Start fresh when you switch tasks · run /clear
    """

    func testParsesSessionAndWeekly() {
        let now = date(2026, 11, 28, 15)
        let reading = ClaudeCLIClient.parseUsage(sample, now: now)
        XCTAssertEqual(reading.fiveHour?.usedPercent, 25)
        XCTAssertEqual(reading.fiveHour?.resetsAt, date(2026, 11, 28, 21, 40))
        XCTAssertEqual(reading.weekly?.usedPercent, 4)
        XCTAssertEqual(reading.weekly?.resetsAt, date(2026, 12, 5, 9))
        XCTAssertNil(reading.weeklyOpus)
        // "38%" tip lines have no "used" and are ignored.
        XCTAssertNil(reading.weeklySonnet)
    }

    func testParsesModelSpecificWeeklyAndMissingSession() {
        let text = """
        Current week (all models): 61% used · resets Jan 2 at 12am (Asia/Seoul)
        Current week (Sonnet only): 80.5% used · resets Jan 2 at 12pm (Asia/Seoul)
        Current week (Opus): 100% used
        """
        let reading = ClaudeCLIClient.parseUsage(text, now: date(2026, 12, 30, 10))
        XCTAssertNil(reading.fiveHour)
        XCTAssertEqual(reading.weekly?.resetsAt, date(2027, 1, 2, 0), "rolls over to next year")
        XCTAssertEqual(reading.weeklySonnet?.usedPercent, 80.5)
        XCTAssertEqual(reading.weeklySonnet?.resetsAt, date(2027, 1, 2, 12))
        XCTAssertEqual(reading.weeklyOpus?.usedPercent, 100)
        XCTAssertNil(reading.weeklyOpus?.resetsAt)
    }

    func testTimeOnlyResetIsTodayOrTomorrow() {
        let now = date(2026, 11, 28, 22)
        XCTAssertEqual(ClaudeCLIClient.resetDate(in: "resets 11pm (Asia/Seoul)", now: now), date(2026, 11, 28, 23))
        XCTAssertEqual(ClaudeCLIClient.resetDate(in: "resets 9:30am (Asia/Seoul)", now: now), date(2026, 11, 29, 9, 30))
    }

    /// Captured from Claude Code 2.1.356: the year appears when it differs from now.
    func testParsesResetWithExplicitYear() {
        let text = """
        Current session: 40% used · 1h 30m of 5h · resets Dec 30 at 12:50am (Asia/Seoul)
        Current week (all models): 41% used · day 4 of 7 · resets Jan 2, 2027 at 9am (Asia/Seoul)
        """
        let reading = ClaudeCLIClient.parseUsage(text, now: date(2026, 12, 29, 21, 20))
        XCTAssertEqual(reading.fiveHour?.usedPercent, 40)
        XCTAssertEqual(reading.fiveHour?.resetsAt, date(2026, 12, 30, 0, 50))
        XCTAssertEqual(reading.weekly?.usedPercent, 41)
        XCTAssertEqual(reading.weekly?.resetsAt, date(2027, 1, 2, 9))
    }

    func testUnrecognisedTextIsEmpty() {
        XCTAssertTrue(ClaudeCLIClient.parseUsage("/usage is only available for subscription plans", now: Date()).isEmpty)
    }

    func testUsageArgumentsDisableHooksAndPersistence() {
        XCTAssertTrue(ClaudeCLIClient.usageArguments.contains("--no-session-persistence"))
        XCTAssertTrue(ClaudeCLIClient.usageArguments.contains(#"{"disableAllHooks":true}"#))
    }

    /// Opt-in: runs the real `claude` CLI (no model call, no cost).
    func testLiveCLI() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CLAUDE_CLI_LIVE_TEST"] == "1")
        let executable = try XCTUnwrap(ClaudeCLIClient.resolveExecutable())
        let reading = try await ClaudeCLIClient.readUsage(executable: executable)
        XCTAssertNotNil(reading.weekly)
        _ = try await ClaudeCLIClient.readPlan(executable: executable)
    }

    // MARK: - Provider wiring

    private func provider(cli: ClaudeCLISource, prompts: PromptLog? = nil) -> ClaudeProvider {
        var provider = ClaudeProvider()
        provider.cli = cli
        provider.cliCache = ClaudeCLICache()
        provider.cache = ClaudeSessionCache()
        provider.credentialsLoader = { allowPrompt in
            prompts?.record(allowPrompt)
            return ClaudeProvider.Credentials(accessToken: "oauth", expiresAt: Date().addingTimeInterval(3600), subscriptionType: "max")
        }
        provider.transport = ClaudeTransport(usage: { _ in
            ClaudeProvider.UsageResponse(sevenDay: .init(utilization: 50, resetsAt: nil))
        })
        return provider
    }

    func testCLIIsPreferredAndCached() async throws {
        let counter = CallCounter()
        let cli = ClaudeCLISource(
            executable: { URL(fileURLWithPath: "/usr/bin/true") },
            readUsage: { _ in
                await counter.bump()
                return .init(weekly: .init(usedPercent: 10, resetsAt: nil))
            },
            readPlan: { _ in "pro" }
        )
        let provider = provider(cli: cli)
        let usage = try await provider.fetch(forceRefresh: false)
        _ = try await provider.fetch(forceRefresh: false)
        XCTAssertEqual(usage.planName, "Pro")
        XCTAssertEqual(usage.windows.map(\.label), [L("Weekly limit")])
        XCTAssertEqual(usage.windows.first?.usedPercent, 10)
        let calls = await counter.value
        XCTAssertEqual(calls, 1, "second fetch within the poll interval reuses the CLI reading")
    }

    func testExplicitRefreshFallsBackToOAuthWhenCLIFails() async throws {
        let cli = ClaudeCLISource(
            executable: { URL(fileURLWithPath: "/usr/bin/true") },
            readUsage: { _ in throw ClaudeCLIClient.CLIError.parseFailed },
            readPlan: { _ in nil }
        )
        let prompts = PromptLog()
        let usage = try await provider(cli: cli, prompts: prompts).fetch(forceRefresh: true)
        XCTAssertEqual(usage.planName, "Max")
        XCTAssertEqual(usage.windows.first?.usedPercent, 50)
        XCTAssertEqual(prompts.values, [true], "an explicit refresh may ask for Keychain access")
    }

    func testBackgroundRefreshDoesNotFallBackWhenCLIFails() async {
        let cli = ClaudeCLISource(
            executable: { URL(fileURLWithPath: "/usr/bin/true") },
            readUsage: { _ in throw ClaudeCLIClient.CLIError.timeout },
            readPlan: { _ in nil }
        )
        let prompts = PromptLog()
        do {
            _ = try await provider(cli: cli, prompts: prompts).fetch(forceRefresh: false)
            XCTFail("expected the CLI error")
        } catch {
            XCTAssertEqual(error as? ClaudeCLIClient.CLIError, .timeout)
        }
        XCTAssertEqual(prompts.values, [], "credentials must not be read on a background CLI failure")
    }

    func testFallsBackToOAuthWhenCLIMissing() async throws {
        let cli = ClaudeCLISource(
            executable: { nil },
            readUsage: { _ in XCTFail("not installed"); throw ClaudeCLIClient.CLIError.notInstalled },
            readPlan: { _ in nil }
        )
        let prompts = PromptLog()
        let provider = provider(cli: cli, prompts: prompts)
        let usage = try await provider.fetch(forceRefresh: false)
        XCTAssertEqual(usage.windows.first?.usedPercent, 50)
        _ = try await provider.fetch(forceRefresh: true)
        XCTAssertEqual(prompts.values, [false, true], "only the explicit refresh may prompt")
    }

    // MARK: - Cache

    /// Reports 10%, 20%, ... on successive runs, each slow enough to overlap.
    private func slowReader(_ counter: CallCounter) -> ClaudeCLICache.UsageReader {
        {
            let run = await counter.next()
            try await Task.sleep(nanoseconds: 200_000_000)
            return .init(weekly: .init(usedPercent: Double(run * 10), resetsAt: nil))
        }
    }

    func testRefreshDuringRunReturnsTheNewReading() async throws {
        let cache = ClaudeCLICache()
        let counter = CallCounter()
        let read = slowReader(counter)
        _ = try await cache.reading(now: Date(), forceRefresh: true, readUsage: read)
        async let first = cache.reading(now: Date(), forceRefresh: true, readUsage: read)
        async let second = cache.reading(now: Date(), forceRefresh: true, readUsage: read)
        let percents = try await [first, second].map { $0.reading.weekly?.usedPercent }
        XCTAssertEqual(percents, [20, 20])
        let calls = await counter.value
        XCTAssertEqual(calls, 2, "overlapping refreshes share one run")
    }

    func testFirstConcurrentReadsShareOneRun() async throws {
        let cache = ClaudeCLICache()
        let counter = CallCounter()
        let read = slowReader(counter)
        async let first = cache.reading(now: Date(), forceRefresh: false, readUsage: read)
        async let second = cache.reading(now: Date(), forceRefresh: false, readUsage: read)
        _ = try await (first, second)
        let calls = await counter.value
        XCTAssertEqual(calls, 1)
    }

    func testPollsOnEveryTickOfAnEqualTimer() async throws {
        let cache = ClaudeCLICache()
        let counter = CallCounter()
        let read = slowReader(counter)
        let start = Date()
        _ = try await cache.reading(now: start, forceRefresh: false, readUsage: read)
        _ = try await cache.reading(now: start.addingTimeInterval(240), forceRefresh: false, readUsage: read)
        var calls = await counter.value
        XCTAssertEqual(calls, 1, "still cached within the poll interval")
        _ = try await cache.reading(now: start.addingTimeInterval(299.9), forceRefresh: false, readUsage: read)
        calls = await counter.value
        XCTAssertEqual(calls, 2, "a slightly early 5-minute tick must poll")
    }

    func testBackgroundRetryWaitsAfterFailure() async throws {
        let cache = ClaudeCLICache()
        let counter = CallCounter()
        let fail: ClaudeCLICache.UsageReader = {
            _ = await counter.next()
            throw ClaudeCLIClient.CLIError.timeout
        }
        let start = Date()
        for (offset, force, expected) in [(0.0, false, 1), (30, false, 1), (30, true, 2), (90, false, 3)] {
            do {
                _ = try await cache.reading(now: start.addingTimeInterval(offset), forceRefresh: force, readUsage: fail)
                XCTFail("expected the CLI error")
            } catch {
                XCTAssertEqual(error as? ClaudeCLIClient.CLIError, .timeout)
            }
            let calls = await counter.value
            XCTAssertEqual(calls, expected, "offset \(offset), force \(force)")
        }
    }

    func testPlanRetryWaitsAfterFailure() async throws {
        let cache = ClaudeCLICache()
        let counter = CallCounter()
        let read: ClaudeCLICache.PlanReader = {
            if await counter.next() == 1 { throw ClaudeCLIClient.CLIError.timeout }
            return "pro"
        }
        let start = Date()
        for offset in [0.0, 30] {
            let plan = try? await cache.plan(now: start.addingTimeInterval(offset), readPlan: read)
            XCTAssertNil(plan ?? nil)
        }
        var calls = await counter.value
        XCTAssertEqual(calls, 1)
        let plan = try await cache.plan(now: start.addingTimeInterval(90), readPlan: read)
        XCTAssertEqual(plan, "pro")
        calls = await counter.value
        XCTAssertEqual(calls, 2)
    }

    func testCLIErrorsHaveReadableMessages() {
        XCTAssertEqual(ClaudeCLIClient.CLIError.timeout.localizedDescription, L("Claude Code took too long to report usage"))
        XCTAssertEqual(ClaudeError.keychainApprovalNeeded.localizedDescription,
                       L("Click Refresh to allow reading Claude Code's sign-in from the Keychain"))
    }
}

private final class PromptLog: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [Bool] = []
    func record(_ allowPrompt: Bool) { lock.withLock { recorded.append(allowPrompt) } }
    var values: [Bool] { lock.withLock { recorded } }
}

private actor CallCounter {
    var value = 0
    func bump() { value += 1 }
    func next() -> Int { value += 1; return value }
}
