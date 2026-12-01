# Starts and stops range_server.py for the tests.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$serverScript = Join-Path $PSScriptRoot 'range_server.py'

# Returns how to run Python 3, or nothing if there is none.
function Find-TestPython {
    foreach ($candidate in @{ Name = 'py'; Prefix = @('-3') }, @{ Name = 'python'; Prefix = @() }) {
        $command = Get-Command $candidate.Name -CommandType Application -ErrorAction Ignore |
            Select-Object -First 1
        if (-not $command) { continue }
        # Being on the PATH isn't enough: the Microsoft Store stand-in for Python only fails.
        $arguments = $candidate.Prefix + @('-I', '-c', 'import sys; sys.exit(sys.version_info[0] != 3)')
        try {
            $null = & $command.Source @arguments 2>&1
        } catch {
            continue
        }
        if ($LASTEXITCODE -eq 0) {
            return @{ File = $command.Source; Prefix = $candidate.Prefix }
        }
    }
}

# -LogFile keeps the server's request log. Without it the log is thrown away.
function Start-TestServer {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Root,
        [string]$LogFile
    )

    $python = Find-TestPython
    if (-not $python) { throw 'Python 3 was not found (tried "py -3" and "python").' }

    $info = [Diagnostics.ProcessStartInfo]::new($python.File)
    $arguments = $python.Prefix + @('-I', $serverScript, '--root',
        $PSCmdlet.GetUnresolvedProviderPathFromPSPath($Root), '--port', '0')
    foreach ($argument in $arguments) { $info.ArgumentList.Add($argument) }
    $info.UseShellExecute = $false
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true

    $log = if ($LogFile) {
        # Shared for reading, so a test can look at the log while the server runs.
        [IO.FileStream]::new($PSCmdlet.GetUnresolvedProviderPathFromPSPath($LogFile),
            [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::Read, 1)
    } else {
        [IO.Stream]::Null
    }

    $process = [Diagnostics.Process]::Start($info)
    # stderr must be read all the time. A full pipe would block the server.
    $server = @{
        Process = $process
        LogStream = $log
        LogTask = $process.StandardError.BaseStream.CopyToAsync($log)
    }
    try {
        $line = $process.StandardOutput.ReadLineAsync()
        if (-not $line.Wait(10000)) { throw 'The test server did not report its port within 10 seconds.' }
        if (-not $line.Result) { throw 'The test server exited without reporting its port.' }
        $server.Port = [int]($line.Result | ConvertFrom-Json).port
    } catch {
        Stop-TestServer $server
        throw
    }
    $server.BaseUrl = "http://127.0.0.1:$($server.Port)"
    $server
}

function Stop-TestServer {
    param([Parameter(Mandatory)][hashtable]$Server)

    # "py" runs Python as a child process, so the whole tree has to go.
    if (-not $Server.Process.HasExited) { $Server.Process.Kill($true) }
    $Server.Process.WaitForExit()
    # The pipe closes only when every process in the tree is gone.
    if (-not $Server.LogTask.Wait(10000)) { throw 'The test server is still running.' }
    $Server.LogStream.Dispose()
    $Server.Process.Dispose()
}

# Writes random bytes and returns their SHA-256.
function New-TestFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][ValidateRange(0, 1024)][int]$SizeMB
    )

    $buffer = [byte[]]::new(1MB)
    $hash = [Security.Cryptography.IncrementalHash]::CreateHash('SHA256')
    $stream = [IO.File]::Create($PSCmdlet.GetUnresolvedProviderPathFromPSPath($Path))
    try {
        for ($i = 0; $i -lt $SizeMB; $i++) {
            [Security.Cryptography.RandomNumberGenerator]::Fill($buffer)
            $stream.Write($buffer, 0, $buffer.Length)
            $hash.AppendData($buffer)
        }
        [Convert]::ToHexString($hash.GetHashAndReset())
    } finally {
        $stream.Dispose()
        $hash.Dispose()
    }
}

Export-ModuleMember -Function Find-TestPython, Start-TestServer, Stop-TestServer, New-TestFile
