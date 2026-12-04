#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeDiscovery {
    Import-Module (Join-Path $PSScriptRoot 'support\TestServer.psm1') -Force
    $noAria2 = -not (Get-Command aria2c -CommandType Application -ErrorAction Ignore)
    $noServer = $noAria2 -or -not (Find-TestPython)
    if ($noServer) {
        Write-Warning 'Skipping download integration tests: they need aria2c and Python 3.'
    }
}

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..\src\Haul\Haul.psd1') -Force
    Import-Module (Join-Path $PSScriptRoot 'support\TestServer.psm1') -Force

    # A new, empty folder with spaces, brackets, an apostrophe and non-English letters in its name.
    function New-Folder {
        $path = Join-Path $TestDrive "it's [1] zażółć $([guid]::NewGuid().ToString('N'))"
        (New-Item -ItemType Directory -Path $path).FullName
    }

    function New-TextFile([string]$Path, [string]$Text = 'x') {
        [IO.File]::WriteAllText($Path, $Text)
        $Path
    }
}

Describe 'Test-HaulHtml' {
    BeforeAll {
        function Test-Bytes([byte[]]$Bytes) {
            $path = Join-Path (New-Folder) 'file.bin'
            [IO.File]::WriteAllBytes($path, $Bytes)
            Test-HaulHtml $path
        }

        function Get-Bytes([string]$Text, [Text.Encoding]$Encoding = [Text.UTF8Encoding]::new($false)) {
            [byte[]]($Encoding.GetPreamble() + $Encoding.GetBytes($Text))
        }
    }

    It 'is true for <Name>' -ForEach @(
        @{ Name = 'a doctype'; Text = '<!DOCTYPE html><html></html>' }
        @{ Name = 'an html tag'; Text = '<html lang="en">' }
        @{ Name = 'uppercase tags'; Text = '<HTML><HEAD>' }
        @{ Name = 'mixed case'; Text = '<!DocType HTML>' }
        @{ Name = 'leading whitespace'; Text = " `r`n`t  <!doctype html>" }
        @{ Name = 'more than 1024 bytes of leading whitespace'; Text = "$("`n" * 5000)<html>" }
    ) {
        Test-Bytes (Get-Bytes $Text) | Should -BeTrue
    }

    It 'is true after a byte order mark: <_>' -ForEach 'utf-8', 'utf-16', 'utf-16BE' {
        $encoding = [Text.Encoding]::GetEncoding($_)
        $encoding.GetPreamble().Length | Should -BeGreaterThan 0
        Test-Bytes (Get-Bytes "`r`n<!doctype html>" $encoding) | Should -BeTrue
    }

    It 'is false for <Name>' -ForEach @(
        @{ Name = 'text that mentions html later'; Text = 'Read this: <html>' }
        @{ Name = 'XML'; Text = '<?xml version="1.0"?><html>' }
        @{ Name = 'another doctype'; Text = '<!DOCTYPE svg>' }
        @{ Name = 'only whitespace'; Text = "  `r`n " }
        @{ Name = 'a cut-off tag'; Text = '<htm' }
    ) {
        Test-Bytes (Get-Bytes $Text) | Should -BeFalse
    }

    It 'is false for an empty file' {
        Test-Bytes ([byte[]]@()) | Should -BeFalse
    }

    It 'is false for a binary file' {
        Test-Bytes ([byte[]](0x50, 0x4B, 3, 4, 0, 0, 0xFF, 0xFE) + [byte[]]::new(2000)) | Should -BeFalse
    }
}

Describe 'Resolve-HaulConflict' {
    BeforeEach {
        $folder = New-Folder
        $target = Join-Path $folder 'name.ext'
        # So that no test can put a file in the real Recycle Bin by accident.
        Mock -ModuleName Haul Remove-HaulFileToRecycleBin { [IO.File]::Delete($Path) }
    }

    It "returns a free target unchanged and doesn't ask" {
        Resolve-HaulConflict -Path $target -ChoiceProvider { throw 'asked' } | Should -BeExactly $target
    }

    It 'gives <Name> (2) and then (3) when keeping both' -ForEach @(
        @{ Name = 'name.ext'; Second = 'name (2).ext'; Third = 'name (3).ext' }
        @{ Name = 'archive.tar.gz'; Second = 'archive.tar (2).gz'; Third = 'archive.tar (3).gz' }
        @{ Name = 'README'; Second = 'README (2)'; Third = 'README (3)' }
        @{ Name = '.profile'; Second = '.profile (2)'; Third = '.profile (3)' }
    ) {
        $path = New-TextFile (Join-Path $folder $Name) 'old'
        $free = Resolve-HaulConflict -Path $path -ChoiceProvider { 'K' }
        $free | Should -BeExactly (Join-Path $folder $Second)
        $null = New-TextFile $free
        Resolve-HaulConflict -Path $path -ChoiceProvider { 'K' } |
            Should -BeExactly (Join-Path $folder $Third)
        [IO.File]::ReadAllText($path) | Should -BeExactly 'old'
        Should -Invoke -ModuleName Haul Remove-HaulFileToRecycleBin -Times 0 -Exactly
    }

    It "doesn't offer a name that a folder has" {
        $null = New-TextFile $target
        $null = New-Item -ItemType Directory -Path (Join-Path $folder 'name (2).ext')
        Resolve-HaulConflict -Path $target -ChoiceProvider { 'k' } |
            Should -BeExactly (Join-Path $folder 'name (3).ext')
    }

    It 'gives the provider the file name' {
        $null = New-TextFile $target
        $seen = @{}
        $null = Resolve-HaulConflict -Path $target -ChoiceProvider { param($name) $seen.Name = $name; 'S' }
        $seen.Name | Should -BeExactly 'name.ext'
    }

    It 'sends the old file to the Recycle Bin and returns the target for R' {
        $null = New-TextFile $target
        Resolve-HaulConflict -Path $target -ChoiceProvider { 'R' } | Should -BeExactly $target
        Should -Invoke -ModuleName Haul Remove-HaulFileToRecycleBin -Times 1 -Exactly `
            -ParameterFilter { $Path -ceq $target }
    }

    It 'never replaces a folder' {
        $null = New-Item -ItemType Directory -Path $target
        { Resolve-HaulConflict -Path $target -ChoiceProvider { 'R' } } | Should -Throw '*is a folder*'
        Should -Invoke -ModuleName Haul Remove-HaulFileToRecycleBin -Times 0 -Exactly
    }

    It 'returns nothing and keeps the old file for S' {
        $null = New-TextFile $target 'old'
        Resolve-HaulConflict -Path $target -ChoiceProvider { 'S' } | Should -BeNullOrEmpty
        [IO.File]::ReadAllText($target) | Should -BeExactly 'old'
        Should -Invoke -ModuleName Haul Remove-HaulFileToRecycleBin -Times 0 -Exactly
    }

    It 'refuses any other answer' {
        $null = New-TextFile $target
        { Resolve-HaulConflict -Path $target -ChoiceProvider { 'X' } } | Should -Throw '*must be K, R or S*'
        Should -Invoke -ModuleName Haul Remove-HaulFileToRecycleBin -Times 0 -Exactly
    }
}

Describe 'Remove-HaulFileToRecycleBin' {
    BeforeAll {
        # The real function, on throwaway files only.
        function Invoke-Recycle([string]$File) {
            InModuleScope Haul -Parameters @{ File = $File } { Remove-HaulFileToRecycleBin $File }
        }

        # Checks that exactly one item with this name is in the Recycle Bin, then removes only it.
        function Assert-InRecycleBin([string]$Name) {
            # 10 is the Recycle Bin. Explorer settings decide whether a name shows its extension.
            $items = @((New-Object -ComObject Shell.Application).Namespace(10).Items() |
                    Where-Object { $_.Name -like "$Name*" })
            try {
                $items.Count | Should -Be 1
            } finally {
                # Its data ($R...) and its record ($I...).
                foreach ($item in $items) {
                    $record = Join-Path (Split-Path $item.Path) ((Split-Path $item.Path -Leaf) -replace '^\$R', '$I')
                    Remove-Item -LiteralPath $item.Path, $record -Force
                }
            }
        }

        function Get-Names([string]$Folder) { @([IO.Directory]::GetFiles($Folder) | Split-Path -Leaf) }
    }
    BeforeEach {
        $folder = New-Folder
        $name = "haul-test-$([guid]::NewGuid().ToString('N'))"
        $path = Join-Path $folder "$name.txt"
    }

    It 'really puts a file in the Recycle Bin, and leaves nothing behind' {
        $null = New-TextFile $path
        Invoke-Recycle $path
        Get-Names $folder | Should -BeNullOrEmpty
        Assert-InRecycleBin $name
    }

    It 'recycles a read-only file' {
        $null = New-TextFile $path
        [IO.File]::SetAttributes($path, 'ReadOnly')
        Invoke-Recycle $path
        Get-Names $folder | Should -BeNullOrEmpty
        Assert-InRecycleBin $name
    }

    It 'recycles a file whose path is longer than 260 characters' {
        $deep = $folder
        foreach ($level in 1..6) { $deep = [IO.Path]::Combine($deep, 'd' * 40) }
        $null = [IO.Directory]::CreateDirectory($deep)
        $long = New-TextFile ([IO.Path]::Combine($deep, "$name.txt"))
        $long.Length | Should -BeGreaterThan 260
        Invoke-Recycle $long
        Get-Names $deep | Should -BeNullOrEmpty
        Assert-InRecycleBin $name
    }

    It 'keeps a file on a drive without a Recycle Bin, such as a subst drive' {
        $null = New-TextFile $path 'old'
        [IO.File]::SetAttributes($path, 'ReadOnly')
        $letter = [char[]](90..68) | Where-Object { -not (Test-Path "${_}:\") } | Select-Object -First 1
        $null = subst "${letter}:" $folder
        $LASTEXITCODE | Should -Be 0
        try {
            { Invoke-Recycle "${letter}:\$name.txt" } | Should -Throw "*can't put*Recycle Bin, so it was kept*"
        } finally {
            $null = subst "${letter}:" /d
        }
        [IO.File]::ReadAllText($path) | Should -BeExactly 'old'
        [IO.File]::GetAttributes($path).HasFlag([IO.FileAttributes]::ReadOnly) | Should -BeTrue
        Get-Names $folder | Should -BeExactly "$name.txt"
        [IO.File]::SetAttributes($path, 'Normal')
    }

    It 'keeps a file that is too large for the Recycle Bin' {
        # Larger than the whole drive, so no Recycle Bin on it can take the file. It is sparse:
        # apart from the first bytes, it uses no disk space.
        $null = New-TextFile $path 'old'
        $null = fsutil sparse setflag $path
        $LASTEXITCODE | Should -Be 0
        $size = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($path)).TotalSize + 1GB
        $stream = [IO.File]::OpenWrite($path)
        try { $stream.SetLength($size) } finally { $stream.Dispose() }

        try {
            { Invoke-Recycle $path } | Should -Throw "*can't put*Recycle Bin, so it was kept*"
            Get-Names $folder | Should -BeExactly "$name.txt"
            [IO.FileInfo]::new($path).Length | Should -Be $size
            $reader = [IO.File]::OpenRead($path)
            try {
                $start = [byte[]]::new(3)
                $reader.ReadExactly($start, 0, 3)
            } finally {
                $reader.Dispose()
            }
            [Text.Encoding]::UTF8.GetString($start) | Should -BeExactly 'old'
        } finally {
            if (Test-Path -LiteralPath $path) { [IO.File]::Delete($path) }
        }
    }

    It 'keeps a file that another program has open' {
        $null = New-TextFile $path 'old'
        $handle = [IO.File]::Open($path, 'Open', 'Read', 'None')
        try {
            { Invoke-Recycle $path } | Should -Throw "*Couldn't put*open in another program*"
        } finally {
            $handle.Dispose()
        }
        [IO.File]::ReadAllText($path) | Should -BeExactly 'old'
        Get-Names $folder | Should -BeExactly "$name.txt"
    }

    It "doesn't touch a file that can't get a second name" {
        $null = New-TextFile $path 'old'
        # 1 is what Windows answers where the file system has no hard links.
        Mock -ModuleName Haul New-HaulHardLink { 1 }
        { Invoke-Recycle $path } | Should -Throw '*left as it is*hard links*'
        [IO.File]::ReadAllText($path) | Should -BeExactly 'old'
        Get-Names $folder | Should -BeExactly "$name.txt"
    }
}

Describe 'Move-HaulFile' {
    BeforeEach {
        $folder = New-Folder
        $partial = (New-Item -ItemType Directory -Path (Join-Path $folder '.haul\id [1]')).FullName
        $source = New-TextFile (Join-Path $partial 'name.ext') 'new'
        $target = Join-Path $folder 'name.ext'
    }

    It 'moves the file and removes the empty partial folder' {
        Move-HaulFile -Source $source -Target $target
        [IO.File]::ReadAllText($target) | Should -BeExactly 'new'
        Test-Path -LiteralPath $partial | Should -BeFalse
    }

    It 'removes the .haul folder only when nothing else is in it' {
        $root = Split-Path $partial
        $other = (New-Item -ItemType Directory -Path (Join-Path $root 'other item')).FullName
        Move-HaulFile -Source $source -Target $target
        Test-Path -LiteralPath $other | Should -BeTrue

        $null = New-Item -ItemType Directory -Path $partial
        $null = New-TextFile $source 'newer'
        [IO.Directory]::Delete($other)
        Move-HaulFile -Source $source -Target (Join-Path $folder 'second.ext')
        Test-Path -LiteralPath $root | Should -BeFalse
        Test-Path -LiteralPath $folder | Should -BeTrue
    }

    It 'never removes a parent folder with another name' {
        $parent = (New-Item -ItemType Directory -Path (Join-Path $folder 'mine')).FullName
        $null = New-Item -ItemType Directory -Path (Join-Path $parent 'part')
        $file = New-TextFile (Join-Path $parent 'part' 'a.ext') 'x'
        Move-HaulFile -Source $file -Target $target
        Test-Path -LiteralPath $parent | Should -BeTrue
    }

    It 'creates the destination folder' {
        $deep = Join-Path $folder 'new\deeper [x]\name.ext'
        Move-HaulFile -Source $source -Target $deep
        [IO.File]::ReadAllText($deep) | Should -BeExactly 'new'
    }

    It "removes the finished file's own control file" {
        $null = New-TextFile "$source.aria2"
        Move-HaulFile -Source $source -Target $target
        Test-Path -LiteralPath $partial | Should -BeFalse
    }

    It 'keeps the partial folder when it holds <_>' -ForEach 'other.aria2', 'other.bin' {
        $other = New-TextFile (Join-Path $partial $_)
        $null = New-TextFile "$source.aria2"
        Move-HaulFile -Source $source -Target $target
        Test-Path -LiteralPath $other | Should -BeTrue
        Test-Path -LiteralPath "$source.aria2" | Should -BeTrue
    }

    It 'never overwrites a file' {
        $null = New-TextFile $target 'old'
        { Move-HaulFile -Source $source -Target $target } | Should -Throw
        [IO.File]::ReadAllText($target) | Should -BeExactly 'old'
        [IO.File]::ReadAllText($source) | Should -BeExactly 'new'
    }

    It "doesn't move the file into a folder that has the target's name" {
        $null = New-Item -ItemType Directory -Path $target
        { Move-HaulFile -Source $source -Target $target } | Should -Throw
        Test-Path -LiteralPath $source | Should -BeTrue
        Get-ChildItem -LiteralPath $target | Should -BeNullOrEmpty
    }
}

Describe 'Use-HaulKeepAwake' {
    It 'loads the Windows function, which accepts the request' {
        InModuleScope Haul {
            # ES_CONTINUOUS alone: it clears this thread's requests, so it changes nothing here.
            Set-HaulExecutionState 0x80000000u | Should -Not -Be 0
        }
        'Haul.Power' -as [type] | Should -Not -BeNullOrEmpty
    }

    Context 'with the Windows call replaced' {
        BeforeEach {
            $calls = [Collections.Generic.List[uint32]]::new()
            Mock -ModuleName Haul Set-HaulExecutionState { $calls.Add($Flags); 1 }
        }

        It "asks to stay awake, runs the block, resets, and returns only the block's output" {
            $result = @(Use-HaulKeepAwake { "calls before: $($calls.Count)" })
            $result | Should -BeExactly 'calls before: 1'
            $calls | Should -Be 2147483649, 2147483648
        }

        It 'resets even when the block throws' {
            { Use-HaulKeepAwake { throw 'boom' } } | Should -Throw 'boom'
            $calls | Should -Be 2147483649, 2147483648
        }

        It 'warns and still runs the block when Windows refuses' {
            Mock -ModuleName Haul Set-HaulExecutionState { 0 }
            $result = Use-HaulKeepAwake { 'ran' } 3>&1
            $result[-1] | Should -BeExactly 'ran'
            "$($result[0])" | Should -BeLike '*may go to sleep*'
        }
    }
}

Describe 'Invoke-HaulSound' {
    BeforeEach {
        Mock -ModuleName Haul Start-HaulSystemSound { }
        Mock -ModuleName Haul Get-HaulConfig { [pscustomobject]@{ sound = $true } }
    }

    It 'plays <Sound> when success is <Success>' -ForEach @(
        @{ Success = $true; Sound = 'Asterisk' }
        @{ Success = $false; Sound = 'Hand' }
    ) {
        Invoke-HaulSound -Success:$Success
        Should -Invoke -ModuleName Haul Start-HaulSystemSound -Times 1 -Exactly `
            -ParameterFilter { $Name -ceq $Sound }
    }

    It 'plays nothing when sound is off in the config' {
        Mock -ModuleName Haul Get-HaulConfig { [pscustomobject]@{ sound = $false } }
        Invoke-HaulSound -Success $true
        Should -Invoke -ModuleName Haul Start-HaulSystemSound -Times 0 -Exactly
    }

    It 'never throws: <_> fails' -ForEach 'Start-HaulSystemSound', 'Get-HaulConfig' {
        Mock -ModuleName Haul $_ { throw 'no sound' }
        { Invoke-HaulSound -Success $true } | Should -Not -Throw
    }
}

Describe 'Downloading from start to finish' -Skip:$noServer {
    BeforeAll {
        $savedAppData = $env:APPDATA
        $savedLocalAppData = $env:LOCALAPPDATA
        $root = Join-Path $TestDrive 'served'
        $null = New-Item -ItemType Directory $root
        $hash = New-TestFile -Path (Join-Path $root 'file.bin') -SizeMB 1
        $server = Start-TestServer -Root $root

        function Get-Sha([string]$File) { (Get-FileHash -LiteralPath $File -Algorithm SHA256).Hash }
    }
    BeforeEach {
        $profileDir = New-Folder
        $env:APPDATA = Join-Path $profileDir 'Roaming'
        $env:LOCALAPPDATA = Join-Path $profileDir 'Local'
        $destination = Join-Path (New-Folder) 'not created yet'
        $config = [pscustomobject]@{
            downloadDir = $destination; connections = 1; disableIpv6 = $false; userAgent = $null
        }

        function Invoke-TestItem([string]$Path, [hashtable]$Bound = @{}, [hashtable]$Extra = @{}) {
            $options = New-HaulOptions -Config $config -Bound $Bound
            Invoke-HaulItem -Options $options -Url ($server.BaseUrl + $Path) @Extra
        }
    }
    AfterEach {
        $env:APPDATA = $savedAppData
        $env:LOCALAPPDATA = $savedLocalAppData
    }
    AfterAll {
        if (Get-Variable server -ErrorAction Ignore) { Stop-TestServer $server }
    }

    Context 'Invoke-HaulItem' {
        It 'saves the file under its server name and removes the partial folder' {
            $result = @(Invoke-TestItem "/file.bin?cd=$([uri]::EscapeDataString('zażółć.bin'))")
            $result.Count | Should -Be 1
            $result[0].Status | Should -BeExactly 'done'
            $result[0].File | Should -BeExactly (Join-Path $destination 'zażółć.bin')
            $result[0].Message | Should -BeLike 'Saved to *'
            $result[0].ItemId | Should -MatchExactly '^\d{8}-\d{6}-[a-z0-9]{4}$'
            Get-Sha $result[0].File | Should -BeExactly $hash
            Test-Path -LiteralPath (Join-Path $destination '.haul') | Should -BeFalse
            $log = Join-Path (Get-HaulPaths).LogDir "$($result[0].ItemId).log"
            # Not "Should -Exist": it reads the brackets in the folder name as a wildcard.
            Test-Path -LiteralPath $log | Should -BeTrue
        }

        It 'takes a relative destination from the current PowerShell folder' {
            $here = New-Folder
            Push-Location -LiteralPath $here
            try {
                $result = Invoke-TestItem '/file.bin' @{ Out = '.\sub' }
            } finally {
                Pop-Location
            }
            $result.File | Should -BeExactly (Join-Path $here 'sub\file.bin')
            Get-Sha $result.File | Should -BeExactly $hash
        }

        It 'fails for an HTML result, with a hint, and leaves it out of the destination' {
            $result = Invoke-TestItem '/file.bin?html=1'
            $result.Status | Should -BeExactly 'failed'
            $result.File | Should -BeNullOrEmpty
            $result.Message | Should -BeLike '*HTML page*expired*referer or cookie*'
            Test-Path -LiteralPath (Join-Path $destination 'file.bin') | Should -BeFalse
            $partial = Join-Path $destination ".haul\$($result.ItemId)\file.bin"
            Test-Path -LiteralPath $partial | Should -BeTrue
        }

        It 'saves an HTML result with --allow-html' {
            $result = Invoke-TestItem '/file.bin?html=1' @{ AllowHtml = $true }
            $result.Status | Should -BeExactly 'done'
            Get-Content -LiteralPath $result.File -Raw | Should -BeLike '<!DOCTYPE html>*'
        }

        It 'keeps both files after a conflict when the answer is K' {
            $null = New-Item -ItemType Directory -Path $destination
            $old = New-TextFile (Join-Path $destination 'file.bin') 'old'
            $result = Invoke-TestItem '/file.bin' -Extra @{ ChoiceProvider = { 'K' } }
            $result.Status | Should -BeExactly 'done'
            $result.File | Should -BeExactly (Join-Path $destination 'file (2).bin')
            Get-Sha $result.File | Should -BeExactly $hash
            [IO.File]::ReadAllText($old) | Should -BeExactly 'old'
        }

        It "keeps both the old file and the download when R can't recycle" {
            Mock -ModuleName Haul Remove-HaulFileToRecycleBin { throw "Windows can't recycle it." }
            $null = New-Item -ItemType Directory -Path $destination
            $old = New-TextFile (Join-Path $destination 'file.bin') 'old'
            $result = Invoke-TestItem '/file.bin' -Extra @{ ChoiceProvider = { 'R' } }
            $result.Status | Should -BeExactly 'conflict'
            $result.File | Should -BeExactly (Join-Path $destination ".haul\$($result.ItemId)\file.bin")
            Get-Sha $result.File | Should -BeExactly $hash
            $result.Message | Should -BeLike "Windows can't recycle it. The download is in *"
            [IO.File]::ReadAllText($old) | Should -BeExactly 'old'
        }

        It 'leaves the download in the partial folder when the answer is S' {
            $null = New-Item -ItemType Directory -Path $destination
            $old = New-TextFile (Join-Path $destination 'file.bin') 'old'
            $result = Invoke-TestItem '/file.bin' -Extra @{ ChoiceProvider = { 'S' } }
            $result.Status | Should -BeExactly 'conflict'
            $result.File | Should -BeExactly (Join-Path $destination ".haul\$($result.ItemId)\file.bin")
            Get-Sha $result.File | Should -BeExactly $hash
            $result.Message | Should -BeLike "*$([WildcardPattern]::Escape($result.File))*"
            [IO.File]::ReadAllText($old) | Should -BeExactly 'old'
        }

        It "fails with aria2's message for a missing file" {
            $result = Invoke-TestItem '/missing.bin'
            $result.Status | Should -BeExactly 'failed'
            $result.Message | Should -BeLike '*not found*'
            $result.Message | Should -Not -BeLike '*127.0.0.1*'
        }

        It 'returns a failed result, not an exception, when something goes wrong' {
            Mock -ModuleName Haul Find-Aria2 { throw 'aria2 not found.' }
            $result = Invoke-TestItem '/file.bin'
            $result.Status | Should -BeExactly 'failed'
            $result.Message | Should -BeExactly 'aria2 not found.'
        }
    }

    Context 'Invoke-Haul' {
        BeforeEach {
            Mock -ModuleName Haul Invoke-HaulSound { }
            Mock -ModuleName Haul Set-HaulExecutionState { 1 }
            $null = New-Item -ItemType Directory (Join-Path $env:APPDATA 'Haul')
            @{ downloadDir = $destination; connections = 1; disableIpv6 = $false } | ConvertTo-Json |
                Set-Content -LiteralPath (Join-Path $env:APPDATA 'Haul\config.json')
        }

        It 'downloads into the configured folder, then plays the success sound' {
            $output = Invoke-Haul "$($server.BaseUrl)/file.bin?cd=$([uri]::EscapeDataString('zażółć.bin'))"
            $file = Join-Path $destination 'zażółć.bin'
            $output -join "`n" | Should -Match 'zażółć\.bin\s+done\s+1048576'
            Get-Sha $file | Should -BeExactly $hash
            Should -Invoke -ModuleName Haul Invoke-HaulSound -Times 1 -Exactly -ParameterFilter { $Success }
            Should -Invoke -ModuleName Haul Set-HaulExecutionState -Times 2 -Exactly
        }

        It 'prints the failure with both log paths and plays the failure sound' {
            $output = @(Invoke-Haul "$($server.BaseUrl)/file.bin?html=1")
            $output -join "`n" | Should -Match 'file\.bin\s+failed\s+.*\(expired\?\).*HTML page'
            $logDir = (Get-HaulPaths).LogDir
            foreach ($pattern in '^\s+\[1\] aria2 log:\s+(.+\.log)$', '^\s+\[1\] Haul log:\s+(.+\.haul\.log)$') {
                $lines = @($output -match $pattern)
                $lines.Count | Should -Be 1
                $path = $lines[0] -replace $pattern, '$1'
                [IO.Path]::GetDirectoryName($path) | Should -BeExactly $logDir
                Test-Path -LiteralPath $path | Should -BeTrue
            }
            Should -Invoke -ModuleName Haul Invoke-HaulSound -Times 1 -Exactly `
                -ParameterFilter { -not $Success }
        }

        It 'says the download was stopped and plays the failure sound' {
            Mock -ModuleName Haul Invoke-Aria2Download {
                [pscustomobject]@{ ExitCode = 7; Category = 'stopped'; Message = 'x'; File = $null }
            }
            $output = Invoke-Haul "$($server.BaseUrl)/file.bin"
            $output -join "`n" | Should -Match 'file\.bin\s+stopped\s+.*The download was stopped\.'
            Should -Invoke -ModuleName Haul Invoke-HaulSound -Times 1 -Exactly `
                -ParameterFilter { -not $Success }
        }
    }
}
