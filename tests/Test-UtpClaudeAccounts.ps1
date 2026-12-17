$sourceRoot = Join-Path (Split-Path -Parent $PSScriptRoot) 'src'
$ErrorActionPreference = 'Stop'
. (Join-Path $sourceRoot 'Start-UsageTrayPill.ps1') -LibraryOnly
. (Join-Path $sourceRoot 'ExternalUsageAdapters.ps1')
Add-Type -AssemblyName System.Windows.Forms
function Check { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw $Message } }

# A disposable data folder with three kept logins and an unfinished sign-in; the Claude CLI never runs.
$root = Join-Path ([IO.Path]::GetTempPath()) ('UtpClaudeAccounts-' + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $root)
try {
    $script:DataDir = $root
    $script:Saves = 0
    $realSave = ${function:Save-State}
    function Save-State { $script:Saves++ }
    $script:CollectorStarts = 0
    function Start-UsageCollection { $script:CollectorStarts++ }
    $script:State = New-DefaultState
    $script:State.settings.claudeControlEnabled = $true
    $script:ClaudeAccountsRequest = $null
    $script:ClaudeAccountsRequestedAt = $null
    $one = '11111111-1111-4111-8111-111111111111'
    $two = '22222222-2222-4222-8222-222222222222'
    $three = '33333333-3333-4333-8333-333333333333'
    foreach ($pair in @(@($one, 'one@example.test'), @($two, 'two@example.test'), @($three, ''))) {
        $folder = Join-Path (Get-ClaudeAccountsDirectory) $pair[0]
        [void](New-Item -ItemType Directory -Path $folder -Force)
        $email = if ($pair[1]) { ',"emailAddress":"' + $pair[1] + '"' } else { '' }
        ('{"oauthAccount":{"accountUuid":"' + $pair[0] + '"' + $email + ',"displayName":"Fixture"}}') | Set-Content -LiteralPath (Join-Path $folder '.claude.json') -Encoding UTF8
    }
    [void](New-Item -ItemType Directory -Path (Join-Path (Get-ClaudeAccountsDirectory) 'pending-0123') -Force)
    Check (@(Get-ClaudeKeptAccounts).Count -eq 3) 'Only finished logins may count as accounts'
    Check ((Get-ClaudeLoginEmail -ConfigDirectory (Join-Path (Get-ClaudeAccountsDirectory) $one)) -eq 'one@example.test' -and (Get-ClaudeLoginEmail -ConfigDirectory (Join-Path (Get-ClaudeAccountsDirectory) $three)) -eq '') 'The e-mail address must come from the login, if it has one'

    # The collector asks every login once, one after another, and saves each answer as it arrives.
    $script:Asked = New-Object System.Collections.ArrayList
    $script:Answers = @{}
    function Get-UtpClaudeControlUsage {
        param([string]$ConfigDirectory = '')
        $account = [IO.Path]::GetFileName($ConfigDirectory)
        [void]$script:Asked.Add($account)
        $answer = $script:Answers[$account]
        if ($answer -eq 'timeout') { return New-UtpExternalUsageFailure 'claude-code-control' 'timeout' 'Synthetic timeout' }
        if ($answer -eq 'signed-out') { return New-UtpExternalUsageFailure 'claude-code-control' 'unsupported_auth_context' 'Synthetic sign-out' }
        $now = [DateTimeOffset]::UtcNow
        return [pscustomobject]@{ source = 'claude-code-control'; available = $true; errorCode = ''; items = @(
            [pscustomobject]@{ key = 'five_hour'; label = '5h'; remainingPercent = [double]$answer; resetsAt = $now.AddMinutes(95).ToString('o') },
            [pscustomobject]@{ key = 'seven_day'; label = 'weekly'; remainingPercent = 100.0; resetsAt = '' },
            [pscustomobject]@{ key = 'model_fable_weekly'; label = 'Fable weekly'; scoped = $true; remainingPercent = 84.0; resetsAt = $now.AddDays(3).ToString('o') }) }
    }
    $script:Answers = @{ $one = 43; $two = 70; $three = 12 }
    Update-ClaudeAccountsUsage -RequestToken 'first'
    $saved = Read-ClaudeAccountsUsage
    Check ((@($script:Asked) -join ',') -eq "$one,$two,$three" -and $saved.requestToken -eq 'first' -and [string]$saved.finishedAt -and @($saved.accounts).Count -eq 3) 'Every kept login must be asked once, one after another'
    Check (-not ((Get-Content -LiteralPath (Get-ClaudeAccountsUsagePath) -Raw) -match 'example\.test')) 'No e-mail address may be written to UTP''s own files'
    # A temporary failure keeps the last values, marked as such; a sign-out shows as one.
    $script:Answers = @{ $one = 'timeout'; $two = 'signed-out'; $three = 15 }
    Update-ClaudeAccountsUsage -RequestToken 'second'
    $byAccount = @{}
    foreach ($entry in @((Read-ClaudeAccountsUsage).accounts)) { $byAccount[[string]$entry.accountUuid] = $entry }
    Check ([bool]$byAccount[$one].stale -and @($byAccount[$one].items).Count -eq 3 -and $byAccount[$two].errorCode -eq 'unsupported_auth_context' -and @($byAccount[$two].items).Count -eq 0 -and -not [bool]$byAccount[$three].stale) 'Only a temporary failure may keep the last values'

    # The Accounts tab: a name or the e-mail address, the limits and a status, read from files only.
    $list = New-Object System.Windows.Forms.ListView
    foreach ($column in 'Account', '5-hour', 'Weekly', 'Model limits', 'Status') { [void]$list.Columns.Add($column) }
    $script:MainWindowControls = @{ Accounts = [pscustomobject]@{ Page = $null; List = $list; Hint = (New-Object System.Windows.Forms.Label); Refresh = (New-Object System.Windows.Forms.Button); Rename = (New-Object System.Windows.Forms.Button) } }
    function Get-ClaudeDesktopAccountUuid { return $one }
    Set-ClaudeAccountName -Account $one -Name "  Work`tlaptop | x  "
    Check ((Get-ClaudeAccountName -Account $one) -eq 'Work laptop x' -and $script:Saves -eq 1) 'A name must be saved as one short, clean line'
    Update-ClaudeAccountsList
    $rows = @($list.Items | ForEach-Object { (@($_.SubItems | ForEach-Object { $_.Text })) -join ' | ' })
    Check ($rows.Count -eq 3 -and $rows[0] -like 'Work laptop x (one@example.test) | 43%, resets in 1h3?m | 100% | Fable 84% | In Claude Desktop, Could not check; values from *') "The account in Claude Desktop must show its name, address and last values: $($rows[0])"
    Check ($rows[1] -eq 'two@example.test | -- | -- |  | Sign in again') "A signed-out account must say so: $($rows[1])"
    Check ($rows[2] -like 'Claude account | 15%, resets in 1h3?m | 100% | Fable 84% | Checked *') "An account without an address must still show: $($rows[2])"
    Check ($script:MainWindowControls.Accounts.Hint.Text -like 'To sign in again*' -and $list.Items[0].Tag.Account -eq $one) 'The tab must explain how to sign in again'

    # Opening the tab asks once; opening it again soon reuses the answers. Refresh always asks, but not twice at once.
    Check (-not (Request-ClaudeAccountsRefresh) -and $script:CollectorStarts -eq 0) 'Answers from the last three minutes must be reused'
    Check ([bool](Request-ClaudeAccountsRefresh -Force) -and ((Get-Content -LiteralPath (Join-Path $root 'refresh-requests.json') -Raw | ConvertFrom-Json).claudeAccounts -eq $script:ClaudeAccountsRequest) -and $script:CollectorStarts -eq 1) 'Refresh must ask the collector'
    Check (-not (Request-ClaudeAccountsRefresh -Force)) 'A second click right away must not queue another round'
    Update-ClaudeAccountsList
    Check ($script:MainWindowControls.Accounts.Hint.Text -eq 'Checking your accounts...' -and -not $script:MainWindowControls.Accounts.Refresh.Enabled) 'A running check must show and block Refresh'
    # The first answers of this round are in, the others not yet: still checking.
    $round = Read-ClaudeAccountsUsage
    $round.requestToken = $script:ClaudeAccountsRequest
    $round.finishedAt = ''
    $round | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Get-ClaudeAccountsUsagePath) -Encoding UTF8
    Update-ClaudeAccountsList
    Check ($script:MainWindowControls.Accounts.Hint.Text -eq 'Checking your accounts...' -and -not $script:MainWindowControls.Accounts.Refresh.Enabled) 'A round must count as running until every account answered'
    $round.finishedAt = [DateTimeOffset]::UtcNow.ToString('o')
    $round | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Get-ClaudeAccountsUsagePath) -Encoding UTF8
    Update-ClaudeAccountsList
    Check ($script:MainWindowControls.Accounts.Hint.Text -ne 'Checking your accounts...' -and $script:MainWindowControls.Accounts.Refresh.Enabled) 'A finished round must free Refresh again'
    $script:State.settings.claudeControlEnabled = $false
    $script:ClaudeAccountsRequestedAt = $null
    Update-ClaudeAccountsList
    Check (-not (Request-ClaudeAccountsRefresh -Force) -and $list.Items.Count -eq 0 -and $script:MainWindowControls.Accounts.Hint.Text -like 'Turn on Use Claude CLI quotas*') 'Without the CLI source the tab must explain how to turn it on'
    $script:State.settings.claudeControlEnabled = $true

    # A used-up or nearly used-up limit colours its own cell: red with white text at 0%, yellow with black text below 10%.
    Check ((Get-LimitAlertLevel 0) -eq 'empty' -and (Get-LimitAlertLevel 0.4) -eq 'low' -and (Get-LimitAlertLevel 9.9) -eq 'low' -and (Get-LimitAlertLevel 10) -eq '' -and (Get-LimitAlertLevel $null) -eq '' -and (Get-LimitAlertLevel 'x') -eq '') 'A limit must warn as it is shown: red at 0%, yellow below 10%'
    $soon = [DateTimeOffset]::Now
    $setItems = {
        param([hashtable]$ByAccount)
        $round = Read-ClaudeAccountsUsage
        foreach ($entry in @($round.accounts)) { if ($ByAccount.ContainsKey([string]$entry.accountUuid)) { $entry.items = $ByAccount[[string]$entry.accountUuid] } }
        $round | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Get-ClaudeAccountsUsagePath) -Encoding UTF8
        Update-ClaudeAccountsList
    }
    $cells = { param($row, [int[]]$Columns = @(1, 2, 3)) (@($Columns | ForEach-Object { $cell = $list.Items[$row].SubItems[$_]; if ([string]$cell.Tag -eq 'alert') { "$($cell.BackColor.R),$($cell.BackColor.G),$($cell.BackColor.B)/$($cell.ForeColor.R),$($cell.ForeColor.G),$($cell.ForeColor.B)" } else { '' } })) -join ' | ' }
    & $setItems @{
        $one = @(
            [pscustomobject]@{ key = 'five_hour'; label = '5h'; remainingPercent = 0.0; resetsAt = $soon.AddMinutes(40).ToString('o') },
            [pscustomobject]@{ key = 'seven_day'; label = 'weekly'; remainingPercent = 50.0; resetsAt = $soon.AddDays(3).ToString('o') })
        $three = @(
            [pscustomobject]@{ key = 'five_hour'; label = '5h'; remainingPercent = 7.0; resetsAt = $soon.AddMinutes(40).ToString('o') },
            [pscustomobject]@{ key = 'seven_day'; label = 'weekly'; remainingPercent = 0.4; resetsAt = $soon.AddDays(3).ToString('o') },
            [pscustomobject]@{ key = 'model_fable_weekly'; label = 'Fable weekly'; scoped = $true; remainingPercent = 0.0; resetsAt = $soon.AddDays(3).ToString('o') },
            [pscustomobject]@{ key = 'model_other_weekly'; label = 'Other weekly'; scoped = $true; remainingPercent = 0.0; resetsAt = $soon.AddMinutes(-5).ToString('o') })
    }
    Check ((& $cells 0) -eq '196,45,57/255,255,255 |  | ' -and (& $cells 0 0, 4) -eq ' | ') "A used-up 5-hour limit must colour only its own cell: $(& $cells 0)"
    Check ((& $cells 2) -eq '255,204,0/0,0,0 | 255,204,0/0,0,0 | 196,45,57/255,255,255' -and (& $cells 2 0, 4) -eq ' | ' -and $list.Items[2].SubItems[2].Text -like '<1%*' -and $list.Items[2].SubItems[3].Text -eq 'Fable 0%, Other --') "A nearly used-up weekly limit and a used-up model limit must colour only their own cells: $(& $cells 2)"
    Check ((& $cells 1) -eq ' |  | ') 'Rows without a low limit must keep their colours'
    Check ($list.Items[2].SubItems[4].BackColor.ToArgb() -eq $list.Items[2].BackColor.ToArgb() -and $list.Items[1].SubItems[1].BackColor.ToArgb() -eq $list.Items[1].BackColor.ToArgb() -and $list.Items[1].BackColor.ToArgb() -ne $list.Items[2].BackColor.ToArgb()) 'The other cells must keep the alternating row colour'

    # A used-up weekly limit colours the whole row: that account cannot be used until the weekly reset.
    & $setItems @{
        $one = @(
            [pscustomobject]@{ key = 'five_hour'; label = '5h'; remainingPercent = 43.0; resetsAt = $soon.AddMinutes(40).ToString('o') },
            [pscustomobject]@{ key = 'seven_day'; label = 'weekly'; remainingPercent = 0.0; resetsAt = $soon.AddMinutes(-5).ToString('o') })
        $three = @(
            [pscustomobject]@{ key = 'five_hour'; label = '5h'; remainingPercent = 7.0; resetsAt = $soon.AddMinutes(40).ToString('o') },
            [pscustomobject]@{ key = 'seven_day'; label = 'weekly'; remainingPercent = 0.0; resetsAt = $soon.AddDays(3).ToString('o') },
            [pscustomobject]@{ key = 'model_fable_weekly'; label = 'Fable weekly'; scoped = $true; remainingPercent = 61.0; resetsAt = $soon.AddDays(3).ToString('o') })
    }
    $redRow = (@(0..4 | ForEach-Object { '196,45,57/255,255,255' })) -join ' | '
    Check ((& $cells 2 (0..4)) -eq $redRow -and $list.Items[2].Tag.Account -eq $three) "A used-up weekly limit must colour the whole row: $(& $cells 2 (0..4))"
    Set-MainWindowListRows -List $list
    Check ((& $cells 2 (0..4)) -eq $redRow) 'A red row must stay red when the rows are coloured again'
    Check ($list.Items[0].SubItems[2].Text -eq '--' -and (& $cells 0 (0..4)) -eq ' |  |  |  | ') 'A weekly limit past its reset must not colour the row'

    # The name of the account in use leads the Claude side of the pill and the quick view; no name, no change.
    $script:ClaudeControlUsagePath = Join-Path $root 'claude-control-usage.json'
    function Get-ClaudeUsageLogin { return [pscustomobject]@{ Account = $one; ConfigDirectory = (Join-Path (Get-ClaudeAccountsDirectory) $one); Missing = $false } }
    $now = [DateTimeOffset]::Now
    [pscustomobject]@{ source = 'claude-code-control'; available = $true; stale = $false; lastCheckedAt = $now.ToString('o'); lastSuccessAt = $now.ToString('o'); lastError = ''; errorCode = ''; accountUuid = $one; items = @(
        [pscustomobject]@{ key = 'five_hour'; label = '5h'; remainingPercent = 43.0; resetsAt = $now.AddMinutes(95).ToString('o') },
        [pscustomobject]@{ key = 'seven_day'; label = 'weekly'; remainingPercent = 90.0; resetsAt = $now.AddDays(3).ToString('o') }) } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $script:ClaudeControlUsagePath -Encoding UTF8
    $text = { (@((Get-TaskbarBadgeSegment -Source claude -Detail all).Items | ForEach-Object { "$($_.Label) $($_.Text)" })) -join ', ' }
    Check ((& $text) -eq 'Work laptop x 5h 43%, wk 90%' -and (Get-TaskbarBadgeData -Source claude -AllWindows).AccountName -eq 'Work laptop x') "The account name must lead the Claude side: $(& $text)"
    $narrow = (Get-TaskbarBadgeData -Source claude).Width
    Set-ClaudeAccountName -Account $one -Name ''
    Check ((& $text) -eq '5h 43%, wk 90%' -and (Get-TaskbarBadgeData -Source claude).Width -lt $narrow) 'Without a name the Claude side must stay as it was'

    # Names and turned-on model limits survive a real save and load.
    $script:DataPath = Join-Path $root 'data.json'
    Set-ClaudeAccountName -Account $one -Name 'Work'
    $script:State.settings.taskbarBadgeShownWindows = @('claude|Fable weekly')
    & $realSave
    $loaded = Load-State
    Check ($loaded.settings.claudeAccountNames.$one -eq 'Work' -and (@($loaded.settings.taskbarBadgeShownWindows) -join ',') -eq 'claude|Fable weekly') 'Account names and turned-on limits must survive a restart'

    # Saved names keep only real account identifiers; the collector asks the accounts only on request.
    $state = New-DefaultState
    $state.settings.claudeAccountNames = [pscustomobject]@{ $one = 'Good'; 'not-an-account' = 'Bad'; $two = '   ' }
    $normalized = Normalize-State $state
    Check ((@($normalized.settings.claudeAccountNames.PSObject.Properties | ForEach-Object { $_.Name }) -join ',') -eq $one) 'Only names for real account identifiers may stay'
    $collector = Get-Content -LiteralPath (Join-Path $sourceRoot 'Start-UsageCollector.ps1') -Raw
    Check ($collector -match "Source -eq 'claude' -and \`$accountsToken" -and $collector -match 'Update-ClaudeAccountsUsage -RequestToken \$accountsToken') 'Only the Claude collector may ask the accounts, and only on request'
    Write-Output 'Claude account tests OK (kept logins, one round per request, no addresses on disk, tab rows, warning cells, red rows, refresh rules, name in the pill)'
}
finally {
    $resolved = [IO.Path]::GetFullPath($root)
    if ($resolved.StartsWith([IO.Path]::GetTempPath(), [StringComparison]::OrdinalIgnoreCase) -and (Split-Path $resolved -Leaf) -like 'UtpClaudeAccounts-*') { Remove-Item -LiteralPath $resolved -Recurse -Force -ErrorAction SilentlyContinue }
}
