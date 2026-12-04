#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeDiscovery {
    Import-Module (Join-Path $PSScriptRoot 'support/TestServer.psm1') -Force
    $noServer = -not (Get-Command aria2c -CommandType Application -ErrorAction Ignore) -or -not (Find-TestPython)
}

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../src/Haul/Haul.psd1') -Force

    function New-TestItem {
        param([string]$Url = 'https://example.com/data.bin', [string]$Status = 'stopped')
        $options = New-HaulOptions -Config (Get-HaulConfig) -Bound @{
            Out = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            Connections = 1
        }
        $item = New-HaulItemState -Options $options -Url $Url
        $item.Status = $Status
        $item.Attempts = 3
        Save-HaulItemState $item
        $item
    }

    function Invoke-TestUnfinishedMenu {
        param([string[]]$Keys, [string[]]$Lines = @())

        $inputProvider = [pscustomobject]@{
            Keys = [Collections.Generic.Queue[string]]::new($Keys)
            Lines = [Collections.Generic.Queue[string]]::new($Lines)
        }
        $inputProvider | Add-Member ScriptMethod ReadKey {
            $key = $this.Keys.Dequeue()
            [pscustomobject]@{ Key = $key; KeyChar = $key }
        }
        $inputProvider | Add-Member ScriptMethod ReadLine { $this.Lines.Dequeue() }
        InModuleScope Haul -Parameters @{ InputProvider = $inputProvider } {
            Show-HaulMenu -Options (New-HaulOptions -Config (Get-HaulConfig)) -InputProvider $InputProvider 6>&1 |
                ForEach-Object { [string]$_ }
        }
    }
}

Describe 'Unfinished downloads' {
    BeforeEach {
        $savedAppData = $env:APPDATA
        $savedLocalAppData = $env:LOCALAPPDATA
        $data = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $env:APPDATA = Join-Path $data 'Roaming'
        $env:LOCALAPPDATA = Join-Path $data 'Local'
        Mock -ModuleName Haul Invoke-HaulSound {}
        Mock -ModuleName Haul Get-Clipboard { 'https://example.com/clipboard.bin' }
    }

    AfterEach {
        $env:APPDATA = $savedAppData
        $env:LOCALAPPDATA = $savedLocalAppData
    }

    Context 'Menu' {
        It 'puts the number of an audio item before its name' {
            $item = New-TestItem -Url 'https://example.com/chapter'
            $item.Number = '03'
            Save-HaulItemState $item

            $screen = (Invoke-TestUnfinishedMenu -Keys S,Q) -join "`n"
            $screen | Should -Match '1\s+stopped\s+03 - chapter'
        }

        It 'lists items oldest first and reads the clipboard after Skip' {
            $newer = New-TestItem -Url 'https://example.com/new.bin?token=test' -Status failed
            $newer.LastCategory = 'expired?'
            Save-HaulItemState $newer
            $older = New-TestItem -Url 'https://example.com/old.bin'
            $older.Created = $newer.Created.AddDays(-1)
            Save-HaulItemState $older

            $screen = (Invoke-TestUnfinishedMenu -Keys S,Q) -join "`n"
            $screen | Should -Match '(?s)Unfinished downloads:.*1\s+stopped\s+old.bin.*2\s+failed\s+new.bin.*link may have expired.*Links \(from clipboard\)'
            $screen | Should -Not -Match 'token=test'
            Get-HaulItemState $older.Id | Should -Not -BeNullOrEmpty
        }

        It 'resumes a conflict without aria2 and can skip the clipboard' {
            Mock -ModuleName Haul Invoke-Aria2Download { throw 'Unexpected aria2 call' }
            $item = New-TestItem -Status conflict
            $null = [IO.Directory]::CreateDirectory($item.PartialDir)
            $item.File = Join-Path $item.PartialDir 'data.bin'
            [IO.File]::WriteAllText($item.File, 'finished')
            Save-HaulItemState $item

            Invoke-TestUnfinishedMenu -Keys R -Lines n | Should -Contain 'done: 1, failed: 0, conflict: 0, stopped: 0'
            [IO.File]::ReadAllText((Join-Path $item.Destination 'data.bin')) | Should -BeExactly finished
            Should -Invoke -ModuleName Haul Invoke-Aria2Download -Times 0
            Should -Invoke -ModuleName Haul Get-Clipboard -Times 0
        }

        It 'asks before discarding and keeps the logs' {
            $item = New-TestItem
            $null = [IO.Directory]::CreateDirectory($item.PartialDir)
            [IO.File]::WriteAllText((Join-Path $item.PartialDir 'data.bin'), 'partial')
            [IO.File]::WriteAllText($item.Aria2Log, 'aria2')
            [IO.File]::WriteAllText($item.HaulLog, 'haul')

            Invoke-TestUnfinishedMenu -Keys D,S,Q -Lines 1,N | Should -Contain 'Delete partial data? [y/N]'
            Test-Path -LiteralPath $item.PartialDir | Should -BeTrue
            Get-HaulItemState $item.Id | Should -Not -BeNullOrEmpty

            $null = Invoke-TestUnfinishedMenu -Keys 1,D,Q -Lines y
            Test-Path -LiteralPath $item.PartialDir | Should -BeFalse
            Test-Path -LiteralPath (Split-Path $item.PartialDir) | Should -BeFalse
            Get-HaulItemState $item.Id | Should -BeNullOrEmpty
            Test-Path -LiteralPath $item.Aria2Log | Should -BeTrue
            Test-Path -LiteralPath $item.HaulLog | Should -BeTrue
        }

        It 'restarts a missing partial folder with saved options and a fresh attempt count' {
            $item = New-TestItem
            Mock -ModuleName Haul Invoke-Aria2Download {
                if (-not [IO.Directory]::Exists($PartialDir)) { throw 'Partial directory was not recreated.' }
                if ((Get-HaulItemState $item.Id).Attempts -ne 1) { throw 'Attempt counter was not reset.' }
                @{ Category = 'fatal'; ExitCode = 3; Message = 'Test failure.' }
            }

            Invoke-HaulItem -ExistingItem $item -WarningVariable warnings -WarningAction SilentlyContinue |
                Select-Object -ExpandProperty Message | Should -BeExactly 'Test failure.'
            $warnings | Should -Match 'partial folder is missing'
            Should -Invoke -ModuleName Haul Invoke-Aria2Download -Times 1 -ParameterFilter {
                $Url -eq $item.Url -and $PartialDir -eq $item.PartialDir -and $Options.Connections -eq 1
            }
        }

        It 'discards the saved state if the partial directory has already been removed' {
            $item = New-TestItem

            $null = Invoke-TestUnfinishedMenu -Keys 1,D,Q -Lines y
            Get-HaulItemState $item.Id | Should -BeNullOrEmpty
        }
    }

    Context 'With aria2' -Skip:$noServer {
        BeforeAll {
            Import-Module (Join-Path $PSScriptRoot 'support/TestServer.psm1') -Force
            $root = (New-Item -ItemType Directory (Join-Path $TestDrive 'served')).FullName
            $original = Join-Path $root 'original.bin'
            $originalHash = New-TestFile -Path $original -SizeMB 8
            Copy-Item -LiteralPath $original -Destination (Join-Path $root 'renamed.bin')
            $null = New-TestFile -Path (Join-Path $root 'different.bin') -SizeMB 4
            $serverLog = Join-Path $TestDrive 'requests.log'
            $server = Start-TestServer -Root $root -LogFile $serverLog

            function New-StoppedDownload {
                $item = New-TestItem -Url "$($server.BaseUrl)/original.bin"
                $null = [IO.Directory]::CreateDirectory($item.PartialDir)
                $info = [Diagnostics.ProcessStartInfo]::new((Find-Aria2))
                $info.UseShellExecute = $false
                $info.RedirectStandardOutput = $true
                $info.ArgumentList.Add('--auto-save-interval=1')
                foreach ($argument in Get-Aria2Arguments -Options $item.Options -Url "$($item.Url)?rate=1000000" `
                        -PartialDir $item.PartialDir -LogFile $item.Aria2Log) {
                    $info.ArgumentList.Add($argument)
                }
                $process = [Diagnostics.Process]::Start($info)
                $file = Join-Path $item.PartialDir 'original.bin'
                try {
                    $null = $process.StandardOutput.ReadToEndAsync()
                    $clock = [Diagnostics.Stopwatch]::StartNew()
                    while (-not [IO.File]::Exists("$file.aria2") -or [IO.FileInfo]::new($file).Length -lt 2MB) {
                        if ($process.HasExited -or $clock.Elapsed.TotalSeconds -gt 15) {
                            throw 'aria2 did not save partial progress.'
                        }
                        Start-Sleep -Milliseconds 100
                    }
                } finally {
                    if (-not $process.HasExited) { $process.Kill($true) }
                    $process.WaitForExit()
                    $process.Dispose()
                }
                $item
            }
        }

        AfterAll {
            if (Get-Variable server -ErrorAction Ignore) { Stop-TestServer $server }
        }

        It 'continues a stopped download with <Action>' -ForEach @(
            @{ Action = 'the original link'; Replacement = $false }
            @{ Action = 'a fresh link with a different filename'; Replacement = $true }
        ) {
            $item = New-StoppedDownload
            $before = @(Get-Content -LiteralPath $serverLog).Count
            if ($Replacement) {
                $screen = Invoke-TestUnfinishedMenu -Keys 1,N,Q -Lines " $($server.BaseUrl)/renamed.bin "
            } else {
                $screen = Invoke-TestUnfinishedMenu -Keys 1,R,Q
            }
            $screen | Should -Contain 'done: 1, failed: 0, conflict: 0, stopped: 0'
            (Get-FileHash -LiteralPath (Join-Path $item.Destination 'original.bin')).Hash | Should -BeExactly $originalHash
            (Get-Content -LiteralPath $serverLog | Select-Object -Skip $before) -join "`n" |
                Should -Match '206 bytes=[1-9][0-9]*-'
        }

        It 'refuses a different-size file and preserves the partial data and control file' {
            $item = New-StoppedDownload
            $file = Join-Path $item.PartialDir 'original.bin'
            $hash = (Get-FileHash -LiteralPath $file).Hash
            $controlHash = (Get-FileHash -LiteralPath "$file.aria2").Hash
            $url = "$($server.BaseUrl)/different.bin"
            $screen = Invoke-TestUnfinishedMenu -Keys 1,N,S,Q -Lines $url
            $screen -join "`n" | Should -Match 'The new link points to a different file \(size differs\)\. The partial download was kept\.'
            (Get-FileHash -LiteralPath $file).Hash | Should -BeExactly $hash
            (Get-FileHash -LiteralPath "$file.aria2").Hash | Should -BeExactly $controlHash
            $saved = Get-HaulItemState $item.Id
            $saved.Url | Should -BeExactly $url
            $saved.Attempts | Should -Be 1
        }
    }
}
