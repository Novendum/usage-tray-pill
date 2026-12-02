# Privacy

Usage Tray Pill is a local Windows utility. It has no UTP telemetry service, analytics service, advertising service, or UTP account system.

## Data stored by UTP

UTP stores settings, manual notes, cached usage percentages, reset timestamps, and local helper logs under `%APPDATA%\UsageTrayPill`. Normalized Antigravity quota data is stored in `antigravity-usage.json`; it contains no account identity or credential. Normalized OpenCode Go and Qwen quota data is stored in `opencode-go-usage.json` and `qwen-token-plan-usage.json`. Collector refresh-request and consumption markers also stay in this directory.

Normalized Codex usage is stored separately in `codex-usage.json`. Refresh workers do not write your settings or manual notes in `data.json`.

Per-provider collector schedule files store retry deadlines and pause state. OpenCode Go and Qwen caches and schedules also store a one-way revision hash of the active credential configuration to prevent reuse of another connection's quotas. These records contain no plaintext key or cookie.

When OpenCode Go is explicitly configured, version 2 of `opencode-go-credentials.json` contains the user-supplied API key encrypted with Windows DPAPI for the current Windows user. UTP does not write the plaintext key to disk. `OPENCODE_GO_API_KEY` can supply the key instead and takes precedence, unless you choose the key saved in UTP in the OpenCode Go setup dialog. Legacy version-1 cookie records are left intact without decryption or use until the user explicitly saves a replacement.

When Qwen Token Plan is explicitly configured, `qwen-token-plan-credentials.json` contains the user-supplied QwenCloud Cookie request-header value encrypted with Windows DPAPI for the current Windows user. The plaintext header is not written to disk by UTP.

With the optional Claude CLI source, `claude-accounts\<account>` holds a Claude CLI sign-in for each Claude Desktop account you signed in to through UTP. The Claude CLI writes these folders itself, its credentials included, with the same per-user protection as its sign-in in your user profile. UTP reads only the folder names, the account identifier in each folder's `.claude.json`, the e-mail address next to it to show it in the **Accounts** tab, and the write time of its credential file; it moves a folder into place when a sign-in finishes and removes one only when a newer sign-in for the same account replaces it, or when a sign-in was cancelled. Delete a folder to forget that account.

`claude-accounts-usage.json` keeps the last limits UTP read for each of those accounts for the **Accounts** tab, by account identifier and without e-mail addresses. UTP asks Claude about every kept account, one after another, only when you open that tab or choose **Refresh** there. Names you give accounts are saved in `data.json`.

Disabling OpenCode Go or Qwen preserves its credential and cache. Disabled Qwen collection sends no quota requests.

When notifications are on, `notifications-state.json` keeps, for each provider window, the last remaining percentage, its reset time and whether a warning was shown, so a restart does not repeat warnings. Windows shows the notification text (provider, window and percentage) and keeps it in its notification center according to your Windows settings.

An update started with **Check for updates** keeps the previous application folder next to the installation as `<folder>.previous-<version>`. UTP keeps one such backup and removes older backups it made itself; folders you made are left alone. The temporary `.utp-update-*` folder is removed after the update, and `update.log` in the data folder records when you updated and between which versions.

Do not include this directory in bug reports. Manual notes may contain information you entered yourself, and `claude-accounts` contains Claude sign-ins.

## Local data read by UTP

Depending on enabled features, UTP may read:

- the Windows process list to detect ChatGPT, Codex, Claude, Antigravity, fullscreen applications, and UTP-owned helpers;
- local ChatGPT/Codex installation paths to find an application icon;
- Claude Code statusline JSON sent directly to the configured UTP script;
- Claude Desktop's local `plan-usage-history.json` cache, and the signed-in account's identifier (`lastKnownAccountUuid`) in Claude Desktop's `config.json`;
- the signed-in account's identifier (`oauthAccount.accountUuid`) in the `.claude.json` of the Claude CLI and of each sign-in UTP keeps per account, to ask Claude for the account Claude Desktop uses;
- installed CLI executable paths, versions, and bounded command output for supported external quota adapters;
- UTP's own DPAPI-encrypted OpenCode Go API key after the user explicitly saves it;
- UTP's own DPAPI-encrypted QwenCloud dashboard credential after the user explicitly saves it.

UTP does not discover credentials in Claude, OpenCode, Qwen, or browser-owned storage; from Claude's settings files it reads only the account identifiers above and the e-mail address of each sign-in UTP keeps, never a token. Its OpenCode key is explicitly supplied through UTP or its dedicated environment variable. Provider CLIs manage their own sign-in; when you click to sign in to Claude, UTP only starts the Claude CLI's own sign-in window and never reads or passes credentials. The Antigravity adapter no longer reads process CSRF values or local language-server ports.

`UsageFileMonitor.cs` watches UTP usage caches and the configured Claude Desktop usage-history file. Watcher callbacks report file changes; the UI reads normalized quota data without sending file contents elsewhere.

## Network behavior

- ChatGPT/Codex usage is requested from the local Codex app-server process. That provider process may communicate with OpenAI under your existing sign-in.
- Antigravity usage is requested through its separately installed CLI, which may communicate with its provider under the user's sign-in. UTP has no direct Antigravity cloud, OAuth, or loopback fallback.
- When explicitly enabled, OpenCode Go usage is requested directly from `https://opencode.ai/zen/go/v1/usage` with the supplied Bearer API key. This is a usage query, not a model request. No UTP-operated proxy is involved.
- When explicitly enabled, Qwen Token Plan usage is requested from `https://home.qwencloud.com/tool/user/info.json` and `https://cs-data.qwencloud.com/data/api.json` with the user-supplied dashboard session. No UTP-operated proxy is involved.
- Only when you click **Check for updates**, UTP reads the release list of `Novendum/usage-tray-pill` from `https://api.github.com`. If you then choose **Update now**, it downloads that release's `SHA256SUMS.txt` and ZIP through the same API. GitHub answers each download with one redirect to its release-download host (`release-assets.githubusercontent.com`, `objects.githubusercontent.com` or `github-releases.githubusercontent.com`), and UTP refuses any other destination. These requests carry no usage data, settings or credentials. Like any download, GitHub sees your IP address and the `UsageTrayPill-Updater` user agent.
- UTP does not send usage data or credentials to a UTP-operated server.

Claude normally uses statusline data or its Desktop cache. The optional, explicitly selected isolated CLI usage source asks for control metadata without a user prompt or model request; unavailable account context remains unavailable.

## Uninstalling data

Startup, desktop, and Start-menu shortcuts can be removed independently. UTP does not automatically remove `%APPDATA%\UsageTrayPill`; delete that directory manually if you also want to remove cached settings, notes and the Claude sign-ins UTP keeps per account.

The optional Claude CLI source stores only normalized quota windows and status in `claude-control-usage.json`. Its control request disables transcript-behavior scanning and sends no user message. Provider CLIs manage their own sign-in; UTP does not copy their credentials.
