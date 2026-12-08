import CryptoKit
import Foundation
import Security

/// Claude Code subscription usage.
///
/// Primary source: the user's `claude` CLI (`claude -p /usage`, see
/// `ClaudeCLIClient`). Claude Code reads and renews its own credentials, so
/// QuotaAI does not read the Keychain and expired tokens are not a concern.
///
/// Fallback: Anthropic's OAuth usage endpoint with the token Claude Code
/// stores locally (credentials file or Keychain). Used when the CLI is not
/// installed, or when the user explicitly refreshes after the CLI failed. A
/// background refresh never swaps a CLI failure for the Keychain: the last
/// reading turns stale instead, so a hiccup can't pop a password prompt.
///
/// Keychain prompts: Claude Code's Keychain item belongs to Claude Code, so
/// reading it may ask for the user's password. Background refreshes read it
/// with user interaction disabled; only an explicit Refresh may prompt.
/// Read-only: the token is read fresh on each fetch and never refreshed here.
/// Anthropic refresh tokens are single-use, so refreshing Claude Code's token
/// would sign Claude Code out. When the stored token has expired we report it
/// and wait for Claude Code to renew it the next time it runs.
struct ClaudeProvider: UsageProvider {
    let id = "claude"
    let displayName = "Claude"
    let shortCode = "Cl"

    var credentialsPath = NSHomeDirectory() + "/.claude/.credentials.json"
    var keychainService = "Claude Code-credentials"
    var cache: ClaudeSessionCache = ClaudeProvider.sharedCache
    var transport: ClaudeTransport = .live
    /// Overrides the on-disk/Keychain lookup (tests only). The argument says
    /// whether a Keychain prompt is allowed.
    var credentialsLoader: (@Sendable (_ allowKeychainPrompt: Bool) throws -> Credentials)?
    /// Primary CLI source; nil disables it.
    var cli: ClaudeCLISource? = .live
    var cliCache: ClaudeCLICache = ClaudeProvider.sharedCLICache

    static let sharedCache = ClaudeSessionCache()
    static let sharedCLICache = ClaudeCLICache()

    static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    static let betaHeader = "oauth-2025-04-20"
    static let userAgent = "claude-code/2.1.0"

    var isDetected: Bool {
        FileManager.default.fileExists(atPath: credentialsPath)
            || ClaudeCLIClient.knownExecutableExists()
            || Self.keychainItemExists(service: keychainService)
    }

    var dashboardURL: URL? {
        URL(string: "https://claude.ai/settings/usage")
    }

    func fetch() async throws -> ProviderUsage {
        try await fetch(forceRefresh: false)
    }

    func fetch(forceRefresh: Bool) async throws -> ProviderUsage {
        if let cli, let executable = cli.executable() {
            do {
                return try await fetchViaCLI(cli, executable: executable, forceRefresh: forceRefresh)
            } catch {
                // Background refreshes keep the CLI as the only source; the
                // store keeps showing the last reading as stale.
                guard forceRefresh else {
                    DebugLog.write("claude cli: failed (\(error)); background refresh, no fallback")
                    throw error
                }
                DebugLog.write("claude cli: failed (\(error)); falling back to OAuth usage")
            }
        }
        // A forced refresh is an explicit user action, so it may prompt.
        return try await fetchViaOAuth(forceRefresh: forceRefresh, allowKeychainPrompt: forceRefresh)
    }

    func fetchViaCLI(_ cli: ClaudeCLISource, executable: URL, forceRefresh: Bool) async throws -> ProviderUsage {
        let now = Date()
        let (reading, readAt) = try await cliCache.reading(now: now, forceRefresh: forceRefresh) {
            try await cli.readUsage(executable)
        }
        let plan = (try? await cliCache.plan(now: now) { try await cli.readPlan(executable) }) ?? nil
        DebugLog.write("claude cli: ok (5h: \(reading.fiveHour != nil), weekly: \(reading.weekly != nil))")
        return Self.usage(from: reading, plan: plan, asOf: readAt)
    }

    func fetchViaOAuth(forceRefresh: Bool, allowKeychainPrompt: Bool) async throws -> ProviderUsage {
        let stored = try credentialsLoader?(allowKeychainPrompt)
            ?? loadCredentials(allowKeychainPrompt: allowKeychainPrompt)
        let now = Date()
        let response = try await cache.usage(
            stored: stored, now: now, forceRefresh: forceRefresh, transport: transport
        )
        return Self.usage(from: response, plan: stored.subscriptionType, now: now)
    }

    // MARK: - Credentials

    struct Credentials: Equatable, Sendable {
        var accessToken: String
        var expiresAt: Date?
        var subscriptionType: String?

        var isExpired: Bool { isExpired(at: Date()) }

        func isExpired(at now: Date) -> Bool {
            guard let expiresAt else { return false }
            // Treat a token about to expire as expired to avoid a racing 401.
            return expiresAt.timeIntervalSince(now) < 30
        }

        /// Stable, non-reversible identity of the stored token. Changes when
        /// Claude Code renews it or the user signs in again.
        var identity: String {
            SHA256.hash(data: Data(accessToken.utf8))
                .map { String(format: "%02x", $0) }.joined()
        }
    }

    private struct CredentialsFile: Decodable {
        struct OAuth: Decodable {
            let accessToken: String
            let expiresAt: Double?
            let subscriptionType: String?
        }
        let claudeAiOauth: OAuth
    }

    func loadCredentials(allowKeychainPrompt: Bool) throws -> Credentials {
        if let data = FileManager.default.contents(atPath: credentialsPath),
           let creds = Self.decodeCredentials(data) {
            return creds
        }
        switch Self.keychainSecret(service: keychainService, allowPrompt: allowKeychainPrompt) {
        case .found(let data):
            if let creds = Self.decodeCredentials(data) { return creds }
        case .needsApproval:
            throw ClaudeError.keychainApprovalNeeded
        case .unavailable:
            break
        }
        throw ClaudeError.notSignedIn
    }

    static func decodeCredentials(_ data: Data) -> Credentials? {
        guard let file = try? JSONDecoder().decode(CredentialsFile.self, from: data),
              !file.claudeAiOauth.accessToken.isEmpty else {
            return nil
        }
        let expiresAt = file.claudeAiOauth.expiresAt.map {
            // Anthropic stores expiry in milliseconds since epoch.
            Date(timeIntervalSince1970: $0 / 1000)
        }
        return Credentials(
            accessToken: file.claudeAiOauth.accessToken,
            expiresAt: expiresAt,
            subscriptionType: file.claudeAiOauth.subscriptionType
        )
    }

    // MARK: - Networking

    static func fetchUsage(accessToken: String) async throws -> UsageResponse {
        var request = URLRequest(url: usageURL)
        request.timeoutInterval = 20
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(betaHeader, forHTTPHeaderField: "anthropic-beta")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        let (data, response) = try await HTTP.session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ClaudeError.badResponse }
        if http.statusCode == 401 { throw ClaudeError.unauthorized }
        if http.statusCode == 429 { throw ClaudeError.rateLimited(retryAfter: retryAfter(http)) }
        guard http.statusCode == 200 else { throw ClaudeError.httpStatus(http.statusCode) }
        guard let decoded = try? JSONDecoder().decode(UsageResponse.self, from: data) else {
            throw ClaudeError.badResponse
        }
        return decoded
    }

    /// `Retry-After` in seconds (the HTTP-date form is not used by Anthropic).
    static func retryAfter(_ response: HTTPURLResponse) -> TimeInterval? {
        guard let value = response.value(forHTTPHeaderField: "Retry-After"),
              let seconds = TimeInterval(value.trimmingCharacters(in: .whitespaces)),
              seconds > 0 else { return nil }
        return seconds
    }

    // MARK: - Response mapping

    /// Windows are keyed dynamically; we pull the ones we display.
    struct UsageResponse: Decodable, Equatable, Sendable {
        struct Window: Decodable, Equatable, Sendable {
            let utilization: Double?
            let resetsAt: String?
            enum CodingKeys: String, CodingKey {
                case utilization
                case resetsAt = "resets_at"
            }
        }
        var fiveHour: Window?
        var sevenDay: Window?
        var sevenDayOpus: Window?
        var sevenDaySonnet: Window?

        enum CodingKeys: String, CodingKey {
            case fiveHour = "five_hour"
            case sevenDay = "seven_day"
            case sevenDayOpus = "seven_day_opus"
            case sevenDaySonnet = "seven_day_sonnet"
        }
    }

    static func usage(from reading: ClaudeCLIClient.Reading, plan: String?, asOf: Date) -> ProviderUsage {
        func window(_ w: ClaudeCLIClient.Reading.Window?, _ label: String) -> UsageWindow? {
            w.map { UsageWindow(label: label, usedPercent: $0.usedPercent, resetsAt: $0.resetsAt) }
        }
        let windows = [
            window(reading.fiveHour, L("5h limit")),
            window(reading.weekly, L("Weekly limit")),
            window(reading.weeklyOpus, L("Weekly (Opus)")),
            window(reading.weeklySonnet, L("Weekly (Sonnet)")),
        ].compactMap { $0 }
        return ProviderUsage(planName: plan?.capitalized, windows: windows, asOf: asOf)
    }

    static func usage(from response: UsageResponse, plan: String?, now: Date) -> ProviderUsage {
        func window(_ w: UsageResponse.Window?, _ label: String) -> UsageWindow? {
            guard let w, let utilization = w.utilization else { return nil }
            let resetsAt = w.resetsAt.flatMap {
                ISO8601DateFormatter.flexible.date(from: $0) ?? ISO8601DateFormatter.plain.date(from: $0)
            }
            return UsageWindow(label: label, usedPercent: max(0, min(100, utilization)), resetsAt: resetsAt)
        }

        let windows = [
            window(response.fiveHour, L("5h limit")),
            window(response.sevenDay, L("Weekly limit")),
            window(response.sevenDayOpus, L("Weekly (Opus)")),
            window(response.sevenDaySonnet, L("Weekly (Sonnet)")),
        ].compactMap { $0 }

        return ProviderUsage(planName: plan?.capitalized, windows: windows, asOf: now)
    }

    // MARK: - Keychain

    static func keychainItemExists(service: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnData as String: false,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    enum KeychainRead: Equatable {
        case found(Data)
        /// Reading needs the user's approval, which a background read may not ask for.
        case needsApproval
        /// Missing, denied, or unreadable.
        case unavailable
    }

    /// Serializes reads, because user interaction is a process-wide Keychain setting.
    private static let keychainLock = NSLock()

    /// Reads Claude Code's Keychain item. With `allowPrompt` false the read
    /// never shows the "allow access" dialog: it fails instead, and the
    /// caller asks the user to refresh explicitly. Once the user picks
    /// "Always Allow", silent reads succeed.
    ///
    /// `kSecUseAuthenticationUIFail` does not suppress this ACL dialog for
    /// file-based Keychain items (verified on macOS 26), so the deprecated
    /// process-wide switch is the only way to read without prompting.
    static func keychainSecret(service: String, allowPrompt: Bool) -> KeychainRead {
        guard keychainItemExists(service: service) else { return .unavailable }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status: OSStatus = keychainLock.withLock {
            if !allowPrompt { SecKeychainSetUserInteractionAllowed(false) }
            defer { if !allowPrompt { SecKeychainSetUserInteractionAllowed(true) } }
            return SecItemCopyMatching(query as CFDictionary, &result)
        }
        if status == errSecSuccess, let data = result as? Data { return .found(data) }
        if !allowPrompt, status == errSecInteractionNotAllowed || status == errSecAuthFailed {
            return .needsApproval
        }
        DebugLog.write("claude keychain: read failed (status \(status))")
        return .unavailable
    }
}

/// Seam over the `claude` CLI so the provider can be tested without it.
struct ClaudeCLISource: Sendable {
    var executable: @Sendable () -> URL?
    var readUsage: @Sendable (URL) async throws -> ClaudeCLIClient.Reading
    var readPlan: @Sendable (URL) async throws -> String?

    static let live = ClaudeCLISource(
        executable: { ClaudeCLIClient.resolveExecutable() },
        readUsage: { try await ClaudeCLIClient.readUsage(executable: $0) },
        readPlan: { try await ClaudeCLIClient.readPlan(executable: $0) }
    )
}

/// Network seam so the session logic can be tested without Anthropic.
struct ClaudeTransport: Sendable {
    var usage: @Sendable (_ accessToken: String) async throws -> ClaudeProvider.UsageResponse

    static let live = ClaudeTransport(
        usage: { try await ClaudeProvider.fetchUsage(accessToken: $0) }
    )
}

/// In-memory request state for the Claude provider (nothing is persisted):
/// - an expired stored token is reported without touching the network;
/// - concurrent usage requests share one call;
/// - after HTTP 429 it backs off (honouring `Retry-After`), because the usage
///   endpoint's rate limit is shared with Claude Code itself;
/// - a usage response younger than `minimumUsageInterval` is reused unless
///   the user explicitly refreshes.
/// State is keyed by `Credentials.identity`, so a renewed token starts fresh.
actor ClaudeSessionCache {
    static let minimumUsageInterval: TimeInterval = 55
    static let defaultUsageBackoff: TimeInterval = 60

    private var identity: String?
    private var usageBlockedUntil: Date?
    private var lastUsage: (response: ClaudeProvider.UsageResponse, at: Date)?
    private var usageTask: Task<ClaudeProvider.UsageResponse, Error>?

    func usage(
        stored: ClaudeProvider.Credentials,
        now: Date,
        forceRefresh: Bool,
        transport: ClaudeTransport
    ) async throws -> ClaudeProvider.UsageResponse {
        adopt(identity: stored.identity)

        if stored.isExpired(at: now) { throw ClaudeError.sessionExpired }
        if !forceRefresh, let last = lastUsage,
           now.timeIntervalSince(last.at) < Self.minimumUsageInterval {
            return last.response
        }
        if let until = usageBlockedUntil, until > now {
            throw ClaudeError.rateLimited(retryAfter: until.timeIntervalSince(now))
        }
        if let usageTask {
            return try await usageTask.value
        }

        let key = stored.identity
        let token = stored.accessToken
        let task = Task { try await transport.usage(token) }
        usageTask = task
        defer { if identity == key { usageTask = nil } }
        do {
            let response = try await task.value
            if identity == key { lastUsage = (response, Date()) }
            return response
        } catch ClaudeError.unauthorized {
            throw ClaudeError.sessionExpired
        } catch let error as ClaudeError {
            if identity == key, case .rateLimited(let retryAfter) = error {
                usageBlockedUntil = Date().addingTimeInterval(retryAfter ?? Self.defaultUsageBackoff)
            }
            throw error
        }
    }

    /// Drops all state when the stored token changes.
    private func adopt(identity newIdentity: String) {
        guard identity != newIdentity else { return }
        identity = newIdentity
        usageBlockedUntil = nil
        lastUsage = nil
        usageTask = nil
    }
}

enum ClaudeError: LocalizedError, Equatable {
    case notSignedIn
    case keychainApprovalNeeded
    case sessionExpired
    case unauthorized
    case rateLimited(retryAfter: TimeInterval?)
    case badResponse
    case httpStatus(Int)

    var errorDescription: String? {
        switch self {
        case .notSignedIn: return L("Not signed in to Claude Code")
        case .keychainApprovalNeeded:
            return L("Click Refresh to allow reading Claude Code's sign-in from the Keychain")
        case .sessionExpired, .unauthorized:
            return L("Claude Code sign-in expired — run Claude Code once to refresh it")
        case .rateLimited: return L("Anthropic rate-limited the usage request")
        case .badResponse: return L("Unexpected response from Anthropic")
        case .httpStatus(let code): return L("Anthropic returned HTTP \(code)")
        }
    }
}
