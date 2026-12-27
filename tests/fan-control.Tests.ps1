# Verificacoes focadas, sem acessar hardware nem iniciar a bandeja.
$ErrorActionPreference = 'Stop'
$repoPath = Split-Path $PSScriptRoot -Parent
function Assert($condition, [string]$message) {
    if (-not $condition) { throw $message }
}

foreach ($name in 'cooler.ps1', 'cooler-tray.ps1', 'recuperar-cooler.ps1') {
    $tokens = $null; $parseErrors = $null
    $null = [System.Management.Automation.Language.Parser]::ParseFile(
        (Join-Path $repoPath $name), [ref]$tokens, [ref]$parseErrors)
    Assert ($parseErrors.Count -eq 0) "Erro de sintaxe em ${name}: $parseErrors"
}

# Importa apenas funcoes, sem executar os pontos de entrada dos scripts.
$coreAst = [System.Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $repoPath 'cooler.ps1'), [ref]$null, [ref]$null)
foreach ($definition in $coreAst.FindAll({ param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst]
}, $false)) { . ([scriptblock]::Create($definition.Extent.Text)) }

function Get-Acer { [pscustomobject]@{ Mock = $true } }
function Invoke-CimMethod($InputObject, $MethodName, $Arguments) {
    switch ($MethodName) {
        'GetGamingFanBehavior' { @{gmOutput=[uint64]0xC300} }
        'GetGamingFanSpeed' {
            $percent = if ($Arguments.gmInput -eq 1) { 100 } else { 67 }
            @{gmOutput=[uint64]($percent -shl 8)}
        }
        default { @{gmOutput=[uint64]2} }
    }
}
$state = Get-Status
Assert ($state.CPU -eq 'CUSTOM' -and $state.GPU -eq 'CUSTOM') 'Falhou a decodificacao dos modos.'
Assert ($state.CPUPercent -eq 100 -and $state.GPUPercent -eq 67) 'Perdeu a divergencia da segunda velocidade.'
$rejected = $false
try { Set-FanSpeed 0x6404 } catch { $rejected = $true }
Assert $rejected 'O setter ignorou a recusa do firmware.'

$trayAst = [System.Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $repoPath 'cooler-tray.ps1'), [ref]$null, [ref]$null)
foreach ($definition in $trayAst.FindAll({ param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst]
}, $false)) { . ([scriptblock]::Create($definition.Extent.Text)) }

# Uma instancia morta deve ser descartada e refeita na mesma chamada.
$script:AcerObj = [pscustomobject]@{ Bad = $true }
$script:instanceGets = 0
function Get-CimInstance { $script:instanceGets++; [pscustomobject]@{ Bad = $false } }
function Invoke-CimMethod($InputObject, $MethodName, $Arguments) {
    if ($InputObject.Bad) { throw 'Instancia expirada' }
    @{gmOutput=[uint64]0xC300}
}
$modes = Get-Modos
Assert ($modes.Cpu -eq 3 -and $script:instanceGets -eq 1) 'Nao recuperou a instancia expirada.'
$null = Get-Modos
Assert ($script:instanceGets -eq 1) 'Nao reutilizou a instancia valida.'

# CUSTOM + 67% deve ficar vermelho e tentar novamente apos o prazo.
function Invoke-Acer($metodo, $entrada) {
    if ($metodo -eq 'GetGamingFanBehavior') { return [uint64]0xC300 }
    if ($entrada -eq 1) { return [uint64]0x6400 }
    return [uint64]0x4300
}
Assert (-not (Test-Maximo)) 'CUSTOM com velocidade menor foi aceito como maximo.'
$script:attempts = 0
function Set-Modo($alvo) { $script:attempts++; throw 'Firmware recusou' }
$ESPERADO = @{max=@{Cpu=3;Gpu=3}}
$script:Desejado = 'max'
$script:ReaplicarApos = [datetime]::MinValue
$ICO = @{max='verde';erro='vermelho'}
$tray = [pscustomobject]@{Icon='';Text=''}
$menuItens = @{}
foreach ($key in 'max','turbo','auto') { $menuItens[$key] = [pscustomobject]@{Checked=$false} }
Atualiza
$deadline = $script:ReaplicarApos
Atualiza
Assert ($script:attempts -eq 1 -and $script:ReaplicarApos -eq $deadline) 'O tick adiou o prazo de nova tentativa.'
Assert ($tray.Icon -eq 'vermelho') 'A bandeja afirmou maximo sem confirmar 100%.'
$script:ReaplicarApos = (Get-Date).AddSeconds(-1)
Atualiza
Assert ($script:attempts -eq 2) 'A nova tentativa nunca aconteceu.'
Write-Output 'OK: sintaxe PS5.1, leitura das duas velocidades, recusa do firmware, cache expirado e nova tentativa.'
