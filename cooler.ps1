<#
.SYNOPSIS
    Controla o cooler do Acer Aspire A515-57 (i5-12450H) via WMI AcerGamingFunction.
    O firmware expoe o turbo da linha Nitro/Predator mesmo sem UI da Acer mostrar.

.EXAMPLE
    cooler turbo      # CPU+GPU em TURBO (recomendado p/ treino longo)
    cooler max        # as DUAS ventoinhas em CUSTOM 100% - maximo absoluto
    cooler auto       # volta pra curva padrao da Acer
    cooler status     # le o modo atual
    cooler diagnostico # relatorio de compatibilidade, somente leitura
    cooler -Instalar  # tarefa agendada: reaplica TURBO no boot e ao acordar

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\cooler.ps1 diagnostico -Json
    Coleta bitmaps 0x9, 0x1 e 0x8 separadamente sem mudar hardware ou tarefas.

.NOTES
    VALIDADO 04/08/2026 nesta maquina (BIOS V1.33).
    Precisa de ADMINISTRADOR inclusive para 'status'.

    Codificacao (drivers/platform/x86/acer-wmi.c do kernel Linux):
      SET behavior u64: bits 0-15 = bitmap do fan (CPU=bit0=0x1, GPU=bit3=0x8)
                        bits 16-17 = modo da CPU, bits 22-23 = modo da GPU
                        modos: 1=AUTO, 2=TURBO, 3=CUSTOM
      GET behavior u64: bits 0-7 = status (0=OK), bits 8-9 = modo CPU, bits 14-15 = modo GPU
      SET speed    u64: bits 0-7 = id do fan, bits 8-15 = velocidade 0-100

    PEGADINHAS medidas nesta maquina:
      - O setter SO funciona por INSTANCIA (-InputObject). Chamada estatica
        (-Namespace/-ClassName) devolve "Parametro(s) de metodo invalido(s)".
      - O getter precisa do bitmap do fan na entrada; com gmInput=0 devolve status=2.
      - Os fan ids sao o indice do bit do bitmap + 1: CPU = bit 0 = id 1,
        GPU = bit 3 = id 4. Os ids 0, 2, 3 e 8 devolvem status=1 (erro).
        MEDIDO 15/09/2026: esta maquina tem as DUAS ventoinhas de verdade.
      - Velocidade acima de 100 e RECUSADA pelo firmware: 110, 127, 200 e 255
        devolvem gmOutput=2 e a leitura continua 100. O registrador do EC vai
        ate 255, mas por esta interface nao da pra chegar la.
      - MSAcpi_ThermalZoneTemperature (TZ00) e zona de CHASSI (~28 C), nao e o die
        da CPU. Nao serve pra validar se o turbo pegou; use 'status'.
#>
[CmdletBinding(DefaultParameterSetName = 'Modo')]
param(
    [Parameter(ParameterSetName = 'Modo', Position = 0)]
    [ValidateSet('turbo', 'max', 'auto', 'status', 'diagnostico')]
    [string]$Modo = 'status',

    [Parameter(ParameterSetName = 'Modo')]
    [switch]$Json,

    [Parameter(ParameterSetName = 'Instalar', Mandatory)]
    [switch]$Instalar,

    [Parameter(ParameterSetName = 'Desinstalar', Mandatory)]
    [switch]$Desinstalar
)

$ErrorActionPreference = 'Stop'
$TASK = 'Cooler-Turbo-Acer'

# --- valores prontos ---------------------------------------------------------
$TURBO_CPU_GPU  = [uint64]0x820009   # bitmap CPU|GPU, ambos em TURBO
$AUTO_CPU_GPU   = [uint64]0x410009   # bitmap CPU|GPU, ambos em AUTO
$CUSTOM_CPU_GPU = [uint64]0xC30009   # bitmap CPU|GPU, ambos em CUSTOM
$SPEED_CPU_100  = [uint64]0x6401     # fan id 1 (CPU) a 100%
$SPEED_GPU_100  = [uint64]0x6404     # fan id 4 (GPU) a 100%

function Test-Admin {
    ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-Acer {
    # Sem elevacao isto da "Acesso negado" - inclusive pra ler. Ou seja: ate o
    # 'status' precisa de admin. Separo os dois casos pra mensagem nao mentir.
    if (-not (Test-Admin)) { throw "Precisa de Administrador (o WMI da Acer nega ate a LEITURA sem elevacao)." }
    try {
        $i = Get-CimInstance -Namespace root\wmi -ClassName AcerGamingFunction -ErrorAction Stop
    } catch {
        throw "Falhou ao ler AcerGamingFunction: $($_.Exception.Message)"
    }
    if (-not $i) { throw "AcerGamingFunction sem instancia. Esta maquina nao e o A515-57?" }
    $i
}

function Set-FanBehavior([uint64]$valor) {
    # OBRIGATORIO por instancia; estatico falha com "parametro invalido"
    $r = Invoke-CimMethod -InputObject (Get-Acer) -MethodName 'SetGamingFanBehavior' `
                          -Arguments @{ gmInput = [uint64]$valor }
    if ($r.gmOutput -ne 0) { throw "SetGamingFanBehavior(0x$('{0:X}' -f $valor)) recusado: status $($r.gmOutput)" }
    $r.gmOutput
}

function Set-FanSpeed([uint64]$valor) {
    $r = Invoke-CimMethod -InputObject (Get-Acer) -MethodName 'SetGamingFanSpeed' `
                          -Arguments @{ gmInput = [uint64]$valor }
    if ($r.gmOutput -ne 0) { throw "SetGamingFanSpeed(0x$('{0:X}' -f $valor)) recusado: status $($r.gmOutput)" }
    $r.gmOutput
}

function Get-Status {
    # bitmap 0x9 = pergunta CPU e GPU de uma vez
    $r = Invoke-CimMethod -InputObject (Get-Acer) -MethodName 'GetGamingFanBehavior' `
                          -Arguments @{ gmInput = [uint32]0x9 }
    if ($null -eq $r.gmOutput) { throw 'GetGamingFanBehavior sem gmOutput; resposta WMI incompleta.' }
    $v = [uint64]$r.gmOutput
    if (($v -band 0xFF) -ne 0) {
        throw "GetGamingFanBehavior(0x9) recusado: status $($v -band 0xFF). Use .\cooler.ps1 diagnostico -Json para testar cada canal sem escrever no hardware."
    }
    $velocidades = @{}
    foreach ($fan in 1, 4) {
        $speedReply = Invoke-CimMethod -InputObject (Get-Acer) -MethodName 'GetGamingFanSpeed' `
            -Arguments @{ gmInput = [uint32]$fan }
        if ($null -eq $speedReply.gmOutput) { throw "GetGamingFanSpeed($fan) sem gmOutput; resposta WMI incompleta." }
        $speed = [uint64]$speedReply.gmOutput
        if (($speed -band 0xFF) -ne 0) { throw "GetGamingFanSpeed($fan) recusado: status $($speed -band 0xFF)" }
        $velocidades[$fan] = [int](($speed -shr 8) -band 0xFF)
    }
    $nomes = @{ 0 = '(nao setado)'; 1 = 'AUTO'; 2 = 'TURBO'; 3 = 'CUSTOM' }
    [pscustomobject]@{
        Bruto  = '0x{0:X}' -f $v
        Status = $v -band 0xFF
        CPU    = $nomes[[int](($v -shr 8)  -band 0x3)]
        GPU    = $nomes[[int](($v -shr 14) -band 0x3)]
        CPUPercent = $velocidades[1]
        GPUPercent = $velocidades[4]
    }
}

function Write-Status($estado) {
    if ($Json) { $estado | ConvertTo-Json -Compress } else { $estado | Format-List }
}

# --- instalar / desinstalar a tarefa agendada -------------------------------
if ($Instalar) {
    if (-not (Test-Admin)) { throw "Roda como Administrador pra instalar a tarefa." }

    # 1) politica de resfriamento do Windows = Ativo (sobe o cooler ANTES de baixar o clock).
    #    Vem oculta do powercfg; o -ATTRIB_HIDE desoculta.
    $SUB = '54533251-82be-4824-96c1-47b60b740d00'; $COOL = '94d3a615-a899-4ac5-ae2b-e4d8f634367f'
    powercfg -attributes $SUB $COOL -ATTRIB_HIDE | Out-Null
    powercfg /setacvalueindex SCHEME_CURRENT $SUB $COOL 1
    powercfg /setdcvalueindex SCHEME_CURRENT $SUB $COOL 1
    powercfg /setactive SCHEME_CURRENT
    Write-Host "Politica de resfriamento = Ativo (AC e DC)." -ForegroundColor Green

    # 2) tarefa que reaplica o TURBO. O EC volta pra tabela padrao a cada boot/resume.
    $acao = New-ScheduledTaskAction -Execute 'powershell.exe' `
        -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$PSCommandPath`" turbo"

    $gatilhos = @( New-ScheduledTaskTrigger -AtStartup )
    # gatilho de "acordou da suspensao": Power-Troubleshooter evento 1 no log System
    $xml = '<QueryList><Query Id="0" Path="System"><Select Path="System">' +
           '*[System[Provider[@Name=''Microsoft-Windows-Power-Troubleshooter''] and EventID=1]]' +
           '</Select></Query></QueryList>'
    $gatilhos += New-CimInstance -ClassName MSFT_TaskEventTrigger -Namespace root/Microsoft/Windows/TaskScheduler `
                    -ClientOnly -Property @{ Enabled = $true; Subscription = $xml }

    $princ = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    # DontStopOnIdleEnd/AllowStartIfOnBatteries: senao o Windows nao roda na bateria
    $cfg = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                                        -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::FromMinutes(2))

    Register-ScheduledTask -TaskName $TASK -Action $acao -Trigger $gatilhos -Principal $princ `
                           -Settings $cfg -Description 'Reaplica TURBO no cooler do Aspire A515-57' -Force | Out-Null
    Write-Host "Tarefa '$TASK' instalada (boot + ao acordar da suspensao)." -ForegroundColor Green
    Set-FanBehavior $TURBO_CPU_GPU | Out-Null
    Get-Status | Format-List
    return
}

if ($Desinstalar) {
    if (-not (Test-Admin)) { throw "Roda como Administrador pra desinstalar." }
    Unregister-ScheduledTask -TaskName $TASK -Confirm:$false -ErrorAction SilentlyContinue
    Set-FanBehavior $AUTO_CPU_GPU | Out-Null
    Write-Host "Tarefa removida e cooler de volta no AUTO." -ForegroundColor Yellow
    Get-Status | Format-List
    return
}

# --- modos -------------------------------------------------------------------
switch ($Modo) {
    'diagnostico' {
        & (Join-Path $PSScriptRoot 'diagnostico-cooler.ps1') -Json:$Json
    }
    'status' {
        Write-Status (Get-Status)
    }
    'turbo' {
        if (-not (Test-Admin)) { throw "Roda como Administrador." }
        Set-FanBehavior $TURBO_CPU_GPU | Out-Null
        $estado = Get-Status
        if ($estado.CPU -ne 'TURBO' -or $estado.GPU -ne 'TURBO') { throw "O hardware nao confirmou TURBO nos dois canais." }
        if (-not $Json) { Write-Host "Cooler em TURBO." -ForegroundColor Green }
        Write-Status $estado
    }
    'max' {
        if (-not (Test-Admin)) { throw "Roda como Administrador." }
        # MEDIDO 15/09/2026: esta maquina tem DUAS ventoinhas fisicas, e o canal
        # da GPU aceita CUSTOM - 0xC30009 devolve 0 e le de volta gpu=3. Antes o
        # 'max' deixava a segunda no TURBO do firmware, que e uma CURVA, nao 100%.
        # Agora as duas ficam cravadas. O write de TURBO continua na frente porque
        # foi desse estado que a sequencia foi medida; ir do AUTO direto pros dois
        # canais em CUSTOM nunca foi testado, entao nao tiro o degrau.
        Set-FanBehavior $TURBO_CPU_GPU  | Out-Null
        Set-FanBehavior $CUSTOM_CPU_GPU | Out-Null
        Set-FanSpeed    $SPEED_CPU_100  | Out-Null
        Set-FanSpeed    $SPEED_GPU_100  | Out-Null
        $estado = Get-Status
        if ($estado.CPU -ne 'CUSTOM' -or $estado.GPU -ne 'CUSTOM' -or
            $estado.CPUPercent -ne 100 -or $estado.GPUPercent -ne 100) {
            throw "Maximo nao confirmado: CPU=$($estado.CPU)/$($estado.CPUPercent)% GPU=$($estado.GPU)/$($estado.GPUPercent)%."
        }
        if (-not $Json) { Write-Host "Cooler no maximo: as duas ventoinhas em CUSTOM 100%." -ForegroundColor Green }
        Write-Status $estado
    }
    'auto' {
        if (-not (Test-Admin)) { throw "Roda como Administrador." }
        Set-FanBehavior $AUTO_CPU_GPU | Out-Null
        $estado = Get-Status
        if ($estado.CPU -ne 'AUTO' -or $estado.GPU -ne 'AUTO') { throw "O hardware nao confirmou AUTO nos dois canais." }
        if (-not $Json) { Write-Host "Cooler de volta no AUTO (curva da Acer)." -ForegroundColor Yellow }
        Write-Status $estado
    }
}
