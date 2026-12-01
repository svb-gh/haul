#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeDiscovery {
    Import-Module (Join-Path $PSScriptRoot 'support\TestServer.psm1') -Force
    $noAria2 = -not (Get-Command aria2c -CommandType Application -ErrorAction Ignore)
    $noServer = $noAria2 -or -not (Find-TestPython)
    if ($noServer) {
        Write-Warning 'Skipping retry integration tests: they need aria2c and Python 3.'
    }
}

BeforeAll {
    $modulePath = Join-Path $PSScriptRoot '..\src\Haul\Haul.psd1'
    Import-Module $modulePath -Force
    Import-Module (Join-Path $PSScriptRoot 'support\TestServer.psm1') -Force
    $savedAppData = $env:APPDATA
    $savedLocalAppData = $env:LOCALAPPDATA

    # A new profile and destination, so no test touches the real folders or another test's.
    function New-Profile {
        $folder = Join-Path $TestDrive "it's [1] zażółć $([guid]::NewGuid().ToString('N'))"
        $env:APPDATA = Join-Path $folder 'Roaming'
        $env:LOCALAPPDATA = Join-Path $folder 'Local'
        Join-Path $folder 'files'
    }

    function Set-RetryConfig([int]$Attempts, [object[]]$WaitSeconds) {
        $null = New-Item -ItemType Directory -Force (Join-Path $env:APPDATA 'Haul')
        @{ retry = @{ attempts = $Attempts; waitSeconds = $WaitSeconds } } | ConvertTo-Json -Depth 3 |
            Set-Content -LiteralPath (Join-Path $env:APPDATA 'Haul\config.json')
    }

    function Get-TestOptions([string]$Destination) {
        $config = [pscustomobject]@{
            downloadDir = $Destination; connections = 1; disableIpv6 = $false; userAgent = $null
        }
        New-HaulOptions -Config $config
    }

    # The only item of this test's profile.
    function Get-OnlyState {
        $files = @([IO.Directory]::GetFiles((Get-HaulPaths).StateDir))
        $files.Count | Should -Be 1
        Get-HaulItemState -Id ([IO.Path]::GetFileNameWithoutExtension($files[0]))
    }

    # Without the time at the start of each line.
    function Get-LogMessages([string]$Path) {
        [IO.File]::ReadAllLines($Path) -replace '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}  '
    }
}

AfterAll {
    $env:APPDATA = $savedAppData
    $env:LOCALAPPDATA = $savedLocalAppData
}

Describe 'Invoke-HaulItem retries, with aria2 replaced' {
    BeforeEach {
        $destination = New-Profile
        $options = Get-TestOptions $destination
        $waits = [Collections.Generic.List[double]]::new()
        $sleep = { param($seconds) $waits.Add($seconds); 'output that must be ignored' }
        # One category for each attempt. The last one repeats.
        $script:categories = @('ok')
        $script:body = 'data'
        $script:runs = [Collections.Generic.List[object]]::new()

        Mock -ModuleName Haul Write-Host { }
        Mock -ModuleName Haul Invoke-Aria2Download {
            $category = $script:categories[[Math]::Min($script:runs.Count, $script:categories.Count - 1)]
            $id = Split-Path $PartialDir -Leaf
            $script:runs.Add([pscustomobject]@{
                    Url = $Url; PartialDir = $PartialDir; LogFile = $LogFile
                    # What was on disk while this attempt ran.
                    State = Get-HaulItemState -Id $id
                })
            $file = Join-Path $PartialDir 'file.bin'
            [IO.File]::WriteAllText($file, $script:body)
            [IO.File]::WriteAllText($LogFile, 'aria2 log')
            [pscustomobject]@{
                ExitCode = $category -eq 'ok' ? 0 : 9
                Category = $category
                Message  = "message for $category"
                File     = $category -eq 'ok' ? $file : $null
                Stalled  = $false
            }
        }

        function Invoke-TestItem([hashtable]$Extra = @{}) {
            if (-not $Extra.ContainsKey('SleepAction')) { $Extra.SleepAction = $sleep }
            Invoke-HaulItem -Options $options -Url 'https://example.com/file.bin' @Extra
        }
    }

    It 'is done after retries, with the waits from the config, in one partial folder' {
        $script:categories = 'retry', 'retry', 'ok'
        $result = @(Invoke-TestItem)
        $result.Count | Should -Be 1
        $result[0].Status | Should -BeExactly 'done'
        $result[0].Category | Should -BeExactly 'ok'
        $script:runs.Count | Should -Be 3
        $waits | Should -Be 15, 60
        @($script:runs.PartialDir | Select-Object -Unique).Count | Should -Be 1
        @($script:runs.LogFile | Select-Object -Unique) | Should -BeExactly $result[0].Aria2Log
        @($script:runs.Url | Select-Object -Unique) | Should -BeExactly 'https://example.com/file.bin'
        Should -Invoke -ModuleName Haul Write-Host -Times 2 -Exactly -ParameterFilter { $Object -eq 'message for retry' }
    }

    It 'fails after all attempts, and the last wait repeats' {
        Set-RetryConfig -Attempts 6 -WaitSeconds 1, 2.5
        $script:categories = @('retry')
        $result = Invoke-TestItem
        $result.Status | Should -BeExactly 'failed'
        $result.Category | Should -BeExactly 'retry'
        $result.Message | Should -BeExactly 'message for retry'
        $script:runs.Count | Should -Be 6
        $waits | Should -Be 1, 2.5, 2.5, 2.5, 2.5
    }

    It 'makes 4 attempts by default' {
        $script:categories = @('retry')
        (Invoke-TestItem).Status | Should -BeExactly 'failed'
        $script:runs.Count | Should -Be 4
        $waits | Should -Be 15, 60, 180
    }

    It "doesn't wait when only one attempt is allowed" {
        Set-RetryConfig -Attempts 1 -WaitSeconds @(5)
        $script:categories = @('retry')
        (Invoke-TestItem).Status | Should -BeExactly 'failed'
        $script:runs.Count | Should -Be 1
        $waits.Count | Should -Be 0
    }

    It "doesn't retry <_>" -ForEach 'expired?', 'fatal' {
        $script:categories = $_, 'ok'
        $result = Invoke-TestItem
        $result.Status | Should -BeExactly 'failed'
        $result.Category | Should -BeExactly $_
        $script:runs.Count | Should -Be 1
        $waits.Count | Should -Be 0
        $state = Get-OnlyState
        $state.Status | Should -BeExactly 'failed'
        $state.LastCategory | Should -BeExactly $_
        $state.LastError | Should -BeExactly $result.Message
    }

    It 'adds the hint about the link only for expired?' {
        $script:categories = @('expired?')
        (Invoke-TestItem).Message | Should -BeExactly ('message for expired? The link may have expired. ' +
            'Run haul to give this item a new link.')
        $script:runs.Clear()
        $script:categories = @('fatal')
        (Invoke-TestItem).Message | Should -BeExactly 'message for fatal'
    }

    It 'stops retrying when a later attempt fails for good' {
        $script:categories = 'retry', 'fatal', 'ok'
        (Invoke-TestItem).Category | Should -BeExactly 'fatal'
        $script:runs.Count | Should -Be 2
        $waits | Should -Be 15
    }

    It "saves the state before the first attempt and after each change" {
        $script:categories = 'retry', 'ok'
        $seen = @{}
        $null = Invoke-TestItem @{ SleepAction = { $seen.State = Get-OnlyState } }
        $script:runs[0].State.Status | Should -BeExactly 'downloading'
        $script:runs[0].State.Attempts | Should -Be 1
        $script:runs[0].State.LastError | Should -BeNullOrEmpty
        $seen.State.Status | Should -BeExactly 'downloading'
        $seen.State.LastCategory | Should -BeExactly 'retry'
        $seen.State.LastError | Should -BeExactly 'message for retry'
        $script:runs[1].State.Attempts | Should -Be 2
    }

    It 'keeps the state, the partial folder and both logs of a failed item' {
        $script:categories = @('fatal')
        $result = Invoke-TestItem
        $state = Get-OnlyState
        $state.Id | Should -BeExactly $result.ItemId
        $state.Url | Should -BeExactly 'https://example.com/file.bin'
        $state.Destination | Should -BeExactly $destination
        $state.Attempts | Should -Be 1
        $state.File | Should -BeNullOrEmpty
        Test-Path -LiteralPath $state.PartialDir | Should -BeTrue
        Test-Path -LiteralPath $result.Aria2Log | Should -BeTrue
        Test-Path -LiteralPath $result.HaulLog | Should -BeTrue
        @(Get-HaulUnfinishedItems).Id | Should -BeExactly $result.ItemId
    }

    It 'removes the state of a done item and keeps the logs' {
        $result = Invoke-TestItem
        $result.Status | Should -BeExactly 'done'
        [IO.Directory]::GetFiles((Get-HaulPaths).StateDir) | Should -BeNullOrEmpty
        Test-Path -LiteralPath $result.Aria2Log | Should -BeTrue
        Test-Path -LiteralPath $result.HaulLog | Should -BeTrue
    }

    It 'logs every step' {
        $script:categories = 'retry', 'ok'
        $result = Invoke-TestItem
        Get-LogMessages $result.HaulLog | Should -BeExactly @(
            'Item created.'
            'Attempt 1/4 started.'
            'Attempt 1/4: retry, aria2 exit code 9. message for retry'
            'Waiting 15 s before the next attempt.'
            'Attempt 2/4 started.'
            'Attempt 2/4: ok, aria2 exit code 0. message for ok'
            'HTML check: passed.'
            "Final status: done. Saved to '$($result.File)'."
        )
    }

    It 'fails an HTML result without retrying, and logs the check' {
        $script:body = '<!DOCTYPE html>'
        $result = Invoke-TestItem
        $result.Status | Should -BeExactly 'failed'
        $result.Category | Should -BeExactly 'expired?'
        $script:runs.Count | Should -Be 1
        (Get-OnlyState).LastCategory | Should -BeExactly 'expired?'
        Get-LogMessages $result.HaulLog | Should -Contain 'HTML check: the result is an HTML page.'
    }

    It 'logs that the HTML check was skipped' {
        $options.AllowHtml = $true
        $script:body = '<!DOCTYPE html>'
        $result = Invoke-TestItem
        $result.Status | Should -BeExactly 'done'
        Get-LogMessages $result.HaulLog | Should -Contain 'HTML check: skipped (--allow-html).'
    }

    It 'saves a conflict with the downloaded file, and logs the choice' {
        $null = New-Item -ItemType Directory -Path $destination
        [IO.File]::WriteAllText((Join-Path $destination 'file.bin'), 'old')
        $result = Invoke-TestItem @{ ChoiceProvider = { 'S' } }
        $result.Status | Should -BeExactly 'conflict'
        $state = Get-OnlyState
        $state.Status | Should -BeExactly 'conflict'
        $state.File | Should -BeExactly (Join-Path $state.PartialDir 'file.bin')
        $state.LastCategory | Should -BeExactly 'ok'
        $log = Get-LogMessages $result.HaulLog
        $log | Should -Contain 'File exists: file.bin. Choice: S.'
        $log[-1] | Should -BeLike 'Final status: conflict.*'
    }

    It 'asks on the console when no choice is provided' {
        Mock -ModuleName Haul Read-HaulConflictChoice { 'K' }
        $null = New-Item -ItemType Directory -Path $destination
        [IO.File]::WriteAllText((Join-Path $destination 'file.bin'), 'old')
        $result = Invoke-TestItem
        $result.Status | Should -BeExactly 'done'
        Get-LogMessages $result.HaulLog | Should -Contain 'File exists: file.bin. Choice: K.'
        Should -Invoke -ModuleName Haul Read-HaulConflictChoice -Times 1 -Exactly
    }

    It 'fails without retrying when something goes wrong' {
        Mock -ModuleName Haul Invoke-Aria2Download { throw 'aria2 not found.' }
        $result = Invoke-TestItem
        $result.Status | Should -BeExactly 'failed'
        $result.Category | Should -BeExactly 'fatal'
        $waits.Count | Should -Be 0
        (Get-OnlyState).LastError | Should -BeExactly 'aria2 not found.'
        Should -Invoke -ModuleName Haul Invoke-Aria2Download -Times 1 -Exactly
    }

    It 'saves a stopped download as stopped, and throws' {
        $script:categories = 'stopped', 'ok'
        { Invoke-TestItem } | Should -Throw -ExceptionType ([OperationCanceledException])
        $script:runs.Count | Should -Be 1
        $state = Get-OnlyState
        $state.Status | Should -BeExactly 'stopped'
        $state.LastCategory | Should -BeExactly 'stopped'
        Test-Path -LiteralPath $state.PartialDir | Should -BeTrue
        (Get-LogMessages $state.HaulLog)[-1] | Should -BeExactly 'Final status: stopped. The download was stopped.'
    }

    It 'saves the item as stopped and rethrows when aria2 is interrupted by an exception' {
        Mock -ModuleName Haul Invoke-Aria2Download { throw [OperationCanceledException]::new('interrupted') }
        { Invoke-TestItem } | Should -Throw -ExceptionType ([OperationCanceledException]) `
            -ExpectedMessage 'interrupted'
        (Get-OnlyState).Status | Should -BeExactly 'stopped'
    }

    It 'saves the item as stopped when it is stopped between attempts' {
        $script:categories = @('retry')
        { Invoke-TestItem @{ SleepAction = { throw [OperationCanceledException]::new() } } } |
            Should -Throw -ExceptionType ([OperationCanceledException])
        $script:runs.Count | Should -Be 1
        (Get-OnlyState).Status | Should -BeExactly 'stopped'
    }

    It 'stays done when the state file cannot be removed' {
        Mock -ModuleName Haul Remove-HaulItemState { throw 'locked' }
        $output = @(Invoke-TestItem 3>&1)
        "$($output[0])" | Should -BeLike "Couldn't update the state*locked"
        $output[-1].Status | Should -BeExactly 'done'
    }
}

Describe 'Wait-HaulRetry' {
    It 'counts down and returns when the time is up' {
        Mock -ModuleName Haul Write-Host { }
        $time = Measure-Command {
            InModuleScope Haul { Wait-HaulRetry -Seconds 1.2 -Attempt 2 -Attempts 4 }
        }
        $time.TotalSeconds | Should -BeGreaterThan 1.15
        $time.TotalSeconds | Should -BeLessThan 5
        Should -Invoke -ModuleName Haul Write-Host -Times 1 -Exactly `
            -ParameterFilter { "$Object".Trim() -ceq 'Retry 2/4 in 2 s...' }
    }
}

Describe 'Invoke-HaulItem retries against the test server' -Skip:$noServer {
    BeforeAll {
        $root = Join-Path $TestDrive 'served'
        $null = New-Item -ItemType Directory $root
        $hash = New-TestFile -Path (Join-Path $root 'flaky.bin') -SizeMB 4
        Copy-Item -LiteralPath (Join-Path $root 'flaky.bin') -Destination (Join-Path $root 'broken.bin')
        $server = Start-TestServer -Root $root
    }
    BeforeEach {
        $destination = New-Profile
        $options = Get-TestOptions $destination
        Mock -ModuleName Haul Write-Host { }
    }
    AfterAll {
        if (Get-Variable server -ErrorAction Ignore) { Stop-TestServer $server }
    }

    It 'gets the file through retries, with matching bytes' {
        $waits = [Collections.Generic.List[double]]::new()
        # aria2 asks 3 times in each run, so the first two runs fail.
        $result = Invoke-HaulItem -Options $options -Url "$($server.BaseUrl)/flaky.bin?fail_first=6" `
            -SleepAction { param($seconds) $waits.Add($seconds) }
        $result.Status | Should -BeExactly 'done'
        $waits | Should -Be 15, 60
        (Get-FileHash -LiteralPath $result.File -Algorithm SHA256).Hash | Should -BeExactly $hash
        [IO.Directory]::GetFiles((Get-HaulPaths).StateDir) | Should -BeNullOrEmpty
        $log = Get-LogMessages $result.HaulLog
        $log | Should -Contain 'Attempt 1/4: retry, aria2 exit code 29. The server is temporarily unavailable. (aria2 exit code 29)'
        $log | Should -Contain 'Attempt 3/4: ok, aria2 exit code 0. Downloaded.'
        Test-Path -LiteralPath $result.Aria2Log | Should -BeTrue
    }

    It 'leaves a failed download with its state, partial file, .aria2 file and logs' {
        Set-RetryConfig -Attempts 2 -WaitSeconds @(1)
        # Every answer breaks off, so each run gets a little further and then gives up.
        $result = Invoke-HaulItem -Options $options -Url "$($server.BaseUrl)/broken.bin?drop_after=100000" `
            -SleepAction { }
        $result.Status | Should -BeExactly 'failed'
        $result.Category | Should -BeExactly 'retry'
        $state = Get-OnlyState
        $state.Status | Should -BeExactly 'failed'
        $state.Attempts | Should -Be 2
        $partial = Join-Path $state.PartialDir 'broken.bin'
        Test-Path -LiteralPath $partial | Should -BeTrue
        Test-Path -LiteralPath "$partial.aria2" | Should -BeTrue
        Test-Path -LiteralPath $state.Aria2Log | Should -BeTrue
        Test-Path -LiteralPath $state.HaulLog | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $destination 'broken.bin') | Should -BeFalse
    }

    It 'saves the item as stopped when PowerShell stops it during the countdown' {
        # A real stop, as with Ctrl+C, in another runspace: no exception is faked, and the default
        # countdown is running.
        $shell = [powershell]::Create()
        try {
            $null = $shell.AddScript({
                    param($Module, $Options, $Url)
                    Import-Module $Module
                    Invoke-HaulItem -Options $Options -Url $Url
                    'the caller went on'
                }).AddArgument($modulePath).AddArgument($options).AddArgument(
                "$($server.BaseUrl)/flaky.bin?status=500")
            $output = [Management.Automation.PSDataCollection[psobject]]::new()
            $run = $shell.BeginInvoke([Management.Automation.PSDataCollection[psobject]]::new(), $output)

            $stateDir = (Get-HaulPaths).StateDir
            $deadline = [datetime]::Now.AddSeconds(60)
            $waiting = $false
            while (-not $waiting) {
                if ($run.IsCompleted -or [datetime]::Now -gt $deadline) { throw 'The countdown never started.' }
                Start-Sleep -Milliseconds 200
                $logs = @([IO.Directory]::GetFiles((Get-HaulPaths).LogDir, '*.haul.log'))
                $waiting = $logs.Count -eq 1 -and
                    (@(Get-Content -LiteralPath $logs[0]) -like '*Waiting 15 s*')
            }
            $time = Measure-Command { $shell.Stop() }
        } finally {
            $shell.Dispose()
        }
        $time.TotalSeconds | Should -BeLessThan 5
        $output.Count | Should -Be 0
        $state = Get-OnlyState
        $state.Status | Should -BeExactly 'stopped'
        $state.Attempts | Should -Be 1
        (Get-LogMessages $state.HaulLog)[-1] | Should -BeExactly 'Final status: stopped. The download was stopped.'
        [IO.Directory]::GetFiles($stateDir).Count | Should -Be 1
    }
}
