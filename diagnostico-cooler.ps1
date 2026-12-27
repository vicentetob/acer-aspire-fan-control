<#
.SYNOPSIS
    Collects a read-only Acer fan compatibility report for a GitHub issue.
.DESCRIPTION
    Queries the combined fan bitmap and each channel separately, keeping raw
    firmware statuses distinct from WMI exceptions. Does not set fan modes,
    change power policies, install tasks, restart services or access EC ports.
    Run in an elevated Windows PowerShell. No serial numbers are collected.
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\diagnostico-cooler.ps1
.EXAMPLE
    .\cooler.ps1 diagnostico -Json
#>
[CmdletBinding()]
param([switch]$Json)

$ErrorActionPreference = 'Stop'

function Test-DiagnosticAdmin {
    ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-DiagnosticInventory([string]$ClassName, [string[]]$Properties) {
    try {
        [pscustomobject]@{
            Data = @(Get-CimInstance -ClassName $ClassName -ErrorAction Stop | Select-Object -Property $Properties)
            Error = $null
        }
    } catch {
        [pscustomobject]@{ Data = @(); Error = $_.Exception.Message }
    }
}

function Read-DiagnosticQuery($Instance, [string]$Method, [uint32]$InputValue) {
    $query = [ordered]@{
        Method = $Method; Input = ('0x{0:X}' -f $InputValue)
        Raw = $null; Status = $null; CpuMode = $null; GpuMode = $null
        ConfiguredPercent = $null; Error = $null
    }
    try {
        $reply = Invoke-CimMethod -InputObject $Instance -MethodName $Method `
            -Arguments @{ gmInput = $InputValue } -ErrorAction Stop
        if ($null -eq $reply.gmOutput) { throw 'The WMI response has no gmOutput; it is not status 0.' }
        $raw = [uint64]$reply.gmOutput
        $query.Raw = '0x{0:X}' -f $raw
        $query.Status = [int]($raw -band 0xFF)
        if ($query.Status -eq 0) {
            if ($Method -eq 'GetGamingFanBehavior') {
                if ($InputValue -band 0x1) { $query.CpuMode = [int](($raw -shr 8) -band 3) }
                if ($InputValue -band 0x8) { $query.GpuMode = [int](($raw -shr 14) -band 3) }
            } elseif ($Method -eq 'GetGamingFanSpeed') {
                $query.ConfiguredPercent = [int](($raw -shr 8) -band 0xFF)
            }
        }
    } catch { $query.Error = $_.Exception.Message }
    [pscustomobject]$query
}

function Get-DiagnosticAssessment($Queries) {
    $combined = $Queries | Where-Object { $_.Method -eq 'GetGamingFanBehavior' -and $_.Input -eq '0x9' }
    $cpu = $Queries | Where-Object { $_.Method -eq 'GetGamingFanBehavior' -and $_.Input -eq '0x1' }
    $gpu = $Queries | Where-Object { $_.Method -eq 'GetGamingFanBehavior' -and $_.Input -eq '0x8' }
    $combinedOk = $null -ne $combined.Status -and $combined.Status -eq 0 -and
        $combined.CpuMode -in 1, 2, 3 -and $combined.GpuMode -in 1, 2, 3
    $cpuOk = $null -ne $cpu.Status -and $cpu.Status -eq 0 -and $cpu.CpuMode -in 1, 2, 3
    $gpuOk = $null -ne $gpu.Status -and $gpu.Status -eq 0 -and $gpu.GpuMode -in 1, 2, 3
    if ($combinedOk) { return 'combined_fan_modes_readable' }
    if ($cpuOk -and $gpuOk) { return 'individual_modes_readable_combined_query_failed' }
    if ($cpuOk) { return 'cpu_mode_readable_gpu_mode_unconfirmed' }
    if ($gpuOk) { return 'gpu_mode_readable_cpu_mode_unconfirmed' }
    if (@($combined, $cpu, $gpu | Where-Object { $null -ne $_.Error }).Count -gt 0) {
        return 'wmi_error_or_incomplete_response'
    }
    return 'no_valid_fan_modes_read_back'
}

function Get-FanCompatibilityReport {
    $report = [ordered]@{
        ReportVersion = 1
        Utc = [datetime]::UtcNow.ToString('o')
        Elevated = Test-DiagnosticAdmin
        PowerShell = $PSVersionTable.PSVersion.ToString()
        Computer = Get-DiagnosticInventory 'Win32_ComputerSystem' @('Manufacturer', 'Model')
        BIOS = Get-DiagnosticInventory 'Win32_BIOS' @('SMBIOSBIOSVersion', 'ReleaseDate', 'EmbeddedControllerMajorVersion', 'EmbeddedControllerMinorVersion')
        CPU = Get-DiagnosticInventory 'Win32_Processor' @('Name')
        GPU = Get-DiagnosticInventory 'Win32_VideoController' @('Name')
        Windows = Get-DiagnosticInventory 'Win32_OperatingSystem' @('Caption', 'Version', 'BuildNumber')
        Tasks = @(); Methods = @(); Instances = @(); Errors = @()
        Notes = @(
            'Read-only report: no setters, task changes, service restarts, power policy changes or EC access.'
            'A WMI instance alone does not establish fan control support.'
            'Firmware status is the low byte of gmOutput. A WMI exception or missing output is a separate error.'
            'Valid modes are 1=AUTO, 2=TURBO, 3=CUSTOM. Mode 0 does not confirm a usable channel.'
            'Configured percentages and mode read-back are not measurements of physical fan RPM.'
            'A failed combined query needs individual-channel results before concluding that the interface is unsupported.'
        )
    }

    foreach ($taskName in 'Cooler-Tray-Acer', 'Cooler-Turbo-Acer') {
        try {
            $task = Get-ScheduledTask -TaskName $taskName -ErrorAction Stop
            $fileName = if ($taskName -eq 'Cooler-Tray-Acer') { 'cooler-tray.ps1' } else { 'cooler.ps1' }
            $expected = Join-Path $PSScriptRoot $fileName
            $matching = @($task.Actions | Where-Object {
                $_.Arguments -match ('(?i)(?:^|\s)-File\s+"?' + [regex]::Escape($expected) + '"?(?:\s|$)')
            }).Count -gt 0
            $report.Tasks += [pscustomobject]@{ Name = $taskName; State = [string]$task.State; UsesThisRepository = $matching; Error = $null }
        } catch {
            $report.Tasks += [pscustomobject]@{ Name = $taskName; State = $null; UsesThisRepository = $null; Error = $_.Exception.Message }
        }
    }

    if (-not $report.Elevated) {
        $report.Errors += 'Run this command in an elevated Windows PowerShell; Acer WMI reads require administrator access.'
        return [pscustomobject]$report
    }

    try {
        $class = Get-CimClass -Namespace root\wmi -ClassName AcerGamingFunction -ErrorAction Stop
        $report.Methods = @($class.CimClassMethods | Where-Object { $_.Name -match '^(Get|Set)GamingFan(Behavior|Speed)$' } |
            ForEach-Object {
                $inputParameter = $_.Parameters['gmInput']
                [pscustomobject]@{ Name = $_.Name; InputType = [string]$inputParameter.CimType }
            })
    } catch { $report.Errors += "Method schema: $($_.Exception.Message)" }

    try {
        $instances = @(Get-CimInstance -Namespace root\wmi -ClassName AcerGamingFunction -ErrorAction Stop)
        if ($instances.Count -eq 0) { $report.Errors += 'AcerGamingFunction has no instance.' }
        foreach ($instance in $instances) {
            $queries = @(foreach ($probe in @(
                @{ Method = 'GetGamingFanBehavior'; Value = 0x9 },
                @{ Method = 'GetGamingFanBehavior'; Value = 0x1 },
                @{ Method = 'GetGamingFanBehavior'; Value = 0x8 },
                @{ Method = 'GetGamingFanSpeed'; Value = 1 },
                @{ Method = 'GetGamingFanSpeed'; Value = 4 },
                @{ Method = 'GetGamingSysInfo'; Value = 0 },
                @{ Method = 'GetGamingSysInfo'; Value = 0x201 },
                @{ Method = 'GetGamingSysInfo'; Value = 0x601 },
                @{ Method = 'GetGamingMiscSetting'; Value = 0x0A },
                @{ Method = 'GetGamingMiscSetting'; Value = 0x0B }
            )) { Read-DiagnosticQuery $instance $probe.Method ([uint32]$probe.Value) })
            $report.Instances += [pscustomobject]@{
                InstanceName = $instance.InstanceName
                Active = $instance.Active
                Assessment = Get-DiagnosticAssessment $queries
                Queries = $queries
            }
        }
    } catch { $report.Errors += "AcerGamingFunction: $($_.Exception.Message)" }
    [pscustomobject]$report
}

Get-FanCompatibilityReport | ConvertTo-Json -Depth 8 -Compress:$Json
