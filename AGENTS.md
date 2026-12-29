# QuotaAI — Agent Context

macOS menu bar app (SwiftUI, Swift Package, macOS 14+) showing AI coding usage
limits for Codex (multiple accounts), Cursor, Claude Code, Gemini, Claude API reporting, and
pay-as-you-go balances for OpenRouter, DeepSeek, Kimi, Z.ai, and Venice.
Repository: https://github.com/rootseyo/QuotaAI. Upstream release history lives in
CHANGELOG.md. Run the test suite with `swift test`.

**If `HANDOFF.md` exists in the repo root, read it first.** It is the
gitignored, machine-local session handoff (current state, pending work,
announcement drafts, environment specifics) and complements this file.

## Architecture

- One file per provider in `Sources/QuotaAI/Providers/`, each implementing
  the `UsageProvider` protocol (`id`, `displayName`, `shortCode`, `isDetected`,
  `fetch() -> ProviderUsage`, optional `assessCredential()`,
  `credentialHelpText`, `apiKeyPlaceholder`, `dashboardURL`). Built by
  `UsageStore.defaultProviders(extraAccounts:)` — the list is DYNAMIC: extra
  Codex accounts (`CodexProvider(accountConfig:)`, id `codex:<uuid>`) are
  inserted after the primary `codex`, and `UsageStore.rebuildProviders()` runs
  when `SettingsStore.codexExtraAccounts` changes.
- `UsageStore` (@MainActor ObservableObject): per-provider `ProviderState`
  (`loading`/`ready`/`stale`/`error`), refresh timer, `DispatchSource` file
  watcher on the newest Codex session file, wake/credential-change observers,
  menu bar title/entries + spoken `menuBarAccessibilityDescription`, and the
  post-refresh `StatusSnapshotWriter` call.
- `SettingsStore` (UserDefaults): per-provider visibility (`auto`/`on`/`off`;
  `auto` = show only when `isDetected`), refresh interval (30s/1m/5m),
  notifications + thresholds, count direction, reset-time style, menu bar
  style (full/compact/icon), `agentAccessEnabled`, `codexExtraAccounts`
  (`[CodexAccountConfig]`, JSON), `subscriptionRenewals`
  (`[providerID: SubscriptionRenewal]`, JSON).
- UI: `MenuContent` (dropdown with a display-bounded scrolling provider list
  and a fixed footer; short lists shrink to their content; provider sections live in
  `ProviderUsageSections.swift` and are shared with `UsageDetailsView`, the
  ⌘D / `quotaai://details` window), `Settings/` (one file per tab of the native
  Settings window: General / Providers / Display / Alerts; includes
  `CodexAccountsSection` with auto-discovery of `~/.codex-*` homes and
  `CodexSubscriptionSettings`), `AboutWindow`. Menu bar title is a rendered
  `NSImage` (`MenuBarTitleRenderer`) with an `accessibilityDescription`.
- Shared plumbing: `CLITool` (`Providers/CLITool.swift`) finds and runs the
  user's `claude`/`codex` binaries — install-path + PATH + `zsh -lc` lookup
  (hits cached only), augmented PATH, handler-based runner with timeout.
  API-key providers use `HTTP.bearerJSON`/`bearerGet` (`Models.swift`); their
  error enums conform to `APIKeyHTTPError` (`badResponse`/`invalidKey`/
  `httpStatus`) so messages stay provider-specific. `UsageStore` evaluates
  `isDetected` once per refresh (`detectedProviderIDs`), skips a non-forced
  fetch while the same provider is already in flight, and debounces Codex
  session-file events by 1 s.
- Cross-cutting: `CredentialAssessment` (key-type detection + plain-language
  explainers), `UsageMeterSeverity` (shared 60/85% thresholds, symbols,
  spoken qualifiers), `NotificationManager` (`ThresholdTracker`,
  `RenewalTracker`), `SubscriptionRenewal` (anniversary math; billing dates
  are NEVER merged with usage windows), `ErrorRedaction`, `Diagnostics`,
  `DebugLog` (`QUOTAAI_DEBUG=1` stderr tracing; never credentials).
- Agent/CLI interface (v1.9.0): opt-in `status.json` snapshot in Application
  Support written by `StatusSnapshotWriter` after each refresh; shared schema
  lives in the `QuotaAIStatusKit` library target; `quotaai-cli` is a
  read-only executable product installed as `Contents/Helpers/quotaai`.
  GOTCHA: the product MUST stay named `quotaai-cli` and ship in `Helpers/`
  — "quotaai" and "QuotaAI" clobber each other on case-insensitive APFS
  (both in `.build/release/` and in `Contents/MacOS/`). Schema doc:
  docs/AGENT_INTERFACE.md (additive changes only within schemaVersion 1).
  `quotaai skill` prints `docs/agent-skill/SKILL.md`, embedded as
  `AgentSkill.markdown` — a test enforces byte identity, so edit the .md and
  regenerate the Swift constant together (see Conventions).

## Provider data sources (validated formats)

- **Codex** (v1.11.0+): primary source is the Codex CLI app-server protocol.
  `CodexAppServerClient` spawns `codex app-server` (resolved from
  /opt/homebrew/bin, /usr/local/bin, ~/.local/bin, PATH, then `zsh -lc`),
  speaks newline-delimited JSON-RPC over stdio: `initialize` (clientInfo) →
  `initialized` notification → `account/read` (`{account:{email,planType}}`
  or `account:null`) → `account/rateLimits/read` (`rateLimits.primary/
  secondary{usedPercent,windowDurationMins,resetsAt(epoch s)}`, `credits`,
  `planType`; error "authentication required" when signed out). Pipelining
  all four lines up front is fine; skip lines without our ids. ~1 s round
  trip; process is terminated afterwards — never persistent. Polled at most
  every 5 min per account (`CodexAppServerClient.pollInterval`), cached in
  `CodexAccountCache`. Extra accounts = `CodexAccountConfig` entries in
  `SettingsStore.codexExtraAccounts`, each with its own `CODEX_HOME`; the
  user signs in via `mkdir -p <home> && CODEX_HOME=<home> codex login` (Codex refuses a nonexistent CODEX_HOME) — QuotaAI never logs
  in or reads auth.json. The protocol has NO account-switch method;
  `~/.codex/accounts.json` is written by the Codex desktop app only.
  FALLBACK (primary account only): parse newest
  `~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl` backwards for the last
  `rate_limits` snapshot (`primary`/`secondary`, `used_percent`, `resets_at`,
  `plan_type`); also preferred when its timestamp is newer than the cache.
  `quotaai` tracing: `QUOTAAI_DEBUG=1` (DebugLog) prints structural
  info to stderr — NOTE: when launched directly from a shell (not via `open`)
  the initial refresh may not complete; test with `open`.
- **Cursor**: reads `cursorAuth/accessToken` from
  `~/Library/Application Support/Cursor/User/globalStorage/state.vscdb`
  (SQLite, read-only, queried in place — the DB is multi-GB, do not copy it).
  Cookie is `WorkosCursorSessionToken=<jwt-sub>::<token>` (percent-encoded);
  the `sub` claim MUST come from the JWT payload — the short `userId` from
  `~/.cursor/cli-config.json` only works on the legacy `/api/usage` endpoint,
  not `GET https://cursor.com/api/usage-summary`. Summary has
  `individualUsage.plan.{totalPercentUsed,autoPercentUsed,apiPercentUsed}`,
  with fallbacks to `individualUsage.overall` and `teamUsage.pooled`
  (used/limit cents) for team/enterprise accounts.
- **Claude** (macOS): PRIMARY source is the user's `claude` CLI
  (`ClaudeCLIClient`): `claude -p /usage --output-format json
  --no-session-persistence --settings '{"disableAllHooks":true}'` runs the
  local `/usage` command (no model call, ~1.5 s, cwd = temp dir) and its JSON
  `result` text is parsed (`Current session: N% used · resets Nov 28 at
  9:40pm (Asia/Seoul)`, `Current week (all models|Sonnet only|Opus): …`; the
  year is printed only when it differs from now, `resets Jan 2, 2027 at 9am`).
  Plan from `claude auth status --json` (`subscriptionType`,
  hourly). Polled at most every 5 min (`ClaudeCLICache`) unless forced,
  measured from the start of a run; background retries wait 60 s after a
  failure. Claude Code reads/renews its own creds, so no Keychain prompt and no expiry
  handling. Use `CLITool.run` — `Process.waitUntilExit()` hung on the
  cooperative pool. A CLI failure/unparsed text falls back to OAuth ONLY on
  an explicit (forced) refresh; background refreshes rethrow so the last
  reading goes stale (no surprise password prompt). OAuth is also used when
  the CLI is not installed. OAuth creds from `~/.claude/.credentials.json`,
  falling back to Keychain item `Claude Code-credentials`, which belongs to
  Claude Code and can prompt for the login password. Background reads disable
  Keychain interaction (`SecKeychainSetUserInteractionAllowed(false)` under a
  lock; `kSecUseAuthenticationUIFail` does NOT suppress this ACL dialog) and
  report "click Refresh to allow"; only a forced refresh may prompt.
  `expiresAt` is in **milliseconds**.
  READ-ONLY (macOS and Windows): QuotaAI NEVER refreshes the token. Anthropic
  refresh tokens are single-use, so refreshing Claude Code's token would sign
  Claude Code out. An expired token (or a 401) is reported as "sign-in
  expired — run Claude Code once"; Claude Code renews it itself. Usage:
  `GET https://api.anthropic.com/api/oauth/usage` with
  `anthropic-beta: oauth-2025-04-20` and a `claude-code/x.y.z` User-Agent;
  windows `five_hour`/`seven_day`/`seven_day_opus`/`seven_day_sonnet` with
  `utilization` percent and `resets_at` ISO8601 (Pro may omit `five_hour`).
  The usage rate limit is shared with Claude Code, so `ClaudeSessionCache`
  (actor, memory only, keyed by a SHA-256 of the access token) coalesces
  requests, backs off on 429 (`Retry-After`, else 60 s), and reuses usage
  < 55 s old unless `forceRefresh`.
- **Claude API** (`claude-api`, v1.12.0): separate from subscription Claude.
  Keychain API key must have organization reporting access. Read-only GET
  `/v1/organizations/cost_report` and `/v1/organizations/usage_report/messages`
  return organization-wide UTC monthly spend and token categories. Costs are
  decimal-string cents; convert to USD. Daily report end is next UTC midnight
  to include today's partial bucket. Paginate both reports. Cache for five
  minutes (60-second failure cooldown), keyed by credential digest and month;
  explicit menu/CLI refresh bypasses successful cached reports. Concurrent
  refreshes share a request; failed refreshes cannot reuse an old cached success.
  Actual coverage `periodEnd` comes from returned bucket ends, capped at fetch
  time, using the older of cost and token coverage. API `asOf` is last checked;
  do not claim the current day is reported just because a fetch succeeded.
  do not log keys or response bodies. No public prepaid-credit endpoint:
  explicitly unavailable plus billing link, never an estimated balance.
  `ProviderUsage.apiUsage` holds the detail; `.spent` balance supports menu
  summaries and old CLI readers. Key changes clear state and ignore old fetches.
- **Gemini**: OAuth creds from `~/.gemini/oauth_creds.json` (`expiry_date` in
  ms). Refresh via `oauth2.googleapis.com/token` with the Gemini CLI's public
  installed-app client (constants in `GeminiProvider`, split into string
  fragments only so GitHub secret scanning doesn't false-positive — Google
  documents installed-app secrets as non-confidential). Quota: POST
  `https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuota` (body
  `{"project": id}` when `:loadCodeAssist` returns one); buckets have
  `modelId`, `remainingFraction` (0..1 remaining, invert for used), `resetTime`.

## Ground rules (project's core promise — do not violate)

- Credentials are read fresh from the other apps' own stores on each refresh,
  never written to disk, never logged, never sent anywhere except that
  provider's own API. Refreshed tokens live in memory only.
- `isDetected` must be cheap and prompt-free: file existence only. No Keychain
  reads (prompts), no network. (Claude's Keychain check uses
  `SecItemCopyMatching` without returning data, which does not prompt.)
- No analytics/telemetry, no third-party dependencies.
- Reading the desktop app containers (Claude.app cookies, Gemini.app auth blob)
  was considered and REJECTED: values are AES-encrypted via Keychain
  "Safe Storage" keys; decrypting them is fragile and trust-damaging. The CLI
  credential files are the intended source.

## Build / test

```bash
swift build                 # NOTE: run outside the tool sandbox; SwiftPM's own
                            # sandbox conflicts and errors with "sandbox_apply:
                            # Operation not permitted". Use full permissions.
swift test                  # live-network tests are opt-in via env
                            # (CURSOR_LIVE_TEST=1) and skip by default.
scripts/bundle.sh [--install]   # builds QuotaAI.app (ad-hoc signed by default)
```

- CI (`.github/workflows/ci.yml`) runs build+test on `macos-15` for push/PR.
- `.github/workflows/release.yml` is manual-dispatch only; releases are cut
  LOCALLY (see runbook below), so its signing secrets are not configured.

## Releases

See [docs/RELEASING.md](docs/RELEASING.md) for local signing, notarization,
and publishing to the QuotaAI GitHub repository. The manual release workflow
requires the repository's own signing and notarization credentials.
Generated app bundles, archives, and appcasts are gitignored.

## Conventions

- Keep PR titles human-readable — the release workflow uses
  `generate_release_notes: true`, so they become the changelog.
- Use GitHub Issues for public bug reports and feature requests.
- Author commits with a real identity; the repo's initial history was recreated
  once to strip a secret-scanner false positive, so avoid rewriting history.
- Localization: every user-facing string goes through `L()` and gets en + es
  entries in `Sources/QuotaAI/Resources/Localizable.xcstrings`; then run
  `xcrun xcstringstool compile Sources/QuotaAI/Resources/Localizable.xcstrings
  --output-directory Sources/QuotaAI/Resources` (bundle.sh does this too).
  CLI output and docs are English-only.
- Agent skill: `docs/agent-skill/SKILL.md` is canonical; after editing it,
  regenerate `Sources/QuotaAIStatusKit/AgentSkill.swift` so the raw-string
  constant is byte-identical (`AgentSkillTests` fails otherwise).
- Snapshot schema (`QuotaAIStatusKit`): additive optional fields only
  within `schemaVersion` 1; update docs/AGENT_INTERFACE.md tables and the
  fixture test in the same change.
- Accessibility: every new meter/row is one accessibility element with a
  label + value; severity is never color-only (`UsageMeterSeverity`); state
  changes post `AccessibilityNotification.Announcement`.
- Delegation pattern that has worked: spec bounded implementation tasks to a
  subagent, then review every diff, run the suite, and live-test against the
  installed app before releasing. Subagents sometimes create a stray branch
  at HEAD — `git checkout main` carries the working tree back.
