$sourceRoot = Join-Path (Split-Path -Parent $PSScriptRoot) 'src'
$ErrorActionPreference = 'Stop'
$adapter = Join-Path $sourceRoot 'ExternalUsageAdapters.ps1'
if (-not (Test-Path -LiteralPath $adapter)) { throw 'External usage adapter is missing.' }
. $adapter
. (Join-Path $sourceRoot 'CollectorPolicy.ps1')

function Assert-ExternalTest([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}
function Assert-ExternalRejected([scriptblock]$Action, [string]$Message) {
    $rejected = $false
    try { & $Action | Out-Null } catch { $rejected = $true }
    Assert-ExternalTest $rejected $Message
}

# Synthetic values in the externally observed command.data.groups[].buckets[]
# contract; this is NOT a captured local provider response.
$fixture = @'
{"status":"SUCCESS","num_turns":0,"conversation_id":"","usage":{"input_tokens":0,"output_tokens":0,"total_tokens":0},"command":{"data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.9378,"reset_time":"2099-01-01T10:00:00Z"},{"id":"gemini-weekly","window":"weekly","remaining_fraction":0,"reset_time":"2099-01-07T10:00:00Z"}]},{"name":"Claude and GPT models","buckets":[{"id":"3p-weekly","window":"weekly","remaining_fraction":null,"reset_time":"2099-01-07T10:00:00Z"}]}],"email":"must-not-escape@example.test","token":"must-not-escape"}}}
'@
$result = ConvertFrom-UtpAntigravityUsageJson -Json $fixture
Assert-ExternalTest ($result.available -and $result.items.Count -eq 3) 'Quota buckets must remain separate, including an unavailable bucket.'
Assert-ExternalTest ([Math]::Abs($result.items[0].remainingPercent - 93.78) -lt 0.00001) 'Quota precision must be preserved.'
Assert-ExternalTest ($result.items[1].remainingPercent -eq 0) 'An exhausted bucket must remain zero.'
Assert-ExternalTest ($null -eq $result.items[2].remainingPercent) 'A disabled/missing fraction must stay unknown.'
Assert-ExternalTest (($result | ConvertTo-Json -Depth 8) -notmatch 'must-not-escape') 'Only normalized quota fields may be returned.'
Assert-ExternalTest ($result.lastSuccessAt -eq $result.lastCheckedAt) 'Successful observation must have a success timestamp.'

Assert-ExternalRejected { ConvertFrom-UtpAntigravityUsageJson -Json ($fixture.Replace('"num_turns":0','"num_turns":1')) } 'A model-turn response must be rejected.'
Assert-ExternalRejected { ConvertFrom-UtpAntigravityUsageJson -Json ($fixture.Replace('"input_tokens":0','"input_tokens":3')) } 'Token-consuming output must be rejected.'
Assert-ExternalRejected { ConvertFrom-UtpAntigravityUsageJson -Json ($fixture.Replace('"conversation_id":""','"conversation_id":"new-session"')) } 'A new conversation must be rejected.'
Assert-ExternalRejected { ConvertFrom-UtpAntigravityUsageJson -Json ($fixture.Replace('0.9378','1.2')) } 'Out-of-range fractions must not be clamped into plausible usage.'
Assert-ExternalRejected { ConvertFrom-UtpAntigravityUsageJson -Json ($fixture.Replace('0.9378','"0.9378"')) } 'String fractions must not silently become numeric observations.'
Assert-ExternalRejected { ConvertFrom-UtpAntigravityUsageJson -Json ($fixture.Replace('2099-01-01T10:00:00Z','bad-date')) } 'Malformed reset dates must be rejected.'
Assert-ExternalRejected { ConvertFrom-UtpAntigravityUsageJson -Json '{}' } 'Unknown response contracts must be rejected.'
Assert-ExternalRejected { ConvertFrom-UtpAntigravityUsageJson -Json '[]' } 'A JSON array is not a usage response.'
Assert-ExternalRejected { ConvertFrom-UtpAntigravityUsageJson -Json ('x' * 1048577) } 'Oversized responses must be rejected before parsing.'
$expired = ConvertFrom-UtpAntigravityUsageJson -Json ($fixture.Replace('2099-01-01T10:00:00Z','2000-01-01T10:00:00Z'))
Assert-ExternalTest ($null -eq $expired.items[0].remainingPercent) 'Expired quota must not be displayed as current.'
# Antigravity reports a window nobody has used yet as full, with the Unix epoch as its reset time (observed shape).
$unusedFixture = $fixture.Replace('{"id":"3p-weekly","window":"weekly","remaining_fraction":null,"reset_time":"2099-01-07T10:00:00Z"}', '{"id":"3p-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"},{"id":"3p-5h","window":"5h","remaining_fraction":0.5,"reset_time":"1970-01-01T00:00:00Z"},{"id":"3p-old","window":"5h","remaining_fraction":1,"reset_time":"2000-01-01T10:00:00Z"}')
$unused = ConvertFrom-UtpAntigravityUsageJson -Json $unusedFixture
$byKey = @{}
foreach ($item in @($unused.items)) { $byKey[$item.key] = $item }
Assert-ExternalTest ($byKey['3p-weekly'].remainingPercent -eq 100 -and $byKey['3p-weekly'].resetsAt -eq '') 'A window nobody has used yet must show as full, without a reset time.'
Assert-ExternalTest ($null -eq $byKey['3p-5h'].remainingPercent) 'An epoch reset with used quota must stay unknown.'
Assert-ExternalTest ($null -eq $byKey['3p-old'].remainingPercent) 'A full window with a real past reset must stay unknown until the next read.'

$originalResolver = ${function:Resolve-UtpAntigravityCli}
try {
    function Resolve-UtpAntigravityCli { return '' }
    $missing = Get-UtpAntigravityCliUsage
    Assert-ExternalTest (-not $missing.available -and $missing.errorCode -eq 'setup_required' -and $missing.items.Count -eq 0) 'A missing CLI must report setup required.'
    $script:AntigravityUsagePath = 'synthetic-antigravity-usage.json'
    function Write-OpenCodeGoJsonAtomically { param($Path,$Value,$MutexName) $script:CapturedExternalWrite = @{Path=$Path;Value=$Value;MutexName=$MutexName} }
    Assert-ExternalTest (-not (Update-AntigravityCliUsage)) 'Missing CLI refresh must return false.'
    Assert-ExternalTest ($script:CapturedExternalWrite.Path -eq $script:AntigravityUsagePath -and $script:CapturedExternalWrite.Value.errorCode -eq 'setup_required') 'The collector wrapper must save the explicit unavailable snapshot.'
} finally { ${function:Resolve-UtpAntigravityCli} = $originalResolver }

$claudeFixture = '{"session":{"total_cost_usd":0,"model_usage":{}},"subscription_type":"max","rate_limits_available":true,"rate_limits":{"five_hour":{"utilization":12.345,"resets_at":"2099-01-01T10:00:00Z"},"seven_day":{"utilization":100,"resets_at":"2099-01-07T10:00:00Z"}},"behaviors":null}'
$claude = ConvertFrom-UtpClaudeControlUsageJson -Json $claudeFixture
Assert-ExternalTest ($claude.available -and $claude.items.Count -eq 2) 'Claude control windows must be normalized.'
Assert-ExternalTest ([Math]::Abs($claude.items[0].remainingPercent - 87.655) -lt 0.00001) 'Claude utilization uses percentages, not fractions.'
$noReset = ConvertFrom-UtpClaudeControlUsageJson -Json ($claudeFixture.Replace('"2099-01-01T10:00:00Z"','null').Replace('12.345','0'))
Assert-ExternalTest ($noReset.items[0].remainingPercent -eq 100 -and $noReset.items[0].resetsAt -eq '') 'A valid unused Claude window can have no reset date yet'
$noContext = ConvertFrom-UtpClaudeControlUsageJson -Json '{"session":{"total_cost_usd":0,"model_usage":{}},"rate_limits_available":false,"rate_limits":null,"behaviors":null}'
Assert-ExternalTest ($noContext.errorCode -eq 'unsupported_auth_context' -and -not $noContext.available) 'Missing plan context must not claim no subscription or report success.'
Assert-ExternalRejected { ConvertFrom-UtpClaudeControlUsageJson -Json ($claudeFixture.Replace('12.345','101')) } 'Invalid Claude utilization must be rejected.'
Assert-ExternalRejected { ConvertFrom-UtpClaudeControlUsageJson -Json ($claudeFixture.Replace('"behaviors":null','"behaviors":{}')) } 'Unexpected transcript scan output must be rejected.'
Assert-ExternalRejected { ConvertFrom-UtpClaudeControlUsageJson -Json ($claudeFixture.Replace('"total_cost_usd":0','"total_cost_usd":0.001')) } 'Unexpected Claude session costs must be rejected.'
# A model's own limit (observed shape: rate_limits.limits[] with a model scope); malformed entries are skipped, never fatal.
$scopedLimits = ',"limits":[{"kind":"session","group":"session","percent":12,"resets_at":"2099-01-01T10:00:00Z","scope":null},{"kind":"weekly_scoped","group":"weekly","percent":9,"percent_precise":8.9,"resets_at":"2099-01-07T10:00:00Z","scope":{"model":{"id":"","display_name":"Fable"}}},{"kind":"weekly_scoped","group":"weekly","percent":5,"resets_at":"2099-01-07T10:00:00Z","scope":{"model":{"display_name":"Bad|Name"}}},{"kind":"weekly_scoped","group":"weekly","percent":150,"resets_at":"2099-01-07T10:00:00Z","scope":{"model":{"display_name":"Over"}}},{"kind":"monthly_scoped","group":"monthly","percent":5,"resets_at":"2099-01-07T10:00:00Z","scope":{"model":{"display_name":"Later"}}},{"kind":"weekly_scoped","group":"weekly","percent":5,"resets_at":"bad-date","scope":{"model":{"display_name":"Broken"}}}]'
$scoped = ConvertFrom-UtpClaudeControlUsageJson -Json ($claudeFixture.Replace('"resets_at":"2099-01-07T10:00:00Z"}}','"resets_at":"2099-01-07T10:00:00Z"}' + $scopedLimits + '}'))
$fable = @($scoped.items | Where-Object { [bool]$_.scoped })
Assert-ExternalTest ($scoped.items.Count -eq 3 -and $fable.Count -eq 1 -and $fable[0].key -eq 'model_fable_weekly' -and $fable[0].label -eq 'Fable weekly' -and [Math]::Abs($fable[0].remainingPercent - 91.1) -lt 0.00001) 'A model''s own weekly limit must be read, and malformed ones skipped.'
$cachedScoped = @(Get-UtpClaudeCachedItems -Snapshot ([pscustomobject]@{ source = 'claude-code-control'; lastSuccessAt = [DateTimeOffset]::UtcNow.ToString('o'); items = $scoped.items }))
Assert-ExternalTest ((@($cachedScoped | ForEach-Object { $_.label }) -join ',') -eq '5h,weekly,Fable weekly' -and [bool](@($cachedScoped)[2].scoped)) 'A cached model limit must survive a temporary fetch failure.'

# Discovery: the newest Claude Code that Claude Desktop keeps, in each of its known layouts.
$savedAppData=$env:APPDATA;$savedLocalAppData=$env:LOCALAPPDATA
$cliFixture=Join-Path ([IO.Path]::GetTempPath()) ('UTP Claude CLI fixture '+[guid]::NewGuid().ToString('N'))
try {
    $env:APPDATA=Join-Path $cliFixture 'Roaming';$env:LOCALAPPDATA=Join-Path $cliFixture 'Local'
    function New-FixtureCli { param([string]$Path) [void](New-Item -ItemType Directory -Path (Split-Path $Path) -Force); [IO.File]::WriteAllText($Path,''); return $Path }
    [void](New-FixtureCli (Join-Path $env:APPDATA 'Claude\claude-code\2.1.250\claude.exe'))
    $packaged=New-FixtureCli (Join-Path $env:LOCALAPPDATA 'Packages\Claude_pzs8sxrjxfjjc\LocalCache\Roaming\Claude\claude-code\2.1.290\claude.exe')
    Assert-ExternalTest ((Resolve-UtpClaudeUsageCli) -eq $packaged) 'The newest Claude Desktop CLI must win across layouts.'
    $current=New-FixtureCli (Join-Path $env:LOCALAPPDATA 'Claude-Data\claude_pzs8sxrjxfjjc\claude-code\2.1.304\aed62990b91e\claude.exe')
    [void](New-Item -ItemType Directory -Path (Join-Path $env:LOCALAPPDATA 'Claude-Data\claude_pzs8sxrjxfjjc\claude-code\not-a-version') -Force)
    Assert-ExternalTest ((Resolve-UtpClaudeUsageCli) -eq $current) 'Claude Code in Claude-Data, inside its build folder, must be found.'
    Remove-Item -LiteralPath (Join-Path $env:APPDATA 'Claude'),(Join-Path $env:LOCALAPPDATA 'Packages') -Recurse -Force
    Assert-ExternalTest ((Resolve-UtpClaudeUsageCli) -eq $current) 'The Claude-Data layout alone must be enough.'
} finally {
    $env:APPDATA=$savedAppData;$env:LOCALAPPDATA=$savedLocalAppData
    Remove-Item -LiteralPath $cliFixture -Recurse -Force -ErrorAction SilentlyContinue
}

# CLI 1.6 leaves the reset time out for a window nobody has used yet; before, it sent the Unix epoch.
$noResetFixture = $unusedFixture.Replace(',"reset_time":"1970-01-01T00:00:00Z"', '')
Assert-ExternalTest ($noResetFixture -ne $unusedFixture -and $noResetFixture -notmatch '1970') 'The fixture without reset times must differ from the epoch fixture.'
$noResetItems = @{}
foreach ($item in @((ConvertFrom-UtpAntigravityUsageJson -Json $noResetFixture).items)) { $noResetItems[$item.key] = $item }
Assert-ExternalTest ($noResetItems['3p-weekly'].remainingPercent -eq 100 -and $noResetItems['3p-weekly'].resetsAt -eq '') 'An unused Antigravity window without a reset time must show as full.'
Assert-ExternalTest ($null -eq $noResetItems['3p-5h'].remainingPercent) 'A used Antigravity window without a reset time must stay unknown.'

# An API key or token in the Windows variables must not reach the usage read; the variables themselves stay.
$credentialNames = @('ANTHROPIC_API_KEY','ANTHROPIC_AUTH_TOKEN','CLAUDE_CODE_OAUTH_TOKEN')
$savedCredentials = @{}
foreach ($name in $credentialNames) { $savedCredentials[$name] = [Environment]::GetEnvironmentVariable($name, 'Process') }
try {
    foreach ($name in $credentialNames) { [Environment]::SetEnvironmentVariable($name, $null, 'Process') }
    Assert-ExternalTest ($null -eq (New-UtpClaudeUsageEnvironment)) 'Without keys or a kept login the usage read needs no overrides.'
    foreach ($name in $credentialNames) { [Environment]::SetEnvironmentVariable($name, 'synthetic', 'Process') }
    $claudeEnvironment = New-UtpClaudeUsageEnvironment -ConfigDirectory 'C:\synthetic-login'
    foreach ($name in $credentialNames) {
        Assert-ExternalTest ($claudeEnvironment[$name] -ceq '') "$name must be empty for the Claude usage read."
        Assert-ExternalTest ([Environment]::GetEnvironmentVariable($name, 'Process') -ceq 'synthetic') "$name must stay as it was for UTP itself."
    }
    Assert-ExternalTest ($claudeEnvironment['CLAUDE_CONFIG_DIR'] -ceq 'C:\synthetic-login') 'The kept login must still answer for the account.'
    $childRead = Invoke-UtpExternalUsageCommand -FilePath (Join-Path $PSHOME 'powershell.exe') -Arguments @('-NoProfile','-Command','[Console]::Out.Write(([string]$env:ANTHROPIC_API_KEY).Length)') -EnvironmentOverrides $claudeEnvironment
    Assert-ExternalTest ($childRead.Output.Trim() -eq '0') 'The key must not reach the Claude CLI process.'
} finally {
    foreach ($name in $credentialNames) { [Environment]::SetEnvironmentVariable($name, $savedCredentials[$name], 'Process') }
}

# A malformed Claude quota response can recover; unsafe activity must stay paused.
$originalClaudeResolver=${function:Resolve-UtpClaudeUsageCli}
$originalCommandRunner=${function:Invoke-UtpExternalUsageCommand}
try {
    function Resolve-UtpClaudeUsageCli { return 'synthetic-cli.exe' }
    function Invoke-UtpExternalUsageCommand {
        param($FilePath,$Arguments,$MaximumBytes,[switch]$ClaudeUsageControl)
        if ($Arguments[0] -eq '--version') { return [pscustomobject]@{ExitCode=0;Output='2.1.286'} }
        return [pscustomobject]@{ExitCode=0;Output=$script:RecoveryReply}
    }
    $script:RecoveryReply='{}'
    $failed=Get-UtpClaudeControlUsage
    Assert-ExternalTest ($failed.errorCode -eq 'usage_response_unavailable') 'An unverifiable Claude response must have a recoverable classification.'
    Assert-ExternalTest ((Get-ProviderRetrySeconds $failed.errorCode 1) -eq 30) 'Retry a temporary Claude response failure after 30 seconds.'
    Assert-ExternalTest ((Get-ProviderRetrySeconds $failed.errorCode 20) -eq 900) 'Repeated failures must remain bounded to one attempt per 15 minutes.'
    $script:RecoveryReply=$claudeFixture
    Assert-ExternalTest ((Get-UtpClaudeControlUsage).available) 'A later verified response must recover without restarting Claude Desktop.'
    $script:RecoveryReply=$claudeFixture.Replace('"total_cost_usd":0','"total_cost_usd":0.001')
    $unsafe=Get-UtpClaudeControlUsage
    Assert-ExternalTest ($unsafe.errorCode -eq 'unexpected_model_activity' -and (Get-ProviderRetrySeconds $unsafe.errorCode 1) -eq -1) 'Unexpected model activity must never be retried.'
    $script:RecoveryReply=$claudeFixture.Replace('"behaviors":null','"behaviors":{}')
    $unsafe=Get-UtpClaudeControlUsage
    Assert-ExternalTest ($unsafe.errorCode -eq 'unexpected_transcript_activity' -and (Get-ProviderRetrySeconds $unsafe.errorCode 1) -eq -1) 'Unexpected transcript diagnostics must never be retried.'
    $script:RecoveryReply='{"session":{"total_cost_usd":0.001,"model_usage":{}},"behaviors":{}}'
    $unsafe=Get-UtpClaudeControlUsage
    Assert-ExternalTest ($unsafe.errorCode -eq 'unexpected_model_activity' -and (Get-ProviderRetrySeconds $unsafe.errorCode 1) -eq -1) 'Observed model activity must remain paused even when response fields are missing.'
    $script:RecoveryReply='{"behaviors":{}}'
    $unsafe=Get-UtpClaudeControlUsage
    Assert-ExternalTest ($unsafe.errorCode -eq 'unexpected_transcript_activity' -and (Get-ProviderRetrySeconds $unsafe.errorCode 1) -eq -1) 'Observed transcript activity must remain paused even when session data is missing.'
} finally {
    ${function:Resolve-UtpClaudeUsageCli}=$originalClaudeResolver
    ${function:Invoke-UtpExternalUsageCommand}=$originalCommandRunner
}

# Child processes below are local synthetic PowerShell fixtures, never providers.
$powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$commandResult = Invoke-UtpExternalUsageCommand -FilePath $powershell -Arguments @('-NoProfile','-Command',"[Console]::Error.Write(('e' * 32768)); [Console]::Out.Write('two words')")
Assert-ExternalTest ($commandResult.ExitCode -eq 0 -and $commandResult.Output -eq 'two words') 'The process runner must quote arguments and drain stderr without deadlock.'
Assert-ExternalRejected { Invoke-UtpExternalUsageCommand -FilePath $powershell -Arguments @('-NoProfile','-Command',"[Console]::Out.Write(('x' * 8192))") -MaximumBytes 64 } 'Output must be bounded while streaming.'
Assert-ExternalRejected { Invoke-UtpExternalUsageCommand -FilePath $powershell -Arguments @('-NoProfile','-Command','Start-Sleep -Seconds 5') -TimeoutMilliseconds 150 } 'Timed out owned child processes must be stopped.'

$controlFixture = @'
$first = [Console]::ReadLine() | ConvertFrom-Json
if ($first.type -ne 'control_request' -or $first.request.subtype -ne 'initialize') { exit 8 }
[Console]::WriteLine('{"type":"control_response","response":{"request_id":"utp-init","subtype":"success","response":{}}}')
$second = [Console]::ReadLine() | ConvertFrom-Json
if ($second.type -ne 'control_request' -or $second.request.subtype -ne 'get_usage' -or -not $second.request.skip_behaviors) { exit 9 }
[Console]::WriteLine('{"type":"control_response","response":{"request_id":"utp-usage","subtype":"success","response":{"session":{"total_cost_usd":0,"model_usage":{}},"rate_limits_available":false,"rate_limits":null,"behaviors":null}}}')
Start-Sleep -Seconds 5
'@
$originalInputEncoding = [Console]::InputEncoding
try {
    foreach ($withBom in @($false,$true)) {
        # Windows CI can use a UTF-8 console encoding whose default writer emits a BOM.
        [Console]::InputEncoding = New-Object System.Text.UTF8Encoding $withBom
        $control = Invoke-UtpExternalUsageCommand -FilePath $powershell -Arguments @('-NoProfile','-Command',$controlFixture) -ClaudeUsageControl
        $controlData = $control.Output | ConvertFrom-Json
        Assert-ExternalTest ($control.ExitCode -eq 0 -and $controlData.rate_limits_available -eq $false) 'Control protocol must use BOM-free JSON regardless of the host console encoding.'
        Assert-ExternalTest (([Console]::InputEncoding.GetPreamble().Length -gt 0) -eq $withBom) 'Starting the child must restore the host input encoding.'
    }
} finally { [Console]::InputEncoding = $originalInputEncoding }
$activityFixture = '[Console]::WriteLine(''{"type":"assistant","message":{}}''); Start-Sleep -Seconds 5'
Assert-ExternalRejected { Invoke-UtpExternalUsageCommand -FilePath $powershell -Arguments @('-NoProfile','-Command',$activityFixture) -ClaudeUsageControl } 'Unexpected model activity must stop the owned process.'

Write-Host 'External usage adapter tests passed (fixtures only; no provider calls).'
