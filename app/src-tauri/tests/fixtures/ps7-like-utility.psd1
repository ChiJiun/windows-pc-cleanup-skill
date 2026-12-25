# Test fixture (ASCII only: Windows PowerShell reads a BOM-less .psd1 with the system code page).
# It has the shape of the PowerShell 7 Microsoft.PowerShell.Utility manifest, not a copy of it:
# version 7.0.0.0, every command listed under CmdletsToExport (including Get-FileHash and the
# other commands that are script functions in Windows PowerShell 5.1), and no .psm1 that defines them.
# Windows PowerShell 5.1 loads it with its own DLL, so the module imports fine, but Get-FileHash
# is not in that DLL and becomes "not recognized". See tests/agent_modes.rs.
@{
    GUID                 = '1DA87E53-152B-403E-98DC-74D7B4D63D59'
    ModuleVersion        = '7.0.0.0'
    CompatiblePSEditions = @('Core')
    NestedModules        = @('Microsoft.PowerShell.Commands.Utility.dll')
    FunctionsToExport    = @()
    AliasesToExport      = @()
    CmdletsToExport      = @(
        'Add-Member', 'Add-Type', 'Clear-Variable', 'Compare-Object', 'ConvertFrom-Csv', 'ConvertFrom-Json', 'ConvertFrom-SddlString',
        'ConvertFrom-StringData', 'ConvertTo-Csv', 'ConvertTo-Html', 'ConvertTo-Json', 'ConvertTo-Xml', 'Debug-Runspace',
        'Disable-PSBreakpoint', 'Enable-PSBreakpoint', 'Export-Alias', 'Export-Clixml', 'Export-Csv', 'Export-FormatData',
        'Format-Custom', 'Format-Hex', 'Format-List', 'Format-Table', 'Format-Wide', 'Get-Alias', 'Get-Culture', 'Get-Date',
        'Get-Event', 'Get-EventSubscriber', 'Get-FileHash', 'Get-FormatData', 'Get-Host', 'Get-Member', 'Get-PSBreakpoint',
        'Get-PSCallStack', 'Get-Random', 'Get-Runspace', 'Get-TraceSource', 'Get-TypeData', 'Get-UICulture', 'Get-Unique',
        'Get-Variable', 'Group-Object', 'Import-Alias', 'Import-Clixml', 'Import-Csv', 'Import-LocalizedData',
        'Import-PowerShellDataFile', 'Invoke-Expression', 'Invoke-RestMethod', 'Invoke-WebRequest', 'Measure-Command',
        'Measure-Object', 'New-Alias', 'New-Event', 'New-Guid', 'New-Object', 'New-TemporaryFile', 'New-TimeSpan', 'New-Variable',
        'Out-File', 'Out-Printer', 'Out-String', 'Read-Host', 'Register-EngineEvent', 'Register-ObjectEvent', 'Remove-Event',
        'Remove-PSBreakpoint', 'Remove-TypeData', 'Remove-Variable', 'Select-Object', 'Select-String', 'Select-Xml',
        'Send-MailMessage', 'Set-Alias', 'Set-Date', 'Set-PSBreakpoint', 'Set-TraceSource', 'Set-Variable', 'Sort-Object',
        'Start-Sleep', 'Tee-Object', 'Trace-Command', 'Unblock-File', 'Unregister-Event', 'Update-FormatData', 'Update-List',
        'Update-TypeData', 'Wait-Debugger', 'Wait-Event', 'Write-Debug', 'Write-Error', 'Write-Host', 'Write-Information',
        'Write-Output', 'Write-Progress', 'Write-Verbose', 'Write-Warning'
    )
}
