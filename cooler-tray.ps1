<#
  cooler-tray.ps1 - Acer Aspire A515-57

  Icone na bandeja + atalho global Ctrl+Alt+F pro cooler.
    VERDE  = ligado  (CUSTOM 100% cravado nas DUAS ventoinhas)
    CINZA  = automatico (curva padrao da Acer)
    LARANJA= TURBO do firmware (modo 2, via menu)
    VERMELHO = divergencia: o hardware nao esta no que foi pedido

  O icone NAO guarda flag em arquivo: ele le o WMI a cada 1s. Se o EC (ou o app
  da Acer) derrubar o modo, ele reaplica antes de tu perceber. Por isso o verde
  e confiavel.
  Se o hardware insistir em discordar, ele desacelera a reaplicacao pra uma
  tentativa a cada 5s e fica vermelho - divergencia teimosa nao se resolve
  escrevendo mais rapido.

  Em 'auto' ele NAO escreve nada - so observa. Auto e ausencia de comando, e
  antes essa reescrita a cada ciclo desfazia turbo setado por fora (Fn+F, etc).

  Instalar (uma vez, como Admin):  cooler-tray.ps1 -Instalar
  Remover:                          cooler-tray.ps1 -Desinstalar

  Detalhes do protocolo estao em cooler.ps1 (mesma pasta).
#>
param(
    [switch]$Instalar,
    [switch]$Desinstalar
)

$ErrorActionPreference = 'Stop'
$TASK = 'Cooler-Tray-Acer'

# No pwsh 7 (.NET 10) o tipo System.Windows.Forms.Message foi encaminhado pra outro
# assembly e o Add-Type do atalho global nao compila. MEDIDO. No powershell.exe 5.1
# funciona. Entao se cairmos no pwsh, relanca em 5.1 e sai.
if ($PSVersionTable.PSVersion.Major -ge 6) {
    $args51 = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath)
    if ($Instalar)    { $args51 += '-Instalar' }
    if ($Desinstalar) { $args51 += '-Desinstalar' }
    & "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" @args51
    return
}

# ---- valores do protocolo (medidos 04/08 e 15/09/2026, ver cooler.ps1) ------
$TURBO_CPU_GPU  = [uint64]0x820009  # CPU|GPU em TURBO  (modo 2)
$AUTO_CPU_GPU   = [uint64]0x410009  # CPU|GPU em AUTO   (modo 1)
$CUSTOM_CPU_GPU = [uint64]0xC30009  # CPU|GPU em CUSTOM (modo 3)
$SPEED_CPU_100  = [uint64]0x6401    # fan id 1 (CPU) a 100%
$SPEED_GPU_100  = [uint64]0x6404    # fan id 4 (GPU) a 100%

function Test-Admin {
    ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# ============================================================================
# INSTALAR / DESINSTALAR
# ============================================================================
if ($Instalar -or $Desinstalar) {
    if (-not (Test-Admin)) { throw "Roda como Administrador." }

    if ($Desinstalar) {
        Unregister-ScheduledTask -TaskName $TASK -Confirm:$false -ErrorAction SilentlyContinue
        Get-Process powershell -ErrorAction SilentlyContinue |
            Where-Object { $_.CommandLine -like '*cooler-tray*' } | Stop-Process -Force -ErrorAction SilentlyContinue
        Write-Host "Removido. (o cooler fica no estado atual; use cooler.ps1 auto se quiser voltar)" -ForegroundColor Yellow
        return
    }

    # politica de resfriamento do Windows = Ativo: sobe o cooler ANTES de baixar o clock
    $SUB = '54533251-82be-4824-96c1-47b60b740d00'; $COOL = '94d3a615-a899-4ac5-ae2b-e4d8f634367f'
    powercfg -attributes $SUB $COOL -ATTRIB_HIDE | Out-Null
    powercfg /setacvalueindex SCHEME_CURRENT $SUB $COOL 1
    powercfg /setdcvalueindex SCHEME_CURRENT $SUB $COOL 1
    powercfg /setactive SCHEME_CURRENT

    # A tarefa roda como o USUARIO INTERATIVO com RunLevel Highest.
    # Nao pode ser SYSTEM: icone de bandeja de SYSTEM nao aparece na sessao do usuario.
    # Highest = ja sobe elevado, entao nunca aparece UAC no logon.
    $me = "$env:USERDOMAIN\$env:USERNAME"
    $acao = New-ScheduledTaskAction -Execute 'powershell.exe' `
        -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PSCommandPath`""
    $trig = New-ScheduledTaskTrigger -AtLogOn -User $me
    $princ = New-ScheduledTaskPrincipal -UserId $me -LogonType Interactive -RunLevel Highest
    $cfg = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                                        -ExecutionTimeLimit ([TimeSpan]::Zero) -StartWhenAvailable

    Register-ScheduledTask -TaskName $TASK -Action $acao -Trigger $trig -Principal $princ `
        -Settings $cfg -Description 'Icone de bandeja do cooler (Aspire A515-57)' -Force | Out-Null

    Write-Host "Instalado. Sobe sozinho no logon, sem UAC." -ForegroundColor Green
    Start-ScheduledTask -TaskName $TASK
    Write-Host "Icone iniciado - olha ao lado do relogio. Ctrl+Alt+F alterna." -ForegroundColor Green
    return
}

# ============================================================================
# APP DA BANDEJA
# ============================================================================
if (-not (Test-Admin)) {
    Add-Type -AssemblyName System.Windows.Forms
    [System.Windows.Forms.MessageBox]::Show(
        "O WMI da Acer nega ate a LEITURA sem elevacao.`n`nRode: cooler-tray.ps1 -Instalar (como Admin)",
        "Cooler", 'OK', 'Warning') | Out-Null
    return
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

Add-Type @"
using System;
using System.Runtime.InteropServices;
using System.Windows.Forms;

// Janela invisivel so pra receber WM_HOTKEY do atalho global.
public class HotkeyWindow : NativeWindow, IDisposable {
    [DllImport("user32.dll")] static extern bool RegisterHotKey(IntPtr h, int id, uint mods, uint vk);
    [DllImport("user32.dll")] static extern bool UnregisterHotKey(IntPtr h, int id);
    const int WM_HOTKEY = 0x0312;
    public event EventHandler Pressed;
    public bool Ok;
    public HotkeyWindow(uint mods, uint vk) {
        CreateHandle(new CreateParams());
        Ok = RegisterHotKey(Handle, 1, mods, vk);   // false = outro app ja tomou o atalho
    }
    protected override void WndProc(ref Message m) {
        if (m.Msg == WM_HOTKEY && Pressed != null) Pressed(this, EventArgs.Empty);
        base.WndProc(ref m);
    }
    public void Dispose() { UnregisterHotKey(Handle, 1); DestroyHandle(); }
}

public class ConsoleHider {
    [DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow();
    [DllImport("user32.dll")]   public static extern bool ShowWindow(IntPtr h, int cmd);
    public static void Hide() { IntPtr h = GetConsoleWindow(); if (h != IntPtr.Zero) ShowWindow(h, 0); }
}
"@ -ReferencedAssemblies System.Windows.Forms, System.Drawing

[ConsoleHider]::Hide()

# ---- WMI -------------------------------------------------------------------
# Instancia cacheada: com o laco de 1s, refazer o Get-CimInstance a cada chamada
# custa caro e atrasa a reaplicacao. Quem a joga fora quando ela morre e o
# Invoke-Acer aqui embaixo.
$script:AcerObj = $null
function Get-Acer {
    if ($null -eq $script:AcerObj) {
        $script:AcerObj = Get-CimInstance -Namespace root\wmi -ClassName AcerGamingFunction -ErrorAction Stop
    }
    $script:AcerObj
}

function Invoke-Acer([string]$metodo, $entrada) {
    # A instancia cacheada APODRECE: o provedor ACPI recarrega, o WMI reinicia,
    # a bandeja sobe no logon segundos depois do WMI e pega uma instancia meio
    # pronta. MEDIDO em 15/09/2026: depois de um desligamento por bateria fraca
    # o icone ficou vermelho ate o logon seguinte enquanto um processo NOVO
    # falava com o hardware de primeira. A causa era so esta: o cache era
    # preenchido e nunca invalidado. Agora, na falha, descarta e tenta de novo.
    for ($tentativa = 1; $tentativa -le 2; $tentativa++) {
        try {
            $reply = Invoke-CimMethod -InputObject (Get-Acer) -MethodName $metodo `
                -Arguments @{ gmInput = $entrada }
            if ($null -eq $reply.gmOutput) { throw "$metodo sem gmOutput; resposta WMI incompleta." }
            return [uint64]$reply.gmOutput
        } catch {
            $script:AcerObj = $null      # forca instancia nova na proxima volta
            if ($tentativa -eq 2) { throw }
        }
    }
}

function Set-Behavior([uint64]$v) {
    $status = Invoke-Acer 'SetGamingFanBehavior' ([uint64]$v)
    if ($status -ne 0) { throw "SetGamingFanBehavior recusado: status $status" }
}
function Set-Speed([uint64]$v) {
    $status = Invoke-Acer 'SetGamingFanSpeed' ([uint64]$v)
    if ($status -ne 0) { throw "SetGamingFanSpeed recusado: status $status" }
}
function Get-Modos {
    # bitmap 0x9 = pergunta CPU e GPU. bits 8-9 = modo CPU, bits 14-15 = modo GPU.
    # 1=AUTO 2=TURBO 3=CUSTOM. Devolve @{Cpu=..;Gpu=..} ou $null se falhar.
    try {
        $v = Invoke-Acer 'GetGamingFanBehavior' ([uint32]0x9)
        if (($v -band 0xFF) -ne 0) {
            $script:ErroLeitura = "WMI status $($v -band 0xFF) (bitmap 0x9); rode diagnostico"
            return $null
        }
        $script:ErroLeitura = $null
        return @{ Cpu = [int](($v -shr 8) -band 0x3); Gpu = [int](($v -shr 14) -band 0x3) }
    } catch {
        $script:ErroLeitura = 'falha WMI; rode cooler.ps1 diagnostico'
        return $null
    }
}

function Test-Maximo {
    # CUSTOM sozinho nao garante que a velocidade continua em 100%.
    foreach ($fan in 1, 4) {
        try {
            $v = Invoke-Acer 'GetGamingFanSpeed' ([uint32]$fan)
            if (($v -band 0xFF) -ne 0 -or (($v -shr 8) -band 0xFF) -ne 100) { return $false }
        } catch { return $false }
    }
    return $true
}

# O que cada modo deve produzir NOS DOIS canais. O 'max' crava as DUAS
# ventoinhas em CUSTOM 100% - medido 15/09/2026, ver cooler.ps1. Ate entao a
# segunda ficava no TURBO do firmware, que e uma curva e nao 100%.
$ESPERADO = @{
    max   = @{ Cpu = 3; Gpu = 3 }
    turbo = @{ Cpu = 2; Gpu = 2 }
    auto  = @{ Cpu = 1; Gpu = 1 }
}

function Set-Modo($alvo) {
    switch ($alvo) {
        'max' {
            # O TURBO vem na frente porque foi desse estado que a sequencia foi
            # medida; do AUTO direto pros dois canais em CUSTOM nunca foi testado.
            Set-Behavior $TURBO_CPU_GPU  | Out-Null
            Set-Behavior $CUSTOM_CPU_GPU | Out-Null
            Set-Speed    $SPEED_CPU_100  | Out-Null
            Set-Speed    $SPEED_GPU_100  | Out-Null
        }
        'turbo' { Set-Behavior $TURBO_CPU_GPU | Out-Null }
        'auto'  { Set-Behavior $AUTO_CPU_GPU  | Out-Null }
    }
}
# ---- estado desejado -------------------------------------------------------
# 'max' = CUSTOM 100% (o ON), 'turbo' = modo do firmware, 'auto' = curva da Acer
$script:Desejado = 'auto'
# Quando o hardware discorda do pedido, so reaplica depois deste instante (backoff).
$script:ReaplicarApos = [datetime]::MinValue

function Aplica($alvo) {
    $script:Desejado = $alvo
    $script:ReaplicarApos = [datetime]::MinValue
    try { Set-Modo $alvo } catch { $script:ReaplicarApos = (Get-Date).AddSeconds(5) }
    Atualiza
}

# ---- icones desenhados na hora (sem arquivo externo) -----------------------
function New-Icone([System.Drawing.Color]$cor) {
    $bmp = New-Object System.Drawing.Bitmap 16, 16
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = 'AntiAlias'
    $g.FillEllipse((New-Object System.Drawing.SolidBrush $cor), 1, 1, 14, 14)
    $g.DrawEllipse((New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(90,0,0,0)), 1), 1, 1, 13, 13)
    $g.Dispose()
    $ico = [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
    $bmp.Dispose()
    $ico
}
$ICO = @{
    max   = New-Icone ([System.Drawing.Color]::FromArgb(46, 204, 113))   # verde
    turbo = New-Icone ([System.Drawing.Color]::FromArgb(243, 156, 18))   # laranja
    auto  = New-Icone ([System.Drawing.Color]::FromArgb(150, 150, 150))  # cinza
    erro  = New-Icone ([System.Drawing.Color]::FromArgb(231, 76, 60))    # vermelho
}

$tray = New-Object System.Windows.Forms.NotifyIcon
$tray.Icon = $ICO.auto
$tray.Visible = $true

# ---- verificacao + auto-cura ----------------------------------------------
function Atualiza {
    $alvo = $script:Desejado
    $exp  = $ESPERADO[$alvo]
    $real = Get-Modos

    if ($null -eq $real) {
        $tray.Icon = $ICO.erro
        $tray.Text = "Cooler: $script:ErroLeitura"
        return
    }

    # confere OS DOIS canais: so a CPU nao basta, foi o que deixou fraco antes
    # 'auto' e AUSENCIA de comando, nao um comando a ser imposto. Antes o tray
    # reescrevia AUTO a cada ciclo e desfazia qualquer turbo setado por fora
    # (Fn+F, script de teste, app da Acer). Agora, em auto, so observa.
    if ($alvo -eq 'auto') {
        $tray.Icon = $ICO.auto
        $n = @{ 0 = '-'; 1 = 'auto'; 2 = 'turbo'; 3 = 'custom' }
        $tray.Text = "Cooler automatico (cpu=$($n[$real.Cpu]) gpu=$($n[$real.Gpu]))"
        foreach ($k in 'max', 'turbo', 'auto') { $menuItens[$k].Checked = ($alvo -eq $k) }
        return
    }

    $ok = ($real.Cpu -eq $exp.Cpu) -and ($real.Gpu -eq $exp.Gpu)
    if ($ok -and $alvo -eq 'max') { $ok = Test-Maximo }
    if ((-not $ok) -and ((Get-Date) -ge $script:ReaplicarApos)) {
        # escorregou (EC resetou / outro app mexeu) -> reaplica em silencio
        try { Set-Modo $alvo } catch { }
        $real = Get-Modos
        $ok = ($null -ne $real) -and ($real.Cpu -eq $exp.Cpu) -and ($real.Gpu -eq $exp.Gpu)
        if ($ok -and $alvo -eq 'max') { $ok = Test-Maximo }
        # Avanca so quando tentou: atualizar a cada tick adiava para sempre.
        $script:ReaplicarApos = (Get-Date).AddSeconds(5)
    }

    if (-not $ok) {
        # Enquanto continuar divergente, so tenta de novo a cada 5s. Se o firmware
        # esta RECUSANDO de verdade, reescrever 1x/s nao convence ninguem - so
        # castiga o provedor WMI e some com a diferenca entre 'escorregou uma vez'
        # e 'esta recusando ha dez minutos'. Volta pro imediato assim que der certo.
        $tray.Icon = $ICO.erro
        # NotifyIcon.Text estoura em 63 caracteres - mensagem curta de proposito.
        $tray.Text = if ($null -eq $real) { "Cooler: nao consegui ler o hardware" }
                     else { "Cooler: $alvo nao confirmado (modo ou velocidade)" }
    } else {
        $script:ReaplicarApos = [datetime]::MinValue
        $tray.Icon = $ICO[$alvo]
        $tray.Text = switch ($alvo) {
            'max'   { "Cooler LIGADO - CPU 100% + GPU 100%" }
            'turbo' { "Cooler TURBO (firmware)" }
            'auto'  { "Cooler automatico" }
        }
    }
    foreach ($k in 'max','turbo','auto') { $menuItens[$k].Checked = ($alvo -eq $k) }
}

# ---- menu do botao direito -------------------------------------------------
$menu = New-Object System.Windows.Forms.ContextMenuStrip
$menuItens = @{}
$menuItens['max']   = $menu.Items.Add("Ligado - CPU 100% + GPU 100%")
$menuItens['turbo'] = $menu.Items.Add("Turbo (firmware)")
$menuItens['auto']  = $menu.Items.Add("Automatico")
$menuItens['max'].Add_Click({   Aplica 'max' })
$menuItens['turbo'].Add_Click({ Aplica 'turbo' })
$menuItens['auto'].Add_Click({  Aplica 'auto' })
$menu.Items.Add('-') | Out-Null
$menu.Items.Add("Sair").Add_Click({
    $tray.Visible = $false
    $hk.Dispose()
    [System.Windows.Forms.Application]::Exit()
})
$tray.ContextMenuStrip = $menu

# ---- clique esquerdo alterna ligado <-> automatico -------------------------
function Alterna {
    if ($script:Desejado -eq 'auto') { Aplica 'max' } else { Aplica 'auto' }
}
$tray.Add_MouseClick({ if ($_.Button -eq [System.Windows.Forms.MouseButtons]::Left) { Alterna } })

# ---- atalho global Ctrl+Alt+F ---------------------------------------------
# MOD_ALT=1, MOD_CONTROL=2 -> 3.  VK da tecla F = 0x46
$hk = New-Object HotkeyWindow -ArgumentList ([uint32]3), ([uint32]0x46)
$hk.Add_Pressed({ Alterna })
if (-not $hk.Ok) {
    $tray.ShowBalloonTip(5000, "Cooler", "Ctrl+Alt+F ja esta em uso por outro app - use o icone.", 'Warning')
}

# ---- verificacao periodica -------------------------------------------------
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 1000
$timer.Add_Tick({ Atualiza })
$timer.Start()

# estado inicial: le o que o hardware ja esta fazendo, nao assume nada
$m = Get-Modos
$script:Desejado = if ($null -eq $m) { 'auto' } else { @{ 1 = 'auto'; 2 = 'turbo'; 3 = 'max' }[$m.Cpu] }
if (-not $script:Desejado) { $script:Desejado = 'auto' }
Atualiza

[System.Windows.Forms.Application]::Run()

