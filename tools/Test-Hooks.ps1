#Requires -Version 7.0
<#
.SYNOPSIS
Checks that the git hooks block private data and let a clean commit through.
.DESCRIPTION
Works in a temporary repository. Every forbidden value is joined from pieces at
run time, because this file is checked by the same hooks.
#>
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
# A blocked commit is the expected result in most cases, not a script error.
$PSNativeCommandUseErrorActionPreference = $false
[Console]::OutputEncoding = [Text.UTF8Encoding]::new()

$root = Split-Path $PSScriptRoot -Parent
$repo = Join-Path $env:TEMP ('haul-hooks-' + [guid]::NewGuid().ToString('N'))
$script:failures = 0

function Invoke-TestGit {
    param([Parameter(Mandatory)][string[]]$Arguments)
    $output = & git -C $repo @Arguments 2>&1 | Out-String
    [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
}

function Invoke-SetupGit {
    param([Parameter(Mandatory)][string[]]$Arguments)
    $result = Invoke-TestGit $Arguments
    if ($result.ExitCode -ne 0) {
        throw "git $($Arguments -join ' ') failed: $($result.Output)"
    }
}

# With -Reason the commit must be blocked for that reason; without it, it must pass.
function Test-Commit {
    param(
        [Parameter(Mandatory)][string]$Case,
        [string]$Path = 'sample.txt',
        [string]$Content = 'harmless text',
        [Text.Encoding]$Encoding = [Text.UTF8Encoding]::new(),
        [string]$Message = 'Test commit',
        [string]$Reason
    )
    $file = Join-Path $repo $Path
    $null = New-Item -ItemType Directory -Force (Split-Path $file -Parent)
    [IO.File]::WriteAllText($file, "$Content`n", $Encoding)
    Invoke-SetupGit 'add', '--force', '--', $Path

    $result = Invoke-TestGit 'commit', '-m', $Message
    # A block for some other reason would hide a broken rule.
    $passed = if ($Reason) {
        $result.ExitCode -ne 0 -and $result.Output.Contains($Reason)
    } else {
        $result.ExitCode -eq 0
    }

    if ($passed) {
        Write-Host "PASS  $Case"
    } else {
        $script:failures++
        Write-Host "FAIL  $Case (git exit code $($result.ExitCode))"
        Write-Host $result.Output
    }

    if ($result.ExitCode -ne 0) {
        Invoke-SetupGit 'reset', '--quiet', '--hard'
        Invoke-SetupGit 'clean', '--quiet', '-fdx', '--exclude=.private'
    }
}

try {
    $null = New-Item -ItemType Directory $repo
    Invoke-SetupGit 'init', '--quiet', '-b', 'main'
    Invoke-SetupGit 'config', 'user.name', 'Hook Test'
    Invoke-SetupGit 'config', 'user.email', 'hook-test@users.noreply.github.com'
    Invoke-SetupGit 'config', 'commit.gpgsign', 'false'
    Invoke-SetupGit 'config', 'core.autocrlf', 'false'
    Invoke-SetupGit 'config', 'core.hooksPath', '.githooks'

    $null = New-Item -ItemType Directory (Join-Path $repo '.githooks'), (Join-Path $repo '.private')
    foreach ($name in 'pre-commit', 'commit-msg', 'url-allowlist.txt') {
        Copy-Item (Join-Path $root '.githooks' $name) (Join-Path $repo '.githooks' $name)
    }
    Set-Content (Join-Path $repo '.private' 'denylist.txt') 'forbiddenhost'
    Invoke-SetupGit 'add', '--', '.githooks'
    # Also gives "reset --hard" a commit to return to.
    Invoke-SetupGit 'commit', '--quiet', '-m', 'Add hooks'

    $https = 'https' + '://'
    $at = '@'
    $badUrl = $https + 'forbiddenhost.invalid/x?token=1'
    $otherUrl = $https + 'files.invalid/x?token=1'
    $email = 'someone' + $at + 'gmail.test'
    $profilePath = 'C:' + '\Users\someone\file'
    $posixPath = '/c' + '/Users/someone/file'
    $namePath = 'D:\data\' + $env:USERNAME + '\file'

    $urlReason = 'not in url-allowlist.txt'
    $pathReason = 'personal path'
    $nameReason = 'Windows user name'
    $emailReason = 'email address'
    $listReason = 'term from .private/denylist.txt'

    # Rule 1: URLs
    Test-Commit 'URL with an unlisted host' -Content $otherUrl -Reason $urlReason
    Test-Commit 'URL that only ends like an allowed host' -Content ($https + 'notexample.com/a') -Reason $urlReason
    Test-Commit 'URL imitating an allowed host in user info' -Content ($https + 'example.com' + $at + 'files.invalid/a') -Reason $urlReason
    Test-Commit 'URL nested inside an allowed URL' -Content ($https + 'example.com/go?to=' + $otherUrl) -Reason $urlReason
    Test-Commit 'URL in a UTF-16 file' -Content $otherUrl -Encoding ([Text.Encoding]::Unicode) -Reason $urlReason
    Test-Commit 'added line starting with ++' -Content ('++ ' + $otherUrl) -Reason $urlReason
    # Rule 2: personal paths
    Test-Commit 'Windows profile path' -Content $profilePath -Reason $pathReason
    Test-Commit 'Git Bash profile path' -Content $posixPath -Reason $pathReason
    Test-Commit 'path with the Windows user name' -Content $namePath -Reason $nameReason
    # Rule 3: email addresses
    Test-Commit 'email address' -Content $email -Reason $emailReason
    # Rule 4: denylist
    Test-Commit 'denylisted term in a URL' -Content $badUrl -Reason $listReason
    Test-Commit 'denylisted term in other case' -Content 'see ForbiddenHost' -Reason $listReason
    Test-Commit 'denylisted term in a file name' -Path 'forbiddenhost.txt' -Reason $listReason
    # Rule 5: files
    Test-Commit '.aria2 file' -Path 'x.aria2' -Reason 'forbidden file extension'
    Test-Commit 'log file with a space and non-English name' -Path 'zażółć log.LOG' -Reason 'forbidden file extension'
    Test-Commit 'file larger than 1 MB' -Path 'big.bin' -Content ('a' * 2MB) -Reason 'larger than 1 MB'
    Test-Commit 'AGENTS.md' -Path 'AGENTS.md' -Reason 'local-only agent instructions'
    Test-Commit 'CLAUDE.md in a subfolder' -Path 'sub/CLAUDE.md' -Reason 'local-only agent instructions'
    foreach ($folder in '.dev', '.private', '.private/.tasks') {
        Test-Commit "file under $folder/" -Path "$folder/note.txt" -Reason 'local-only folder'
    }
    # Commit message
    Test-Commit 'closing keyword in message' -Message 'fixes #3' -Reason 'issue-closing keyword'
    Test-Commit 'closing keyword with a colon' -Message 'Closes: #3' -Reason 'issue-closing keyword'
    Test-Commit 'unlisted URL in message' -Message "See $otherUrl" -Reason $urlReason
    Test-Commit 'email address in message' -Message "From $email" -Reason $emailReason
    Test-Commit 'denylisted term in message' -Message 'About forbiddenhost' -Reason $listReason

    # Clean commits
    $clean = @(
        'https://example.com/file.zip'
        'http://127.0.0.1:8080/a'
        'https://docs.github.com/en, <https://localhost> and (https://example.org).'
        'someone@example.com, 1+a@users.noreply.github.com, noreply@anthropic.com'
        'https://github.com/' + $env:USERNAME + '-suffix/haul'
    ) -join "`n"
    Test-Commit 'clean commit' -Path 'clean.txt' -Content $clean -Message "Add a file (refs #3)`n`nCo-Authored-By: Test <noreply@anthropic.com>"

    Remove-Item (Join-Path $repo '.private' 'denylist.txt')
    Test-Commit 'missing denylist only warns' -Path 'other.txt' -Content 'forbiddenhost'
} finally {
    if (Test-Path $repo) {
        Remove-Item -Recurse -Force $repo
    }
}

if ($script:failures -gt 0) {
    Write-Host "$script:failures case(s) failed."
    exit 1
}
Write-Host 'All cases passed.'
