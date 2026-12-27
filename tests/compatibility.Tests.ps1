# Focused compatibility regressions. All hardware and task calls are mocked.
$ErrorActionPreference = 'Stop'
$repoPath = Split-Path $PSScriptRoot -Parent
function Assert($Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

$tokens = $null; $parseErrors = $null
$diagnosticAst = [System.Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $repoPath 'diagnostico-cooler.ps1'), [ref]$tokens, [ref]$parseErrors)
Assert ($parseErrors.Count -eq 0) "Diagnostic syntax: $parseErrors"
foreach ($definition in $diagnosticAst.FindAll({ param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst]
}, $false)) { . ([scriptblock]::Create($definition.Extent.Text)) }

$script:elevated = $true
$script:fixture = 'both'
$script:queries = @()
function Test-DiagnosticAdmin { $script:elevated }
function Get-DiagnosticInventory($ClassName, $Properties) {
    [pscustomobject]@{Data=@([pscustomobject]@{Model='Mock Acer'});Error=$null}
}
function Get-ScheduledTask($TaskName) { throw 'Mock: task not installed' }
function Get-CimClass { [pscustomobject]@{CimClassMethods=@()} }
function Get-CimInstance { [pscustomobject]@{InstanceName='Mock ACPI';Active=$true} }
function Invoke-CimMethod($InputObject, $MethodName, $Arguments) {
    Assert ($MethodName -like 'Get*') "Diagnostic tried to write using $MethodName."
    $script:queries += "$MethodName/$($Arguments.gmInput)"
    if ($MethodName -eq 'GetGamingFanBehavior') {
        if ($script:fixture -eq 'transport') { throw 'Mock: WMI access denied' }
        if ($script:fixture -eq 'missing') { return @{} }
        $raw = switch ($script:fixture) {
            'both' {
                switch ($Arguments.gmInput) { 9 {0xC300}; 1 {0x300}; 8 {0xC000} }
            }
            'singles' {
                switch ($Arguments.gmInput) { 9 {1}; 1 {0x100}; 8 {0x4000} }
            }
            'cpu' {
                if ($Arguments.gmInput -eq 1) {0x100} else {1}
            }
            'unset' {0}
            default {1}
        }
        return @{gmOutput=[uint64]$raw}
    }
    if ($MethodName -eq 'GetGamingFanSpeed') { return @{gmOutput=[uint64]0x6400} }
    return @{gmOutput=[uint64]1}
}

$report = Get-FanCompatibilityReport
Assert ($report.Instances[0].Assessment -eq 'combined_fan_modes_readable') 'Lost valid combined modes.'
Assert ($report.Instances[0].Queries.Count -eq 10) 'Incomplete probe set.'
Assert ($report.Tasks.Count -eq 2) 'A missing task aborted the diagnostic.'
Assert ($report.Instances[0].Queries[3].ConfiguredPercent -eq 100) 'Wrong configured speed.'

$script:fixture = 'rejected'
$report = Get-FanCompatibilityReport
Assert ($report.Instances[0].Assessment -eq 'no_valid_fan_modes_read_back') 'Firmware status 1 was treated as a valid mode.'
Assert ($report.Instances[0].Queries.Count -eq 10) 'Firmware rejection hid subsequent probes.'
Assert ($report.Instances[0].Queries[0].Status -eq 1) 'Lost firmware status.'
Assert ($null -eq $report.Instances[0].Queries[0].CpuMode) 'Decoded a mode out of a rejected reply.'

$script:fixture = 'singles'
$report = Get-FanCompatibilityReport
Assert ($report.Instances[0].Assessment -eq 'individual_modes_readable_combined_query_failed') 'Did not distinguish a combined-bitmap rejection.'

$script:fixture = 'cpu'
$report = Get-FanCompatibilityReport
Assert ($report.Instances[0].Assessment -eq 'cpu_mode_readable_gpu_mode_unconfirmed') 'Lost a readable CPU-only channel.'

$script:fixture = 'unset'
$report = Get-FanCompatibilityReport
Assert ($report.Instances[0].Assessment -eq 'no_valid_fan_modes_read_back') 'Mode 0 was treated as established support.'

foreach ($fixture in 'missing', 'transport') {
    $script:fixture = $fixture
    $report = Get-FanCompatibilityReport
    Assert ($report.Instances[0].Assessment -eq 'wmi_error_or_incomplete_response') "Wrong assessment for $fixture."
    Assert ($null -eq $report.Instances[0].Queries[0].Status) "Invented status 0 for $fixture."
    Assert ($null -ne $report.Instances[0].Queries[0].Error) "Lost the $fixture error."
    Assert ($report.Instances[0].Queries.Count -eq 10) "Stopped probing after $fixture."
}

$script:elevated = $false
$script:queries = @()
$report = Get-FanCompatibilityReport
Assert ($report.Errors.Count -gt 0 -and $report.Instances.Count -eq 0) 'No clear non-admin result.'
Assert ($script:queries.Count -eq 0) 'Called Acer firmware without elevation.'

# The regular CLI and tray must not convert an absent gmOutput into success.
foreach ($fileName in 'cooler.ps1', 'cooler-tray.ps1') {
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile(
        (Join-Path $repoPath $fileName), [ref]$tokens, [ref]$parseErrors)
    Assert ($parseErrors.Count -eq 0) "Syntax in ${fileName}: $parseErrors"
    foreach ($definition in $ast.FindAll({ param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst]
    }, $false)) { . ([scriptblock]::Create($definition.Extent.Text)) }
    function Get-Acer { [pscustomobject]@{Mock=$true} }
    function Invoke-CimMethod { @{} }
    if ($fileName -eq 'cooler.ps1') {
        $failed = $false
        try { $null = Get-Status } catch { $failed = $true }
        Assert $failed 'CLI accepted an incomplete WMI response.'
    } else {
        $failed = $false
        try { $null = Invoke-Acer 'GetGamingFanBehavior' ([uint32]9) } catch { $failed = $true }
        Assert $failed 'Tray accepted an incomplete WMI response.'
        function Invoke-CimMethod { @{gmOutput=[uint64]1} }
        $modes = Get-Modos
        Assert ($null -eq $modes -and $script:ErroLeitura -like '*status 1*') 'Tray lost the firmware error.'
        Assert (("Cooler: $script:ErroLeitura").Length -le 63) 'Tray tooltip exceeds the Windows limit.'
    }
}

Write-Output 'OK: read-only probes, status 1, individual channels, missing gmOutput, transport failures, non-admin and tray error.'
