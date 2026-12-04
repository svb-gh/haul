# Haul reads its arguments itself: PowerShell parameters can't be spelled --like-this.

# Every flag, spelled as typed. Case matters, so -H isn't -h.
function Get-HaulFlagTable {
    $table = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    $flags = @(
        @{ Long = '--out'; Short = '-o'; Key = 'Out'; Kind = 'Value' }
        @{ Long = '--name'; Short = '-n'; Key = 'Name'; Kind = 'Value' }
        @{ Long = '--referer'; Short = '-r'; Key = 'Referer'; Kind = 'Value' }
        @{ Long = '--header'; Short = $null; Key = 'Headers'; Kind = 'List' }
        @{ Long = '--connections'; Short = '-x'; Key = 'Connections'; Kind = 'Number' }
        @{ Long = '--user-agent'; Short = '-ua'; Key = 'UserAgent'; Kind = 'Value' }
        @{ Long = '--disable-ipv6'; Short = $null; Key = 'DisableIpv6'; Kind = 'Switch' }
        @{ Long = '--enable-ipv6'; Short = $null; Key = 'DisableIpv6'; Kind = 'SwitchOff' }
        @{ Long = '--allow-html'; Short = $null; Key = 'AllowHtml'; Kind = 'Switch' }
        @{ Long = '--extract'; Short = '-e'; Key = 'Extract'; Kind = 'Value' }
        @{ Long = '--audio'; Short = '-a'; Key = 'Audio'; Kind = 'Switch' }
        @{ Long = '--help'; Short = '-h'; Key = 'Help'; Kind = 'Switch' }
        @{ Long = '--version'; Short = $null; Key = 'Version'; Kind = 'Switch' }
    )
    foreach ($flag in $flags) {
        $table.Add($flag.Long, $flag)
        if ($flag.Short) {
            $table.Add($flag.Short, $flag)
        }
    }
    $table
}

# Returns the text as a link, adding https:// if it was left out, or $null if it isn't a link.
# Without a scheme it needs "www." or a path, so that a file name such as "notes.txt" isn't one.
function ConvertTo-HaulLink {
    param([string]$Text)

    if ($Text -match '^https?://\S+\z') { return $Text }
    $hostName = '([\p{L}\p{Nd}-]+\.)+\p{L}{2,}(:\d{1,5})?'
    if ($Text -match "^(www\.$hostName([/?#]\S*)?|$hostName/\S*)\z") { return 'https://' + $Text }
}

function ConvertFrom-HaulArguments {
    <#
    .SYNOPSIS
    Reads command line arguments into a hashtable that holds only what was given.

    .DESCRIPTION
    Arguments that aren't flags or flag values are links, returned as Urls.
    The values aren't checked here, apart from --connections being a number.
    #>
    [CmdletBinding()]
    param([AllowEmptyCollection()][object[]]$Arguments = @())
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $flags = Get-HaulFlagTable
    $urls = [Collections.Generic.List[string]]::new()
    $headers = [Collections.Generic.List[string]]::new()
    $bound = @{}

    for ($i = 0; $i -lt $Arguments.Count; $i++) {
        # A cast to string keeps what was typed: 007 stays 007, although it arrives as a number.
        # A comma list arrives as one array.
        $words = @(foreach ($item in @($Arguments[$i])) { [string]$item })
        if ($Arguments[$i] -is [array] -or -not $words[0].StartsWith('-')) {
            # Anything else is kept as typed, for Test-HaulOptions to reject.
            foreach ($word in $words) { $urls.Add((ConvertTo-HaulLink $word) ?? $word) }
            continue
        }

        $text = $words[0]
        if (-not $flags.ContainsKey($text)) {
            # Only the part before "=", so a mistyped flag doesn't repeat a cookie or a link.
            $typed = ($text -split '=', 2)[0]
            if ($typed -cne $text -and $flags.ContainsKey($typed)) {
                throw "Put a space, not '=', between $typed and its value."
            }
            throw "Unknown flag '$typed'. Run 'haul --help' to see the flags."
        }
        $flag = $flags[$text]
        if ($flag.Kind -ne 'List' -and $bound.ContainsKey($flag.Key)) {
            if ($flag.Key -eq 'DisableIpv6' -and $bound[$flag.Key] -ne ($flag.Kind -eq 'Switch')) {
                throw '--enable-ipv6 and --disable-ipv6 cannot be used together.'
            }
            throw "$($flag.Long) is given more than once."
        }
        if ($flag.Kind -in 'Switch', 'SwitchOff') {
            $bound[$flag.Key] = $flag.Kind -eq 'Switch'
            continue
        }

        # A following flag means the value was forgotten.
        $i++
        if ($i -ge $Arguments.Count -or $null -eq $Arguments[$i] -or
            ($Arguments[$i] -is [string] -and $flags.ContainsKey($Arguments[$i]))) {
            throw "$text needs a value."
        }
        if ($flag.Kind -eq 'List') {
            foreach ($item in @($Arguments[$i])) { $headers.Add([string]$item) }
            $bound[$flag.Key] = $headers.ToArray()
            continue
        }
        $argument = $Arguments[$i]
        if ($argument -is [array]) {
            if ($argument.Count -ne 1 -or $null -eq $argument[0] -or $argument[0] -is [array]) {
                throw "$text takes one value. Put a value that contains commas in single quotes."
            }
            $argument = $argument[0]
        }
        $value = [string]$argument
        if ($flag.Kind -eq 'Number') {
            $number = 0
            if (-not [int]::TryParse($value, [ref]$number)) {
                throw "$($flag.Long) must be a whole number from 1 to 16."
            }
            $value = $number
        }
        $bound[$flag.Key] = $value
    }

    if ($urls.Count -gt 0) {
        $bound.Urls = $urls.ToArray()
    }
    $bound
}

function New-HaulOptions {
    <#
    .SYNOPSIS
    Builds the options for a run from the config and the arguments that were given.

    .DESCRIPTION
    Defaults holds the values that apply without any flags, to tell what was changed.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Config,
        [Collections.IDictionary]$Bound = @{}
    )
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $defaults = [ordered]@{
        Out         = $Config.downloadDir
        Name        = $null
        Referer     = $null
        Headers     = [string[]]@()
        Connections = [int]$Config.connections
        UserAgent   = $Config.userAgent
        DisableIpv6 = [bool]$Config.disableIpv6
        AllowHtml   = $false
        Extract     = $null
        Audio       = $false
    }
    $options = [ordered]@{ Urls = [string[]]@() }
    foreach ($key in $defaults.Keys) {
        $options[$key] = $defaults[$key]
    }
    foreach ($key in @($options.Keys)) {
        if ($Bound.Contains($key)) {
            $options[$key] = $Bound[$key]
        }
    }
    $options.Defaults = [pscustomobject]$defaults
    [pscustomobject]$options
}

# Whether Windows could create this path. It doesn't have to exist.
function Test-HaulPathText {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) {
        return $false
    }
    # A colon is only valid after a drive letter or a PowerShell drive name, at the start.
    $rest = $Path -replace '^(\\\\\?\\)?([A-Za-z0-9]+:)?', ''
    $rest -notmatch '[<>:"|?*\x00-\x1f]'
}

function Test-HaulOptions {
    <#
    .SYNOPSIS
    Throws a message about the first invalid option. Returns nothing if all are valid.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Options)
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    foreach ($url in $Options.Urls) {
        if ($url -notmatch '^https?://.') {
            throw "Not a link: '$url'. A link starts with http:// or https://."
        }
    }
    if ($null -ne $Options.Name) {
        if ($Options.Audio) {
            throw "--name can't be used with --audio. The files are named after their titles."
        }
        if (@($Options.Urls).Count -ne 1) {
            throw '--name can only be used with exactly one link.'
        }
        if ([string]::IsNullOrWhiteSpace($Options.Name) -or $Options.Name -in '.', '..') {
            throw '--name needs a file name.'
        }
        if ($Options.Name -match '[\\/:*?"<>|\x00-\x1f]') {
            throw "--name can't contain control characters or any of these: \ / : * ? `" < > |"
        }
    }
    foreach ($header in $Options.Headers) {
        # The value isn't repeated in the message: it may be a cookie.
        if ($header -notmatch '^[A-Za-z0-9-]+:\s*.+\z' -or $header -match '[\r\n]') {
            throw "Each --header must look like 'Name: value', on one line."
        }
    }
    if ($Options.Connections -lt 1 -or $Options.Connections -gt 16) {
        throw '--connections must be a whole number from 1 to 16.'
    }
    foreach ($pair in @('--referer', $Options.Referer), @('--user-agent', $Options.UserAgent)) {
        $flag, $value = $pair
        if ($null -ne $value -and ([string]::IsNullOrWhiteSpace($value) -or $value -match '[\r\n]')) {
            throw "$flag needs a value on one line."
        }
    }
    if (-not (Test-HaulPathText $Options.Out)) {
        throw "--out isn't a valid folder path: '$($Options.Out)'."
    }
    if ($null -ne $Options.Extract -and -not (Test-HaulPathText $Options.Extract)) {
        throw "--extract isn't a valid folder path: '$($Options.Extract)'."
    }
}

function ConvertTo-HaulQuoted {
    <#
    .SYNOPSIS
    Wraps a value in single quotes, so PowerShell reads it back unchanged.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Value)
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    # PowerShell also treats curly quotes as single quotes, and they're common in titles.
    # This doubles every one of them.
    "'$([Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($Value))'"
}

function Format-HaulCommand {
    <#
    .SYNOPSIS
    Returns the haul command that gives these options, with only non-default values.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Options)
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $defaults = $Options.Defaults
    $flagTable = Get-HaulFlagTable
    $parts = [Collections.Generic.List[string]]::new()
    $parts.Add('haul')
    foreach ($url in $Options.Urls) {
        $parts.Add((ConvertTo-HaulQuoted $url))
    }

    # In the order they appear in the command.
    $flags = @(
        @('-o', 'Out'), @('-n', 'Name'), @('-r', 'Referer'), @('--header', 'Headers'),
        @('-x', 'Connections'), @('-ua', 'UserAgent'), @('--disable-ipv6', 'DisableIpv6'),
        @('--allow-html', 'AllowHtml'), @('-e', 'Extract'), @('-a', 'Audio')
    )
    foreach ($pair in $flags) {
        $flag, $key = $pair
        $value = $Options.$key
        if ($value -is [bool] -or $value -is [switch]) {
            if ($value -and -not $defaults.$key) {
                $parts.Add($flag)
            } elseif ($key -eq 'DisableIpv6' -and -not $value -and $defaults.$key) {
                $parts.Add('--enable-ipv6')
            }
        } elseif ($key -eq 'Headers') {
            foreach ($header in $value) {
                $parts.Add("$flag $(ConvertTo-HaulQuoted $header)")
            }
        } elseif ($null -ne $value -and $value -cne $defaults.$key) {
            $quoted = ConvertTo-HaulQuoted $value
            # PowerShell passes a quoted flag as a string, just like an unquoted flag.
            if ($flagTable.ContainsKey([string]$value)) { $quoted = "@($quoted)" }
            $parts.Add("$flag $quoted")
        }
    }
    $parts -join ' '
}

# The help page. Paths get their own lines, so long ones don't push past 80 columns.
function Get-HaulHelp {
    $paths = Get-HaulPaths
    @"
Haul: a terminal download manager for Windows, built on aria2.

Usage:
  haul                                    Open the menu.
  haul '<link>' ['<link>'...] [options]   Start downloading immediately.

Quote links with single quotes in PowerShell.

Options:
  -o,  --out <folder>        Destination folder
  -n,  --name <name>         File name (only with a single link)
  -r,  --referer <link>      Referer header
       --header <header>     Extra header, 'Name: value' (repeatable)
  -x,  --connections <n>     Connections per download, 1-16
  -ua, --user-agent <text>   User-Agent for this run
       --disable-ipv6        Don't use IPv6
       --enable-ipv6         Allow IPv6 for this run
       --allow-html          Accept an HTML result as a real file
  -e,  --extract <folder>    Extract archives into this folder after download
  -a,  --audio               Download as audio with yt-dlp, numbered in order
  -h,  --help                Show this help
       --version             Show the version

Examples:
  haul 'https://example.com/file.zip'
  haul 'https://example.com/a.zip' 'https://example.com/b.zip' -o 'D:\Files'
  haul 'https://example.com/get?id=1' -n 'report.pdf' --header 'Cookie: a=b'
  haul 'https://example.com/ch1' 'https://example.com/ch2' -a -o 'D:\My book'

Config file:
  $($paths.ConfigFile)
Logs:
  $($paths.LogDir)
State of unfinished items:
  $($paths.StateDir)
"@ -split '\r?\n'
}
