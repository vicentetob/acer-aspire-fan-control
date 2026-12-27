<#
.SYNOPSIS
    Recupera o maximo das duas ventoinhas e aponta a tarefa para este repositorio.
.DESCRIPTION
    Sem parametros: encerra somente a bandeja deste projeto, aplica CUSTOM 100%
    nos dois canais, atualiza o caminho da tarefa e reinicia a bandeja. Nao muda
    perfis de potencia da Acer nem servicos de outros programas.
    -Diagnosticar somente le o hardware, a tarefa e os processos da bandeja.
    Pede elevacao pelo Windows quando necessario. Resultados e copia da tarefa
    anterior ficam em logs, neste repositorio; nenhum comando depende de Temp.
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\recuperar-cooler.ps1
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\recuperar-cooler.ps1 -Diagnosticar
#>
[CmdletBinding()]
param([switch]$Diagnosticar)

$ErrorActionPreference = 'Stop'
$logDir = Join-Path $PSScriptRoot 'logs'
$null = New-Item -ItemType Directory -Path $logDir -Force
$operation = if ($Diagnosticar) { 'diagnostico' } else { 'recuperacao' }
$resultPath = Join-Path $logDir "$operation.json"
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

if (-not $isAdmin) {
    $elevationArgs = '-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $PSCommandPath
    if ($Diagnosticar) { $elevationArgs += ' -Diagnosticar' }
    $process = Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" `
        -Verb RunAs -WindowStyle Hidden -ArgumentList $elevationArgs -Wait -PassThru
    if (Test-Path -LiteralPath $resultPath) { Get-Content -LiteralPath $resultPath -Raw }
    exit $process.ExitCode
}

$taskName = 'Cooler-Tray-Acer'
$controlPath = Join-Path $PSScriptRoot 'cooler.ps1'
$trayPath = Join-Path $PSScriptRoot 'cooler-tray.ps1'
$legacyTrayPath = Join-Path $env:USERPROFILE 'bin\cooler-tray.ps1'
$traceId = [guid]::NewGuid().ToString('N')

function Get-TrayProcesses {
    # Somente os dois caminhos conhecidos; nao encerra outros PowerShells.
    $knownPaths = @($trayPath, $legacyTrayPath) | ForEach-Object { [regex]::Escape($_) }
    $pattern = '(?i)(?:^|\s)-File\s+"?(?:' + ($knownPaths -join '|') + ')"?(?:\s|$)'
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
        Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -match $pattern }
}

function Get-Telemetria {
    $acer = Get-CimInstance -Namespace root\wmi -ClassName AcerGamingFunction
    $readings = @()
    # Sensores documentados pelo acer-wmi do Linux. Guardamos o bruto porque
    # este Aspire pode nao implementar o protocolo de sensores Predator V4.
    foreach ($query in @(
        @{Method='GetGamingSysInfo';Value=0},
        @{Method='GetGamingSysInfo';Value=0x201},
        @{Method='GetGamingSysInfo';Value=0x601},
        @{Method='GetGamingProfile';Value=0},
        @{Method='GetGamingMiscSetting';Value=0x0B}
    )) {
        try {
            $raw = [uint64](Invoke-CimMethod -InputObject $acer -MethodName $query.Method `
                -Arguments @{gmInput=[uint32]$query.Value}).gmOutput
            $readings += @{method=$query.Method;input=$query.Value;raw=('0x{0:X}' -f $raw);status=($raw -band 255);value=(($raw -shr 8) -band 65535)}
        } catch { $readings += @{method=$query.Method;input=$query.Value;error=$_.Exception.Message} }
    }
    $ecReadings = @()
    $ecProbe = Join-Path ${env:ProgramFiles(x86)} 'NoteBook FanControl\ec-probe.exe'
    if (Test-Path -LiteralPath $ecProbe) {
        foreach ($register in 85, 88, 147) {
            try { $reading = & $ecProbe read $register 2>&1 | Out-String }
            catch { $reading = $_.Exception.Message }
            $ecReadings += @{register=$register;reading=$reading.Trim()}
        }
    }
    @{wmi=$readings;ec=$ecReadings}
}

try {
    $before = & $controlPath status -Json | ConvertFrom-Json
    $telemetryBefore = Get-Telemetria
    $task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    if (-not $Diagnosticar) {
        if ($task) {
            $taskXml = Export-ScheduledTask -TaskName $taskName
            $taskXml | Set-Content -LiteralPath (Join-Path $logDir 'tarefa-anterior.xml') -Encoding Unicode
            $originalPath = Join-Path $logDir 'tarefa-original.xml'
            if (-not (Test-Path -LiteralPath $originalPath)) {
                $taskXml | Set-Content -LiteralPath $originalPath -Encoding Unicode
            }
            Stop-ScheduledTask -TaskName $taskName
        }
        Get-TrayProcesses | ForEach-Object {
            Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
        }
        $null = & $controlPath max -Json | ConvertFrom-Json
        if ($task) {
            $action = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" `
                -Argument ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}"' -f $trayPath)
            $null = Set-ScheduledTask -TaskName $taskName -Action $action
            Start-ScheduledTask -TaskName $taskName
        } else {
            & $trayPath -Instalar | Out-Null
        }
    }

    $samples = @()
    for ($sampleIndex = 0; $sampleIndex -lt 4; $sampleIndex++) {
        if ($sampleIndex -gt 0 -or -not $Diagnosticar) { Start-Sleep -Seconds 1 }
        $state = & $controlPath status -Json | ConvertFrom-Json
        $samples += $state
        if (-not $Diagnosticar -and ($state.CPU -ne 'CUSTOM' -or $state.GPU -ne 'CUSTOM' -or
            $state.CPUPercent -ne 100 -or $state.GPUPercent -ne 100)) {
            throw "Maximo nao se manteve: CPU=$($state.CPU)/$($state.CPUPercent)% GPU=$($state.GPU)/$($state.GPUPercent)%."
        }
    }
    $task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    $trayProcesses = @(Get-TrayProcesses | Select-Object ProcessId, CommandLine)
    if (-not $Diagnosticar -and ($task.State -ne 'Running' -or $trayProcesses.Count -ne 1)) {
        throw "A bandeja nao iniciou como esperado: tarefa=$($task.State), processos=$($trayProcesses.Count)."
    }
    $result = [ordered]@{
        _msg = "cooler $operation concluido"
        service = 'acer-aspire-fan-control'; env = 'local'; level = 'info'; trace_id = $traceId
        ok = $true; before = $before; samples = $samples
        telemetry_before = $telemetryBefore; telemetry_after = (Get-Telemetria)
        task_state = [string]$task.State; task_arguments = @($task.Actions.Arguments)
        tray_processes = $trayProcesses
    }
} catch {
    $result = [ordered]@{
        _msg = "cooler $operation falhou"
        service = 'acer-aspire-fan-control'; env = 'local'; level = 'error'; trace_id = $traceId
        ok = $false; error = $_.Exception.Message
    }
}
$result['_time'] = ([DateTime]::UtcNow.Ticks - ([DateTime]'1970-01-01').Ticks) * [long]100
$jsonResult = $result | ConvertTo-Json -Depth 6 -Compress
$jsonResult | Set-Content -LiteralPath $resultPath -Encoding UTF8
Write-Output $jsonResult
if (-not $result.ok) { exit 1 }
