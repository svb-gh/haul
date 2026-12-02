#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeDiscovery {
    Import-Module (Join-Path $PSScriptRoot '..\src\Haul\Haul.psd1') -Force
    Import-Module (Join-Path $PSScriptRoot 'support\TestServer.psm1') -Force
    $noExtractor = -not (InModuleScope Haul { try { Find-HaulExtractor } catch {} })
    if ($noExtractor) { Write-Warning 'Skipping archive integration tests because neither 7z nor NanaZipC can run.' }
    $noServer = -not (Get-Command aria2c -CommandType Application -ErrorAction Ignore) -or -not (Find-TestPython)
}

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..\src\Haul\Haul.psd1') -Force
    Import-Module (Join-Path $PSScriptRoot 'support\TestServer.psm1') -Force
}

Describe 'Expand-HaulArchive without an extractor' {
    It 'silently skips other files and reports split archives' {
        Mock -ModuleName Haul Find-HaulExtractor { throw 'Unexpected extractor lookup.' }
        Expand-HaulArchive -Archive 'file.txt' -To $TestDrive | Should -BeNullOrEmpty
        foreach ($name in 'file.7z.001', 'file.part01.RAR') {
            $result = Expand-HaulArchive -Archive $name -To $TestDrive
            $result.Status | Should -Be 'extract-skipped'
            $result.Message | Should -BeExactly 'split archive: not supported'
        }
        Should -Invoke -ModuleName Haul Find-HaulExtractor -Exactly -Times 0
    }

    It 'reports a configured extractor that cannot be found' {
        Mock -ModuleName Haul Get-HaulConfig { @{ extractor = 'missing-test-extractor.exe' } }
        $result = Expand-HaulArchive -Archive 'file.zip' -To $TestDrive
        $result.Status | Should -Be 'extract-failed'
        $result.Message | Should -BeExactly "No extractor found. Install 7-Zip or NanaZip, or set 'extractor' in the config."
    }

    It 'removes staged files on a reported disk-full failure' {
        Mock -ModuleName Haul Get-HaulConfig { @{ extractor = $null } }
        Mock -ModuleName Haul Find-HaulExtractor { 'test-extractor.exe' }
        Mock -ModuleName Haul Invoke-HaulExtractor { @{ Exit = 0; Out = ''; Err = '' } }
        Mock -ModuleName Haul Invoke-HaulExtractor -ParameterFilter { $Arguments[0] -eq 'x' } {
            $folder = @($Arguments -clike '-o*')[0].Substring(2)
            [IO.File]::WriteAllText((Join-Path $folder 'partial.txt'), 'partial')
            @{ Exit = 2; Out = ''; Err = "System ERROR:`nThere is not enough space on the disk." }
        }
        $to = Join-Path $TestDrive 'output'
        $result = Expand-HaulArchive -Archive 'file.zip' -To $to
        $result.Status | Should -Be 'disk-full'
        $result.Message | Should -BeExactly 'There is not enough space on the disk.'
        @(Get-ChildItem -LiteralPath $to -Force) | Should -HaveCount 0
    }
}

Describe 'Expand-HaulArchive with generated archives' -Skip:$noExtractor {
    BeforeAll {
        $exe = InModuleScope Haul { Find-HaulExtractor }
        $fixtures = (New-Item -ItemType Directory (Join-Path $TestDrive 'fixtures')).FullName
        $names = 'zażółć gęślą jaźń.txt', '日本語.txt', "it's.txt"
        $payloads = foreach ($name in $names) {
            $path = Join-Path $fixtures $name
            [IO.File]::WriteAllText($path, $name)
            $path
        }
        foreach ($fixture in @(
            @{ Name = 'test.zip'; Flags = @() }
            @{ Name = 'test.7z'; Flags = @() }
            @{ Name = 'secret.7z'; Flags = @('-mhe=on', '-p日本語') }
            @{ Name = 'secret.zip'; Flags = @('-ptest-password') }
        )) {
            $archive = Join-Path $fixtures $fixture.Name
            $arguments = @('a', '-bd', '-sccUTF-8') + $fixture.Flags + @('--', $archive) + $payloads
            $output = & $exe @arguments 2>&1
            if ($LASTEXITCODE -ne 0) { throw "Unable to create fixture: $output" }
        }
        $bytes = [IO.File]::ReadAllBytes((Join-Path $fixtures 'test.zip'))
        [IO.File]::WriteAllBytes((Join-Path $fixtures 'broken.zip'), $bytes[0..([int]($bytes.Length / 2))])
    }

    BeforeEach {
        Mock -ModuleName Haul Get-HaulConfig { @{ extractor = $null; sound = $false } }
        $to = Join-Path $TestDrive ([guid]::NewGuid().ToString())
    }

    It 'preserves contents and names when extracting <format>' -ForEach @(
        @{ format = 'zip' }
        @{ format = '7z' }
    ) {
        $archive = Join-Path $fixtures "test.$format"
        $result = Expand-HaulArchive -Archive $archive -To $to
        $result.Message | Should -BeNullOrEmpty
        $result.Status | Should -Be 'extracted'
        $result.Path | Should -Be (Join-Path $to 'test')
        foreach ($name in $names) {
            [IO.File]::ReadAllText((Join-Path $result.Path $name)) | Should -BeExactly $name
        }
        $archive | Should -Exist
    }

    It 'uses a new folder when the target already exists' {
        $existing = Join-Path $to 'test'
        $null = [IO.Directory]::CreateDirectory($existing)
        $marker = Join-Path $existing $names[0]
        [IO.File]::WriteAllText($marker, 'keep')
        $result = Expand-HaulArchive -Archive (Join-Path $fixtures 'test.zip') -To $to
        $result.Path | Should -Be (Join-Path $to 'test (2)')
        [IO.File]::ReadAllText($marker) | Should -BeExactly 'keep'
    }

    It 'stops after three wrong passwords and succeeds with the right one on a new run for <format>' -ForEach @(
        @{ format = '7z'; correct = '日本語' }
        @{ format = 'zip'; correct = 'test-password' }
    ) {
        $archive = Join-Path $fixtures "secret.$format"
        $answers = [Collections.Generic.Queue[string]]::new([string[]]@('wrong', 'wrong', 'wrong', $correct))
        $provider = { $answers.Dequeue() }.GetNewClosure()
        $result = Expand-HaulArchive -Archive $archive -To $to -PasswordProvider $provider
        $result.Status | Should -Be 'wrong-password'
        $answers.Count | Should -Be 1
        $to | Should -Not -Exist
        $result = Expand-HaulArchive -Archive $archive -To $to -PasswordProvider $provider
        $result.Message | Should -BeNullOrEmpty
        $result.Status | Should -Be 'extracted'
        (Join-Path $result.Path $names[1]) | Should -Exist
    }

    It 'skips an encrypted archive when the password answer is empty' {
        $result = Expand-HaulArchive -Archive (Join-Path $fixtures 'secret.7z') -To $to -PasswordProvider { '' }
        $result.Status | Should -Be 'extract-skipped'
        $to | Should -Not -Exist
    }

    It 'reports damage and leaves the archive and no output folder' {
        $archive = Join-Path $fixtures 'broken.zip'
        $result = Expand-HaulArchive -Archive $archive -To $to
        $result.Status | Should -Be 'damaged'
        $to | Should -Not -Exist
        $archive | Should -Exist
    }

    It 'downloads and extracts a ZIP through the CLI' -Skip:$noServer {
        $server = Start-TestServer -Root $fixtures
        $oldAppData = $env:APPDATA
        $oldLocalAppData = $env:LOCALAPPDATA
        try {
            $env:APPDATA = Join-Path $TestDrive 'Roaming'
            $env:LOCALAPPDATA = Join-Path $TestDrive 'Local'
            $downloads = Join-Path $TestDrive 'downloads'
            $config = @{ downloadDir = $downloads; sound = $false } | ConvertTo-Json
            [IO.File]::WriteAllText((Get-HaulPaths).ConfigFile, $config)
            $entry = Join-Path $PSScriptRoot '..\bin\haul.ps1'
            $summary = & $entry "$($server.BaseUrl)/test.zip" -o $downloads -x 1 -e $to
            $summary -join "`n" | Should -Match 'test\.zip\s+done\s+.*extracted'
            (Join-Path $downloads 'test.zip') | Should -Exist
            (Join-Path $to "test\$($names[0])") | Should -Exist
            $log = Get-ChildItem -LiteralPath (Join-Path $env:LOCALAPPDATA 'Haul\logs') -Filter '*.haul.log'
            Get-Content -LiteralPath $log.FullName -Raw | Should -Match 'Extraction status: extracted'
        } finally {
            $env:APPDATA = $oldAppData
            $env:LOCALAPPDATA = $oldLocalAppData
            Stop-TestServer $server
        }
    }
}
