# External quota adapters. Dot-sourcing this file performs no provider requests.
# AGY invocation: https://antigravity.google/docs/changelog/ (CLI 1.1.11).
# Observed JSON contract, not a Google-published schema:
# https://signoz.io/docs/antigravity-cli-monitoring/
# https://github.com/mmayasaurus/heddle-dashboard/blob/main/docs/USAGE_TAP.md
# Claude control contract: official @anthropic-ai/claude-agent-sdk 0.3.287 sdk.d.ts.

function New-UtpExternalUsageFailure {
    param([string]$Source, [string]$Code, [string]$Message)
    [pscustomobject]@{
        source = $Source; lastCheckedAt = [DateTimeOffset]::UtcNow.ToString('o')
        lastSuccessAt = ''; lastError = $Message; errorCode = $Code
        available = $false; items = @()
    }
}

function ConvertTo-UtpNativeArgument {
    param([AllowEmptyString()][string]$Value)
    # Windows CommandLineToArgvW/CRT quoting, including empty arguments.
    '"' + ([regex]::Replace([regex]::Replace($Value, '(\\*)"', '$1$1\"'), '(\\+)$', '$1$1')) + '"'
}

function Start-UtpUsageProcess {
    param([Parameter(Mandatory = $true)][System.Diagnostics.Process]$Process)
    # .NET Framework creates an auto-flushing stdin writer during Start().
    # Suppress its UTF-8 BOM without changing the console codepage. All JSONL
    # provider starts share this lock, including starts that need no override.
    [System.Threading.Monitor]::Enter([System.Diagnostics.Process])
    $changedEncoding = $false
    try {
        $inputEncoding = [Console]::InputEncoding
        if ($inputEncoding.CodePage -eq 65001 -and $inputEncoding.GetPreamble().Length -gt 0) {
            [Console]::InputEncoding = New-Object System.Text.UTF8Encoding $false
            $changedEncoding = $true
        }
        return $Process.Start()
    } finally {
        try { if ($changedEncoding) { [Console]::InputEncoding = $inputEncoding } }
        finally { [System.Threading.Monitor]::Exit([System.Diagnostics.Process]) }
    }
}

function Invoke-UtpExternalUsageCommand {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$Arguments = @(),
        [ValidateRange(100,30000)][int]$TimeoutMilliseconds = 30000,
        [ValidateRange(1,1048576)][int]$MaximumBytes = 1048576,
        [System.Collections.IDictionary]$EnvironmentOverrides = $null,
        [switch]$ClaudeUsageControl
    )
    if (-not ('UtpOwnedUsageProcess' -as [type])) {
        [System.Threading.Monitor]::Enter([System.Diagnostics.Process])
        try { if (-not ('UtpOwnedUsageProcess' -as [type])) { Add-Type -Path (Join-Path $PSScriptRoot 'OwnedUsageProcess.cs') } }
        finally { [System.Threading.Monitor]::Exit([System.Diagnostics.Process]) }
    }
    $process = $null
    $nativeArguments = (($Arguments | ForEach-Object { ConvertTo-UtpNativeArgument $_ }) -join ' ')
    $memory = New-Object System.IO.MemoryStream
    $stdoutBuffer = New-Object byte[] 4096
    $stderrBuffer = New-Object byte[] 4096
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $seenBytes = 0
    $initialized = $false
    $usageComplete = $false
    $lineOffset = 0
    $descendantsStopped = $false
    try {
        # Share the existing start lock with Codex's .NET pipe creation too.
        [System.Threading.Monitor]::Enter([System.Diagnostics.Process])
        try { $process = [UtpOwnedUsageProcess]::Start($FilePath, $nativeArguments, [System.IO.Path]::GetTempPath(), $EnvironmentOverrides) }
        finally { [System.Threading.Monitor]::Exit([System.Diagnostics.Process]) }
        if ($ClaudeUsageControl) {
            $process.StandardInput.WriteLine('{"type":"control_request","request_id":"utp-init","request":{"subtype":"initialize","hooks":{},"sdkMcpServers":[]}}')
            $process.StandardInput.Flush()
        } else { $process.StandardInput.Close() }
        $stdoutRead = $process.StandardOutput.BaseStream.ReadAsync($stdoutBuffer,0,$stdoutBuffer.Length)
        $stderrRead = $process.StandardError.BaseStream.ReadAsync($stderrBuffer,0,$stderrBuffer.Length)
        $stdoutDone = $false
        $stderrDone = $false
        while (-not ($stdoutDone -and $stderrDone -and $process.HasExited)) {
            if ($watch.ElapsedMilliseconds -ge $TimeoutMilliseconds) { throw 'timeout' }
            # A child may still hold the inherited output pipes after its parent exits.
            if (-not $descendantsStopped -and $process.HasExited) { $process.Kill(); $descendantsStopped = $true }
            if (-not $stderrDone -and $stderrRead.IsCompleted) {
                $count = $stderrRead.GetAwaiter().GetResult()
                if ($count -eq 0) { $stderrDone = $true }
                else {
                    # Drain diagnostics without retaining or returning their contents.
                    $diagnostic = [System.Text.Encoding]::UTF8.GetString($stderrBuffer,0,$count)
                    if ($diagnostic -match '(?i)(authentication required|not logged in|not signed in|please (log|sign) in|open.*browser.*(auth|login)|https://[^\s]*(oauth|authorize))') { throw 'auth_required' }
                    $diagnostic = $null
                    [Array]::Clear($stderrBuffer,0,$stderrBuffer.Length)
                    $stderrRead = $process.StandardError.BaseStream.ReadAsync($stderrBuffer,0,$stderrBuffer.Length)
                }
            }
            if (-not $stdoutDone -and $stdoutRead.IsCompleted) {
                $count = $stdoutRead.GetAwaiter().GetResult()
                if ($count -eq 0) { $stdoutDone = $true }
                else {
                    $seenBytes += $count
                    if ($seenBytes -gt $MaximumBytes) { throw 'response_too_large' }
                    $memory.Write($stdoutBuffer,0,$count)
                    if ($ClaudeUsageControl) {
                        $text = [System.Text.Encoding]::UTF8.GetString($memory.ToArray())
                        $newline = $text.IndexOf("`n",$lineOffset)
                        while ($newline -ge 0) {
                            $line = $text.Substring($lineOffset,$newline-$lineOffset).Trim()
                            $lineOffset = $newline + 1
                            if ($line.Length -gt 0) {
                                $event = $line | ConvertFrom-Json -ErrorAction Stop
                                if ($event.type -in @('user','assistant','result','stream_event')) { throw 'unexpected_model_activity' }
                                if ($event.type -eq 'control_request') { throw 'interaction_required' }
                                if ($event.type -eq 'control_response') {
                                    $reply = $event.response
                                    if ($reply.request_id -eq 'utp-init') {
                                        if ($reply.subtype -ne 'success' -or $initialized) { throw 'initialization_failed' }
                                        $initialized = $true
                                        $process.StandardInput.WriteLine('{"type":"control_request","request_id":"utp-usage","request":{"subtype":"get_usage","skip_behaviors":true}}')
                                        $process.StandardInput.Flush()
                                    } elseif ($reply.request_id -eq 'utp-usage') {
                                        if (-not $initialized -or $reply.subtype -ne 'success') { throw 'usage_request_failed' }
                                        $usageComplete = $true
                                        # No user message is ever written. The response is already complete.
                                        return [pscustomobject]@{ ExitCode = 0; Output = ($reply.response | ConvertTo-Json -Depth 30 -Compress) }
                                    }
                                }
                            }
                            $newline = $text.IndexOf("`n",$lineOffset)
                        }
                    }
                    $stdoutRead = $process.StandardOutput.BaseStream.ReadAsync($stdoutBuffer,0,$stdoutBuffer.Length)
                }
            }
            Start-Sleep -Milliseconds 10
        }
        if ($ClaudeUsageControl -and -not $usageComplete) { throw 'missing_usage_response' }
        [pscustomobject]@{ ExitCode = $process.ExitCode; Output = [System.Text.Encoding]::UTF8.GetString($memory.ToArray()) }
    } finally {
        if ($null -ne $process) { $process.Dispose() }
        $memory.Dispose()
        [Array]::Clear($stdoutBuffer,0,$stdoutBuffer.Length)
        [Array]::Clear($stderrBuffer,0,$stderrBuffer.Length)
    }
}

function Resolve-UtpAntigravityCli {
    $known = Join-Path $env:LOCALAPPDATA 'agy\bin\agy.exe'
    if (Test-Path -LiteralPath $known -PathType Leaf) { return $known }
    foreach ($command in @(Get-Command agy.exe -All -CommandType Application -ErrorAction SilentlyContinue)) {
        if ([System.IO.Path]::GetExtension($command.Source) -eq '.exe' -and (Test-Path -LiteralPath $command.Source -PathType Leaf)) { return [string]$command.Source }
    }
    return ''
}

function ConvertFrom-UtpAntigravityUsageJson {
    param([Parameter(Mandatory = $true)][string]$Json)
    if ([System.Text.Encoding]::UTF8.GetByteCount($Json) -gt 1048576) { throw 'response_too_large' }
    $payload = $Json | ConvertFrom-Json -ErrorAction Stop
    if ($payload -isnot [pscustomobject] -or $payload.status -cne 'SUCCESS' -or
        $null -eq $payload.num_turns -or $payload.num_turns -ne 0 -or
        -not [string]::IsNullOrEmpty([string]$payload.conversation_id) -or
        $null -eq $payload.command.data.groups) { throw 'unsupported_response' }
    foreach ($property in @($payload.usage.PSObject.Properties)) {
        if ($property.Name -match 'tokens$' -and $null -ne $property.Value -and $property.Value -ne 0) { throw 'unexpected_model_activity' }
    }
    $now = [DateTimeOffset]::UtcNow
    # A window nobody has used yet: Antigravity reports it as full, with the Unix epoch as its reset time.
    $notStarted = [DateTimeOffset]::FromUnixTimeSeconds(0)
    $items = @()
    $keys = @{}
    foreach ($group in @($payload.command.data.groups)) {
        if ($null -eq $group.buckets) { throw 'unsupported_response' }
        foreach ($bucket in @($group.buckets)) {
            $key = [string]$bucket.id
            if ($key -notmatch '^[a-zA-Z0-9_-]{1,80}$' -or $keys.ContainsKey($key) -or $bucket.window -notin @('5h','weekly')) { throw 'unsupported_response' }
            $keys[$key] = $true
            $fraction = $bucket.remaining_fraction
            if ($null -ne $fraction -and ($fraction -is [string] -or $fraction -is [bool] -or
                -not ($fraction -is [ValueType]) -or [double]::IsNaN([double]$fraction) -or
                [double]::IsInfinity([double]$fraction) -or [double]$fraction -lt 0 -or [double]$fraction -gt 1)) { throw 'invalid_fraction' }
            $reset = [DateTimeOffset]::MinValue
            # Since CLI 1.6 a window nobody has used yet has no reset time at all; before, it was the Unix epoch.
            $resetTime = if ([string]::IsNullOrEmpty([string]$bucket.reset_time)) { $notStarted.ToString('o') } else { [string]$bucket.reset_time }
            if ($resetTime -notmatch '(Z|[+-]\d\d:\d\d)$' -or
                -not [DateTimeOffset]::TryParse($resetTime,[System.Globalization.CultureInfo]::InvariantCulture,[System.Globalization.DateTimeStyles]::None,[ref]$reset)) { throw 'invalid_reset' }
            $family = if ($key -match '^gemini-') { 'Gemini' } elseif ($key -match '^3p-') { 'Other' } else { $key }
            # Only exactly full with the epoch counts as unused; any other past reset stays unknown until the next read.
            $unused = $null -ne $fraction -and [double]$fraction -eq 1 -and $reset -eq $notStarted
            $items += [pscustomobject]@{
                key = $key; family = $family; label = "$family $($bucket.window)"
                remainingPercent = $(if ($unused) { 100.0 } elseif ($null -ne $fraction -and $reset -gt $now) { [double]$fraction * 100.0 } else { $null })
                # An unused window has no reset to wait for: it starts with the first request.
                resetsAt = $(if ($unused) { '' } else { $reset.ToUniversalTime().ToString('o') })
            }
        }
    }
    if ($items.Count -eq 0) { throw 'no_quotas' }
    [pscustomobject]@{
        source = 'antigravity-cli'; lastCheckedAt = $now.ToString('o'); lastSuccessAt = $now.ToString('o')
        lastError = ''; errorCode = ''; available = @($items | Where-Object { $null -ne $_.remainingPercent }).Count -gt 0
        items = @($items)
    }
}

function Get-UtpAntigravityCliUsage {
    $path = Resolve-UtpAntigravityCli
    if ([string]::IsNullOrEmpty($path)) { return New-UtpExternalUsageFailure 'antigravity-cli' 'setup_required' 'Install Antigravity CLI and sign in before enabling usage collection.' }
    try {
        # Quota reads must not spawn AGY's background updater (and its console).
        # This upstream-reported flag requires literal "true" and applies only to these children.
        $environment=@{AGY_CLI_DISABLE_AUTO_UPDATE='true'}
        $versionResult = Invoke-UtpExternalUsageCommand -FilePath $path -Arguments @('--version') -MaximumBytes 16384 -EnvironmentOverrides $environment
        $match = [regex]::Match($versionResult.Output,'(?m)\b(\d+\.\d+\.\d+)\b')
        if ($versionResult.ExitCode -ne 0 -or -not $match.Success -or [version]$match.Groups[1].Value -lt [version]'1.1.11') {
            return New-UtpExternalUsageFailure 'antigravity-cli' 'setup_required' 'Antigravity CLI 1.1.11 or newer is required for quota-only commands.'
        }
        $result = Invoke-UtpExternalUsageCommand -FilePath $path -Arguments @('-p','/usage','--output-format','json') -EnvironmentOverrides $environment
        if ($result.ExitCode -ne 0) { return New-UtpExternalUsageFailure 'antigravity-cli' 'provider_error' 'Antigravity CLI could not provide usage. Check its sign-in separately.' }
        ConvertFrom-UtpAntigravityUsageJson -Json $result.Output
    } catch {
        $code = if ($_.Exception.Message -in @('timeout','response_too_large','auth_required','unexpected_model_activity')) { $_.Exception.Message } else { 'unsupported_response' }
        New-UtpExternalUsageFailure 'antigravity-cli' $code 'Antigravity usage is unavailable; no percentage was inferred.'
    }
}

function Update-AntigravityCliUsage {
    # Collector integration; the shared atomic writer owns directory creation.
    $snapshot = Get-UtpAntigravityCliUsage
    Write-OpenCodeGoJsonAtomically -Path $script:AntigravityUsagePath -Value $snapshot -MutexName 'UsageTrayPillAntigravityUsageWrite'
    return [bool]$snapshot.available
}

function Update-ClaudeAccountsUsage {
    # Every Claude login UTP keeps, one after another, only on request (the Accounts tab). It runs in the Claude
    # collector, so two Claude CLIs never use the same login at once. Answers are saved as they arrive; a temporary
    # failure keeps the previous values, marked as such. Only identifiers and limits are written, no e-mail address.
    param([string]$RequestToken)
    $path = Join-Path $script:DataDir 'claude-accounts-usage.json'
    $started = [DateTimeOffset]::UtcNow.ToString('o')
    $previous = $null
    try { if (Test-Path -LiteralPath $path) { $previous = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json } } catch { }
    $folders = @(Get-ClaudeKeptAccounts)
    $accounts = @($folders | ForEach-Object { ([IO.Path]::GetFileName($_)).ToLowerInvariant() })
    $results = [ordered]@{}
    foreach ($entry in @($previous.accounts)) {
        $account = ([string]$entry.accountUuid).ToLowerInvariant()
        if ($null -ne $entry -and $account -in $accounts) { $results[$account] = $entry }
    }
    $write = {
        param([string]$Finished)
        Write-OpenCodeGoJsonAtomically -Path $path -Value ([pscustomobject]@{ requestToken = $RequestToken; startedAt = $started; finishedAt = $Finished; accounts = @($results.Values) }) -MutexName 'UsageTrayPillClaudeAccountsWrite'
    }
    for ($index = 0; $index -lt $folders.Count; $index++) {
        $account = $accounts[$index]
        $usage = Get-UtpClaudeControlUsage -ConfigDirectory $folders[$index]
        $old = $results[$account]
        $entry = [pscustomobject]@{ accountUuid = $account; checkedAt = [DateTimeOffset]::UtcNow.ToString('o'); available = [bool]$usage.available; stale = $false; errorCode = [string]$usage.errorCode; items = @($usage.items) }
        if (-not $usage.available -and $null -ne $old -and @($old.items).Count -gt 0 -and (Test-UtpClaudeTransientFailure ([string]$usage.errorCode))) {
            $entry.items = @($old.items); $entry.checkedAt = [string]$old.checkedAt; $entry.stale = $true
        }
        $results[$account] = $entry
        & $write $(if ($index -eq $folders.Count - 1) { [DateTimeOffset]::UtcNow.ToString('o') } else { '' })
    }
    if ($folders.Count -eq 0) { & $write ([DateTimeOffset]::UtcNow.ToString('o')) }
}

function Resolve-UtpClaudeUsageCli {
    $packages = Join-Path $env:LOCALAPPDATA 'Packages'
    $roots = @(Join-Path $env:APPDATA 'Claude\claude-code')
    foreach ($package in @(Get-ChildItem -LiteralPath $packages -Directory -Filter 'Claude_*' -ErrorAction SilentlyContinue)) {
        $roots += Join-Path $package.FullName 'LocalCache\Roaming\Claude\claude-code'
    }
    # Current Claude Desktop builds keep Claude Code in %LOCALAPPDATA%\Claude-Data\claude_<publisher>\claude-code.
    foreach ($data in @(Get-ChildItem -LiteralPath (Join-Path $env:LOCALAPPDATA 'Claude-Data') -Directory -Filter 'claude_*' -ErrorAction SilentlyContinue)) {
        $roots += Join-Path $data.FullName 'claude-code'
    }
    $candidates = @()
    foreach ($root in $roots) {
        foreach ($directory in @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue)) {
            $version = $null
            if (-not [version]::TryParse($directory.Name,[ref]$version)) { continue }
            $paths = @(Join-Path $directory.FullName 'claude.exe')
            foreach ($build in @(Get-ChildItem -LiteralPath $directory.FullName -Directory -ErrorAction SilentlyContinue)) { $paths += Join-Path $build.FullName 'claude.exe' }
            foreach ($path in $paths) {
                if (Test-Path -LiteralPath $path -PathType Leaf) { $candidates += [pscustomobject]@{Version=$version;Path=$path} }
            }
        }
    }
    $newest = $candidates | Sort-Object Version -Descending | Select-Object -First 1 -Wait
    if ($null -ne $newest) { return [string]$newest.Path }
    foreach ($command in @(Get-Command claude.exe -All -CommandType Application -ErrorAction SilentlyContinue)) {
        if (Test-Path -LiteralPath $command.Source -PathType Leaf) { return [string]$command.Source }
    }
    return ''
}

function ConvertFrom-UtpClaudeModelLimits {
    # Limits for one model, such as Fable's share of the weekly limit (rate_limits.limits[] with a model scope).
    # A malformed entry is skipped, so the plan's own 5-hour and weekly limits always show.
    param([object]$Limits, [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow)
    $keys = @{}
    foreach ($limit in @($Limits)) {
        if ($null -eq $limit -or $limit -isnot [pscustomobject]) { continue }
        $name = [string]$limit.scope.model.display_name
        if ($name -notmatch '^[A-Za-z0-9][A-Za-z0-9 .-]{0,23}$') { continue }
        $window = switch ([string]$limit.group) { 'weekly' { 'weekly' } 'session' { '5h' } default { '' } }
        if (-not $window) { continue }
        $used = if ($null -ne $limit.percent_precise) { $limit.percent_precise } else { $limit.percent }
        if ($null -eq $used -or $used -is [string] -or $used -is [bool] -or -not ($used -is [ValueType]) -or
            [double]::IsNaN([double]$used) -or [double]::IsInfinity([double]$used) -or [double]$used -lt 0 -or [double]$used -gt 100) { continue }
        $reset = [DateTimeOffset]::MinValue
        if ($null -ne $limit.resets_at -and ([string]$limit.resets_at -notmatch '(Z|[+-]\d\d:\d\d)$' -or
            -not [DateTimeOffset]::TryParse([string]$limit.resets_at,[System.Globalization.CultureInfo]::InvariantCulture,[System.Globalization.DateTimeStyles]::None,[ref]$reset))) { continue }
        $key = 'model_' + ($name.ToLowerInvariant() -replace '[^a-z0-9]+', '_') + '_' + $window
        if ($keys.ContainsKey($key)) { continue }
        $keys[$key] = $true
        [pscustomobject]@{
            key=$key; label="$name $window"; scoped=$true
            remainingPercent=$(if ($null -eq $limit.resets_at -or $reset -gt $Now) { 100.0 - [double]$used } else { $null })
            resetsAt=$(if ($null -ne $limit.resets_at) { $reset.ToUniversalTime().ToString('o') } else { '' })
        }
    }
}

function ConvertFrom-UtpClaudeControlUsageJson {
    param([Parameter(Mandatory = $true)][string]$Json)
    if ([System.Text.Encoding]::UTF8.GetByteCount($Json) -gt 1048576) { throw 'response_too_large' }
    $payload = $Json | ConvertFrom-Json -ErrorAction Stop
    if ($payload -isnot [pscustomobject]) { throw 'unsupported_response' }
    if (($null -ne $payload.session.total_cost_usd -and $payload.session.total_cost_usd -ne 0) -or
        ($null -ne $payload.session.model_usage -and @($payload.session.model_usage.PSObject.Properties).Count -gt 0)) { throw 'unexpected_model_activity' }
    if ($null -ne $payload.behaviors) { throw 'unexpected_transcript_activity' }
    if ($payload.rate_limits_available -isnot [bool] -or $null -eq $payload.session.total_cost_usd) { throw 'unsupported_response' }
    if (-not $payload.rate_limits_available) {
        return New-UtpExternalUsageFailure 'claude-code-control' 'unsupported_auth_context' 'This isolated Claude CLI session does not expose plan limits. The account context is not verified.'
    }
    if ($null -eq $payload.rate_limits) {
        return New-UtpExternalUsageFailure 'claude-code-control' 'quota_fetch_unavailable' 'Claude could not fetch plan limits right now. UTP will retry automatically.'
    }
    $now = [DateTimeOffset]::UtcNow
    $items = @()
    foreach ($key in @('five_hour','seven_day')) {
        $window = $payload.rate_limits.$key
        if ($null -eq $window) { continue }
        $used = $window.utilization
        if ($null -ne $used -and ($used -is [string] -or $used -is [bool] -or
            -not ($used -is [ValueType]) -or [double]::IsNaN([double]$used) -or
            [double]::IsInfinity([double]$used) -or [double]$used -lt 0 -or [double]$used -gt 100)) { throw 'invalid_utilization' }
        $reset = [DateTimeOffset]::MinValue
        if ($null -ne $window.resets_at -and ([string]$window.resets_at -notmatch '(Z|[+-]\d\d:\d\d)$' -or
            -not [DateTimeOffset]::TryParse([string]$window.resets_at,[System.Globalization.CultureInfo]::InvariantCulture,[System.Globalization.DateTimeStyles]::None,[ref]$reset))) { throw 'invalid_reset' }
        $items += [pscustomobject]@{
            key=$key; label=$(if ($key -eq 'five_hour') { '5h' } else { 'weekly' })
            remainingPercent=$(if ($null -ne $used -and ($null -eq $window.resets_at -or $reset -gt $now)) { 100.0 - [double]$used } else { $null })
            resetsAt=$(if($null -ne $window.resets_at){$reset.ToUniversalTime().ToString('o')}else{''})
        }
    }
    if ($items.Count -eq 0) { throw 'no_quotas' }
    $items += @(ConvertFrom-UtpClaudeModelLimits -Limits $payload.rate_limits.limits -Now $now)
    [pscustomobject]@{
        source='claude-code-control';lastCheckedAt=$now.ToString('o');lastSuccessAt=$now.ToString('o')
        lastError='';errorCode='';available=@($items | Where-Object { $null -ne $_.remainingPercent }).Count -gt 0;items=@($items)
    }
}

function New-UtpClaudeUsageEnvironment {
    # An API key or token in the user's Windows variables goes before the CLI's own sign-in, and an API key has no
    # plan limits. So the usage read runs without them; UTP only checks that they exist and leaves them as they are.
    param([string]$ConfigDirectory = '')
    $environment = @{}
    foreach ($name in @('ANTHROPIC_API_KEY','ANTHROPIC_AUTH_TOKEN','CLAUDE_CODE_OAUTH_TOKEN')) {
        if (Test-Path -LiteralPath "Env:$name") { $environment[$name] = '' }
    }
    if ($ConfigDirectory) { $environment['CLAUDE_CONFIG_DIR'] = $ConfigDirectory }
    return $(if ($environment.Count -gt 0) { $environment } else { $null })
}

function Get-UtpClaudeControlUsage {
    # Explicit opt-in source, off by default. Verified after sign-in on CLI 2.1.286:
    # quota windows available, zero user messages/model cost, and behaviors=null.
    # ConfigDirectory: the login of another account (CLAUDE_CONFIG_DIR for the CLI only).
    param([string]$ConfigDirectory = '')
    $path = Resolve-UtpClaudeUsageCli
    if ([string]::IsNullOrEmpty($path)) { return New-UtpExternalUsageFailure 'claude-code-control' 'setup_required' 'A recent Claude Code CLI is required for the experimental usage diagnostic.' }
    try {
        $versionResult = Invoke-UtpExternalUsageCommand -FilePath $path -Arguments @('--version') -MaximumBytes 16384
        $match = [regex]::Match($versionResult.Output,'(?m)\b(\d+\.\d+\.\d+)\b')
        if ($versionResult.ExitCode -ne 0 -or -not $match.Success -or [version]$match.Groups[1].Value -lt [version]'2.1.286') {
            return New-UtpExternalUsageFailure 'claude-code-control' 'setup_required' 'Claude Code 2.1.286 or newer is required for this experimental diagnostic.'
        }
        $result = Invoke-UtpExternalUsageCommand -FilePath $path -Arguments @('-p','--input-format','stream-json','--output-format','stream-json','--verbose','--no-session-persistence','--safe-mode','--setting-sources','','--strict-mcp-config','--mcp-config','{"mcpServers":{}}','--tools','') -ClaudeUsageControl -EnvironmentOverrides (New-UtpClaudeUsageEnvironment -ConfigDirectory $ConfigDirectory)
        ConvertFrom-UtpClaudeControlUsageJson -Json $result.Output
    } catch {
        $code = if ($_.Exception.Message -in @('timeout','response_too_large','auth_required','unexpected_model_activity','unexpected_transcript_activity','interaction_required','initialization_failed','usage_request_failed','missing_usage_response')) { $_.Exception.Message } else { 'usage_response_unavailable' }
        New-UtpExternalUsageFailure 'claude-code-control' $code 'The experimental Claude usage diagnostic did not provide verified plan limits.'
    }
}

function Test-UtpClaudeTransientFailure {
    param([string]$Code)
    return $Code -in @('quota_fetch_unavailable','timeout','usage_response_unavailable','provider_error','missing_usage_response')
}

function Get-UtpClaudeCachedItems {
    param([object]$Snapshot,[DateTimeOffset]$Now=[DateTimeOffset]::UtcNow)
    if ($null -eq $Snapshot -or $Snapshot.source -ne 'claude-code-control') { return }
    $observed=[DateTimeOffset]::MinValue
    if (-not [DateTimeOffset]::TryParse([string]$Snapshot.lastSuccessAt,[ref]$observed) -or
        $observed -gt $Now -or ($Now-$observed).TotalMinutes -gt 10) { return }
    foreach($item in @($Snapshot.items)) {
        $scoped = [string]$item.key -match '^model_[a-z0-9_]{1,60}$' -and [string]$item.label -match '^[A-Za-z0-9][A-Za-z0-9 .-]{0,23} (5h|weekly)$'
        if ($item.key -notin @('five_hour','seven_day') -and -not $scoped) { continue }
        $value=$item.remainingPercent
        if ($null -ne $value -and ($value -is [bool] -or $value -is [string] -or $value -isnot [ValueType] -or
            [double]::IsNaN([double]$value) -or [double]::IsInfinity([double]$value) -or [double]$value -lt 0 -or [double]$value -gt 100)) { continue }
        $reset=[DateTimeOffset]::MinValue
        if (-not [string]::IsNullOrWhiteSpace([string]$item.resetsAt)) {
            if (-not [DateTimeOffset]::TryParse([string]$item.resetsAt,[ref]$reset)) { continue }
            if ($reset -le $Now) { $value=$null }
        }
        if ($scoped) { [pscustomobject]@{key=$item.key;label=[string]$item.label;scoped=$true;remainingPercent=$value;resetsAt=[string]$item.resetsAt}; continue }
        [pscustomobject]@{key=$item.key;label=$(if($item.key -eq 'five_hour'){'5h'}else{'weekly'});remainingPercent=$value;resetsAt=[string]$item.resetsAt}
    }
}

function Merge-UtpClaudeUsageSnapshot {
    param([object]$Current,[object]$Previous,[DateTimeOffset]$Now=[DateTimeOffset]::UtcNow)
    if ($Current.available) {
        $Current|Add-Member -NotePropertyName stale -NotePropertyValue $false -Force
        return $Current
    }
    if (-not (Test-UtpClaudeTransientFailure $Current.errorCode)) { return $Current }
    $items=@(Get-UtpClaudeCachedItems -Snapshot $Previous -Now $Now)
    if (@($items|Where-Object {$null -ne $_.remainingPercent}).Count -eq 0) { return $Current }
    return [pscustomobject]@{
        source='claude-code-control';available=$true;stale=$true
        lastCheckedAt=$Current.lastCheckedAt;lastSuccessAt=$Previous.lastSuccessAt
        errorCode=$Current.errorCode;lastError=$Current.lastError;items=$items
    }
}

function Update-ClaudeControlUsage {
    # Ask for the account Claude Desktop uses: through its own login when UTP keeps one, the CLI's login otherwise.
    $login=Get-ClaudeUsageLogin
    $fresh=if($login.Missing){New-UtpExternalUsageFailure 'claude-code-control' 'account_sign_in_required' 'Claude Desktop uses an account that has no Claude CLI sign-in in UTP yet.'}else{Get-UtpClaudeControlUsage -ConfigDirectory $login.ConfigDirectory}
    $previous=$null
    try { if(Test-Path -LiteralPath $script:ClaudeControlUsagePath){$previous=Get-Content -LiteralPath $script:ClaudeControlUsagePath -Raw|ConvertFrom-Json -ErrorAction Stop} } catch {}
    # Values of another account never fill in for this one.
    if($null -ne $previous -and [string]$previous.accountUuid -ne [string]$login.Account){$previous=$null}
    $snapshot=Merge-UtpClaudeUsageSnapshot -Current $fresh -Previous $previous
    $snapshot|Add-Member -NotePropertyName accountUuid -NotePropertyValue ([string]$login.Account) -Force
    Write-OpenCodeGoJsonAtomically -Path $script:ClaudeControlUsagePath -Value $snapshot -MutexName 'UsageTrayPillClaudeControlUsageWrite'
    # A retained value is not a successful fetch: keep retry backoff active.
    return [bool]$fresh.available
}
