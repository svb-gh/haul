function Invoke-HaulExtractor {
    param([string]$Exe, [string[]]$Arguments, [string]$Password)
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $start = [Diagnostics.ProcessStartInfo]::new($Exe)
    foreach ($argument in $Arguments) { $start.ArgumentList.Add($argument) }
    $start.UseShellExecute = $false
    $start.RedirectStandardInput = $start.RedirectStandardOutput = $start.RedirectStandardError = $true
    $utf8 = [Text.UTF8Encoding]::new($false)
    $start.StandardInputEncoding = $start.StandardOutputEncoding = $start.StandardErrorEncoding = $utf8
    $process = [Diagnostics.Process]::Start($start)
    try {
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        # EOF also releases any unexpected prompt. Passwords stay off the command line.
        if ($Password) { $process.StandardInput.WriteLine($Password) }
        $process.StandardInput.Close()
        $process.WaitForExit()
        @{ Exit = $process.ExitCode; Out = $stdout.Result; Err = $stderr.Result }
    } finally {
        if (-not $process.HasExited) { $process.Kill(); $process.WaitForExit() }
        $process.Dispose()
    }
}

function Find-HaulExtractor {
    param([string]$Configured)
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $found = $false
    $names = if ($Configured) { @($Configured) } else { @('7z', 'NanaZipC') }
    foreach ($name in $names) {
        $command = Get-Command -Name $name -CommandType Application -ErrorAction Ignore | Select-Object -First 1
        if (-not $command) { continue }
        $found = $true
        try {
            # Windows can resolve an app execution alias even when its package can't start.
            if ((Invoke-HaulExtractor $command.Source @('i', '-bd', '-sccUTF-8')).Exit -eq 0) {
                return $command.Source
            }
        } catch {
            continue
        }
    }
    $message = "No extractor found. Install 7-Zip or NanaZip, or set 'extractor' in the config."
    if ($found) { $message += " The extractor executable was found but didn't run successfully." }
    throw $message
}

function Get-HaulExtractResult {
    param($Run, [int]$EncryptedCount, [bool]$PasswordProven, [string]$Password)
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $status = 'extract-failed'
    $line = $null
    $output = $Run.Err + "`n" + $Run.Out
    if ($Run.Exit -eq 2) {
        # Order matters when damage also causes CRC or password errors.
        if ($output -match '(?m)^.*(?:There is not enough space on the disk|The disk is full).*') {
            $status = 'disk-full'
            $line = $Matches[0]
        } elseif ($output -match '(?m)^(?:Unexpected end of archive|Is not archive).*') {
            $status = 'damaged'
            $line = $Matches[0]
        } elseif ($output -match '(?m)^(?:ERROR: .* : )?Cannot open encrypted archive\. Wrong password\?[ \t\r]*$') {
            # NanaZip also prints "Headers Error" when it cannot decrypt the header.
            $status = 'wrong-password'
            $line = $Matches[0].TrimEnd() + ' The archive may be damaged.'
        } elseif ($output -match '(?m)^Headers Error.*') {
            $status = 'damaged'
            $line = $Matches[0]
        } elseif ($output -match '(?m)^ERROR: Wrong password : .*') {
            $status = 'wrong-password'
            $line = $Matches[0]
        } else {
            $errors = [regex]::Matches($Run.Err, '(?m)^ERROR: (?:Data Error|CRC Failed) in encrypted file\. Wrong password\? : .*')
            if ($errors.Count) {
                $line = $errors[0].Value
                if ($PasswordProven -or $errors.Count -lt $EncryptedCount) {
                    $status = 'damaged'
                } else {
                    $status = 'wrong-password'
                    $line = $line.TrimEnd() + ' The archive may be damaged.'
                }
            } elseif ($output -match '(?m)^ERROR: (?:CRC Failed|Data Error).*') {
                $status = 'damaged'
                $line = $Matches[0]
            }
        }
    }
    if (-not $line) {
        $line = ($Run.Err -split '\r?\n' | Where-Object { $_.Trim() } | Select-Object -First 1)
    }
    if (-not $line -and $output -match '(?m)^(?:ERROR|WARNING|System ERROR).*') { $line = $Matches[0] }
    if (-not $line) { $line = "Extractor exited with code $($Run.Exit)." }
    if ($Password) { $line = $line.Replace($Password, '[redacted]') }
    @{ Status = $status; Message = $line.Trim(); Path = $null }
}

function Expand-HaulArchive {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Archive,
        [Parameter(Mandatory)][string]$To,
        [scriptblock]$PasswordProvider,
        $Item
    )
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $name = [IO.Path]::GetFileName($Archive)
    if ($name -match '(?:\.\d{3}|\.part\d+\.rar)$') {
        $message = 'split archive: not supported'
        if ($Item) { Write-HaulLog -Item $Item -Message $message }
        return @{ Status = 'extract-skipped'; Message = $message; Path = $null }
    }
    if ([IO.Path]::GetExtension($name) -notin '.rar', '.zip', '.7z') { return }

    $staging = $null
    $result = @{ Status = 'extract-failed'; Message = ''; Path = $null }
    try {
        if ($Item) { Write-HaulLog -Item $Item -Message 'Checking archive and encryption.' }
        $Archive = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($Archive)
        $To = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($To)
        $exe = Find-HaulExtractor -Configured (Get-HaulConfig).extractor
        $common = @('-bd', '-sccUTF-8')
        $list = Invoke-HaulExtractor $exe (@('l', '-slt') + $common + @('-p', '--', $Archive))
        $hiddenNames = $false
        if ($list.Exit -ne 0) {
            $result = Get-HaulExtractResult $list
            if ($result.Status -ne 'wrong-password') { return $result }
            $hiddenNames = $true
        }
        $encryptedCount = [regex]::Matches($list.Out, '(?m)^Encrypted = \+\r?$').Count

        $password = ''
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            $passwordProven = $false
            if ($hiddenNames -or $encryptedCount) {
                $password = if ($PasswordProvider) { & $PasswordProvider $name } else { Read-Host "Password for ${name}:" -MaskInput }
                if (-not $password) {
                    $result = @{ Status = 'extract-skipped'; Message = 'No password entered.'; Path = $null }
                    return $result
                }
                if ($Item) { Write-HaulLog -Item $Item -Message "Testing password (attempt $attempt of 3)." }
            }
            if ($hiddenNames) {
                $list = Invoke-HaulExtractor $exe (@('l', '-slt') + $common + @('--', $Archive)) $password
                if ($list.Exit -ne 0) {
                    $result = Get-HaulExtractResult $list -Password $password
                    if ($result.Status -eq 'wrong-password') { continue }
                    return $result
                }
                $passwordProven = $true
                $encryptedCount = [regex]::Matches($list.Out, '(?m)^Encrypted = \+\r?$').Count
            }
            $test = Invoke-HaulExtractor $exe (@('t') + $common + @('--', $Archive)) $password
            if ($test.Exit -eq 0) { break }
            $result = Get-HaulExtractResult $test $encryptedCount $passwordProven $password
            if ($result.Status -ne 'wrong-password' -or -not $password) { return $result }
        }
        if ($attempt -gt 3) { return $result }

        if ($Item) { Write-HaulLog -Item $Item -Message 'Extracting archive.' }
        $null = [IO.Directory]::CreateDirectory($To)
        # Publish only a complete extraction. Directory.Move refuses an existing target.
        $staging = [IO.Directory]::CreateDirectory([IO.Path]::Combine($To, ".haul-extract-$([guid]::NewGuid())")).FullName
        $run = Invoke-HaulExtractor $exe (@('x') + $common + @('-y', '-aos', "-o$staging", '--', $Archive)) $password
        if ($run.Exit -ne 0) {
            $result = Get-HaulExtractResult $run $encryptedCount $passwordProven $password
            return $result
        }
        $stem = [IO.Path]::GetFileNameWithoutExtension($name).TrimEnd('.', ' ')
        if (-not $stem) { $stem = $name }
        $target = [IO.Path]::Combine($To, $stem)
        for ($suffix = 2; ; $suffix++) {
            try {
                [IO.Directory]::Move($staging, $target)
                $staging = $null
                break
            } catch [IO.IOException] {
                if (-not (Test-Path -LiteralPath $target)) { throw }
                $target = [IO.Path]::Combine($To, "$stem ($suffix)")
            }
        }
        $result = @{ Status = 'extracted'; Message = ''; Path = $target }
        return $result
    } catch [OperationCanceledException] {
        throw
    } catch {
        $result = @{ Status = 'extract-failed'; Message = $_.Exception.Message; Path = $null }
        return $result
    } finally {
        if ($staging) {
            try {
                [IO.Directory]::Delete($staging, $true)
            } catch {
                Write-Warning "Couldn't remove the partial extraction folder '$staging': $($_.Exception.Message)"
            }
        }
        if ($Item) { Write-HaulLog -Item $Item -Message "Extraction status: $($result.Status)." }
    }
}
