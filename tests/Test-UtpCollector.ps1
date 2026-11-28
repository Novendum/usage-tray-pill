$sourceRoot = Join-Path (Split-Path -Parent $PSScriptRoot) 'src'
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'Test-ProcessHelpers.ps1')
. (Join-Path $sourceRoot 'Start-UsageTrayPill.ps1') -LibraryOnly
function Check {param([bool]$Value,[string]$Message) if(-not $Value){throw $Message}}
Check ((Format-RemainingPercent 0.4) -eq '<1%') 'Fractional allowance must not be displayed as exhausted'
Check ((Format-RemainingPercent 0) -eq '0%') 'Zero must remain zero'
Check ((Format-RemainingPercent $null) -eq '--') 'Unknown must stay unknown'
Check ((Get-ProviderRetrySeconds auth_expired 10) -eq -1) 'Expired authentication must pause polling'
Check ((Get-ProviderRetrySeconds auth_required 10) -eq -1) 'CLI sign-in requirements must also pause polling'
Check ((Get-ProviderRetrySeconds unexpected_model_activity 1) -eq -1) 'Unexpected model activity must never be retried automatically'
Check ((Get-ProviderRetrySeconds rate_limited 1 240) -eq 240) 'Honor provider Retry-After'
Check ((Get-ProviderRetrySeconds network_error 5) -gt (Get-ProviderRetrySeconds network_error 1)) 'Network failures must back off'
# A renewing subscription can briefly be reported as missing: check again after five minutes, then at most hourly.
Check ((Get-ProviderRetrySeconds subscription_required 1) -eq 300 -and (Get-ProviderRetrySeconds subscription_required 2) -eq 600 -and (Get-ProviderRetrySeconds subscription_required 20) -eq 3600) 'A missing subscription must be checked again after five minutes, then at most hourly'
Check ((Get-ProviderRetrySeconds api_key_required 1) -eq -1 -and (Get-ProviderRetrySeconds access_denied 1) -eq -1) 'Missing keys and denied access must still pause polling'
$resetTime=(Get-Date).AddSeconds(20)
Check ((Get-NextQuotaReset ([pscustomobject]@{items=@([pscustomobject]@{resetsAt=$resetTime.ToString('o')})})) -eq $resetTime) 'Schedule an early refresh at the actual quota reset'
Add-Type @'
public sealed class UtpDeadlineProbe : System.Net.WebRequest {
 public readonly System.Threading.ManualResetEvent Aborted=new System.Threading.ManualResetEvent(false);
 public override void Abort(){Aborted.Set();}
}
'@
$probe=New-Object UtpDeadlineProbe
$deadlineGuard=New-Object UtpRequestDeadline $probe,50
try {Check ($probe.Aborted.WaitOne(1000)) 'The absolute deadline must abort a request independently of stream progress'} finally {$deadlineGuard.Dispose();$probe.Aborted.Dispose()}
$root=Join-Path $env:TEMP ('UtpCollectorTest-'+[guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $root)
$oldPath=$env:PATH
$process=$null;$monitor=$null
try {
    $script:DataDir=$root;$script:DataPath=Join-Path $root 'data.json'
    $script:QwenCredentialPath=Join-Path $root 'qwen-token-plan-credentials.json'
    $script:State=New-DefaultState
    $script:State.planName='Preserve this note'
    Save-State
    $before=(Get-FileHash $script:DataPath).Hash
    if(-not ('UtpUsageFileMonitor' -as [type])){Add-Type -Path (Join-Path $sourceRoot 'UsageFileMonitor.cs')}
    $monitor=New-Object UtpUsageFileMonitor $root
    [void]$monitor.ConsumeChanges()
    $mock=@'
$ErrorActionPreference='Stop'
[IO.File]::WriteAllText((Join-Path $PSScriptRoot 'server-pid.txt'),[string]$PID)
while($null -ne ($line=[Console]::ReadLine())) {
 $request=$line|ConvertFrom-Json
 if($request.method -eq 'initialize'){[Console]::WriteLine((@{id=$request.id;result=@{}}|ConvertTo-Json -Compress))}
 if($request.method -eq 'account/rateLimits/read'){
  Add-Content -LiteralPath (Join-Path $PSScriptRoot 'reads.txt') -Value $request.id
  $reply=@{id=$request.id;result=@{rateLimits=@{limitId='codex';primary=@{usedPercent=99.6;windowDurationMins=10080;resetsAt=[DateTimeOffset]::UtcNow.AddDays(1).ToUnixTimeSeconds()}}}}
  [Console]::WriteLine(($reply|ConvertTo-Json -Depth 8 -Compress))
 }
}
'@
    [IO.File]::WriteAllText((Join-Path $root 'mock.ps1'),$mock)
    [IO.File]::WriteAllText((Join-Path $root 'codex.cmd'),"@echo off`r`n`"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe`" -NoProfile -ExecutionPolicy Bypass -File `"%~dp0mock.ps1`"`r`n")
    $env:PATH="$root;$oldPath"
    # Exercise the main script's one-shot path without relying on collector imports.
    $originalResolver=${function:Resolve-CodexCommandPath}
    $originalInputEncoding=[Console]::InputEncoding
    $script:FakeCodexPath=Join-Path $root 'codex.cmd'
    try {
        function Resolve-CodexCommandPath { return $script:FakeCodexPath }
        [Console]::InputEncoding=New-Object System.Text.UTF8Encoding $true
        $single=Invoke-CodexRateLimitsRead
        Check ($single.rateLimits.primary.usedPercent -eq 99.6) 'One-shot Codex JSONL must work with a BOM-bearing host console'
    } finally {
        Close-CodexConnection
        [Console]::InputEncoding=$originalInputEncoding
        ${function:Resolve-CodexCommandPath}=$originalResolver
    }
    Remove-Item -LiteralPath (Join-Path $root 'reads.txt')
    $exe=Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $ownerTicks=(Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks
    $collector=Join-Path $sourceRoot 'Start-UsageCollector.ps1'
    $process=Start-UtpHiddenTestProcess -FilePath $exe -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File',('"'+$collector+'"'),'-OwnerProcessId',$PID,'-OwnerStartTicks',$ownerTicks,'-DataDirectory',('"'+$root+'"'),'-Sources','codex')
    $cache=Join-Path $root 'codex-usage.json'
    $deadline=(Get-Date).AddSeconds(20)
    while(-not (Test-Path $cache) -and -not $process.HasExited -and (Get-Date) -lt $deadline){Start-Sleep -Milliseconds 100}
    if(-not (Test-Path $cache)){throw ('Collector did not produce a snapshot: '+$(if($process.UtpTestError.IsCompleted){$process.UtpTestError.Result}else{'collector did not finish'}))}
    $snapshot=Get-Content $cache -Raw|ConvertFrom-Json
    Check ([Math]::Abs($snapshot.buckets[0].primaryRemainingPercent-0.4) -lt 0.001) 'Collector must preserve provider precision'
    Check ($monitor.ConsumeChanges()) 'Atomic provider writes must wake the UI watcher'
    $serverId=[IO.File]::ReadAllText((Join-Path $root 'server-pid.txt'))
    @{codex=[guid]::NewGuid().ToString('N')}|ConvertTo-Json|Set-Content (Join-Path $root 'refresh-requests.json')
    $deadline=(Get-Date).AddSeconds(8)
    while(@(Get-Content (Join-Path $root 'reads.txt')).Count -lt 2 -and (Get-Date) -lt $deadline){Start-Sleep -Milliseconds 100}
    Check (@(Get-Content (Join-Path $root 'reads.txt')).Count -ge 2) 'A manual request must reach the collector'
    Check ([IO.File]::ReadAllText((Join-Path $root 'server-pid.txt')) -eq $serverId) 'Codex process must be reused across reads'
    Check ((Get-FileHash $script:DataPath).Hash -eq $before) 'Collector must not modify settings or notes'
    Check (-not $process.HasExited) 'Collector must stay alive after a completed request'
    Stop-OwnedRefreshProcess $process;$process=$null
    $script:State.settings.autoPollLiveUsage=$false
    Save-State
    $readCount=@(Get-Content (Join-Path $root 'reads.txt')).Count
    $process=Start-UtpHiddenTestProcess -FilePath $exe -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File',('"'+$collector+'"'),'-OwnerProcessId',$PID,'-OwnerStartTicks',$ownerTicks,'-DataDirectory',('"'+$root+'"'),'-Sources','codex')
    Start-Sleep -Seconds 2
    Check (@(Get-Content (Join-Path $root 'reads.txt')).Count -eq $readCount) 'Restart must not replay an already consumed refresh when automatic polling is disabled'
    Stop-OwnedRefreshProcess $process;$process=$null
    function Refresh-Tray {}
    function Start-QwenUsageRefresh {}
    function Stop-QwenUsageRefresh {}
    $script:State.settings.taskbarBadgeDefaultSource='qwen'
    [IO.File]::WriteAllText($script:QwenCredentialPath,'test encrypted credential marker')
    Set-QwenEnabled $false
    Check (-not $script:State.settings.qwenTokenPlanEnabled -and (Get-TaskbarBadgeSources) -notcontains 'qwen') 'Disabled Qwen must disappear from provider cycling'
    Check (Test-Path $script:QwenCredentialPath) 'Disabling must preserve the saved Qwen connection'
    Set-QwenEnabled $true
    Check ((Get-TaskbarBadgeSources) -contains 'qwen') 'Qwen can be enabled again'
    $script:ClaudeControlUsagePath=Join-Path $root 'claude-control-usage.json'
    $script:State.settings.claudeControlEnabled=$true
    @{source='claude-code-control';available=$true;lastError='';lastCheckedAt=(Get-Date).ToString('o');items=@(@{key='five_hour';label='5h';remainingPercent=0.4;resetsAt=(Get-Date).AddHours(1).ToString('o')},@{key='seven_day';label='weekly';remainingPercent=72;resetsAt=(Get-Date).AddDays(1).ToString('o')})}|ConvertTo-Json -Depth 6|Set-Content $script:ClaudeControlUsagePath
    $claude=Get-ClaudeUsageSnapshot
    Check ($claude.source -eq 'claude-code-control' -and $claude.fiveHourRemainingPercent -eq 0.4 -and $claude.sevenDayRemainingPercent -eq 72) 'Selected CLI source must feed the existing Claude display without losing precision'
    $grouped=@(Get-AntigravityDisplayItems ([pscustomobject]@{items=@([pscustomobject]@{key='gemini-weekly';family='Gemini';remainingPercent=40},[pscustomobject]@{key='gemini-5h';family='Gemini';remainingPercent=90})}))
    Check ($grouped.Count -eq 2 -and $grouped[0].key -eq 'gemini-5h' -and $grouped[1].key -eq 'gemini-weekly') 'The Antigravity view must keep both windows of a group, 5-hour first'
    # An unused Antigravity window has no reset time; reading it back must keep its 100%.
    $script:AntigravityUsagePath=Join-Path $root 'antigravity-usage.json'
    @{source='antigravity-cli';available=$true;lastCheckedAt=(Get-Date).ToString('o');items=@(@{key='3p-5h';family='Other';label='Other 5h';remainingPercent=100.0;resetsAt=''},@{key='gemini-5h';family='Gemini';label='Gemini 5h';remainingPercent=40;resetsAt=(Get-Date).AddMinutes(-1).ToString('o')})}|ConvertTo-Json -Depth 6|Set-Content $script:AntigravityUsagePath
    $antigravity=Get-AntigravityUsageSnapshot
    Check ($antigravity.items[0].remainingPercent -eq 100 -and $null -eq $antigravity.items[1].remainingPercent) 'An unused Antigravity window must keep its 100%; an expired one must not'
    Write-Output 'Collector, precision, pause and watcher tests OK'
} finally {
    if($null -ne $process){Stop-OwnedRefreshProcess $process}
    if($null -ne $monitor){$monitor.Dispose()}
    $env:PATH=$oldPath
    $resolved=[IO.Path]::GetFullPath($root)
    if($resolved.StartsWith([IO.Path]::GetTempPath(),[StringComparison]::OrdinalIgnoreCase) -and (Split-Path $resolved -Leaf) -like 'UtpCollectorTest-*'){Remove-Item -LiteralPath $resolved -Recurse -Force}
}
