@{
    RootModule        = 'Haul.psm1'
    ModuleVersion     = '0.1.0'
    GUID              = '75064222-d571-4737-9473-6e2e16d6c9a1'
    Description       = 'Terminal download manager for Windows, built on aria2.'
    PowerShellVersion = '7.4'
    FunctionsToExport = @(
        'Invoke-Haul'
        'Get-HaulConfig'
        'Get-HaulPaths'
        'Get-HaulPartialDir'
        'New-HaulItemId'
        'ConvertFrom-HaulArguments'
        'New-HaulOptions'
        'Test-HaulOptions'
        'ConvertTo-HaulQuoted'
        'Format-HaulCommand'
        'Find-Aria2'
        'Get-Aria2Arguments'
        'Get-Aria2Category'
        'Invoke-Aria2Download'
        'Test-HaulHtml'
        'Resolve-HaulConflict'
        'Move-HaulFile'
        'Invoke-HaulItem'
        'New-HaulItemState'
        'Save-HaulItemState'
        'Get-HaulItemState'
        'Get-HaulUnfinishedItems'
        'Remove-HaulItemState'
        'Write-HaulLog'
        'Use-HaulKeepAwake'
        'Invoke-HaulSound'
    )
    CmdletsToExport   = @()
    VariablesToExport = @()
    AliasesToExport   = @()
}
