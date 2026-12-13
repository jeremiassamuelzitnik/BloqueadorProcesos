#Requires -Version 5.1
<#
.SYNOPSIS
    Bloqueador de procesos: detiene de forma continua los procesos que elijas.

.DESCRIPTION
    Muestra los procesos en ejecución con su ubicación y permite marcar, uno por
    uno, cuáles se bloquean. Un "motor" en segundo plano revisa cada
    -IntervaloSegundos (2 s por defecto) y detiene los procesos bloqueados.

    La lista se guarda en %ProgramData%\BloqueadorProcesos\config.json, así que
    el bloqueo sigue vigente aunque cierres el menú o reinicies.

    Desde el menú (opción 5) se crea una tarea programada que arranca el motor
    con Windows, como SYSTEM y sin ventana.

    PARA AGREGAR UNA OPCIÓN AL MENÚ: escribí una función y sumá una línea en
    $script:MenuItems (sección "MENÚ", más abajo).

.PARAMETER Motor
    Ejecuta solo el motor, sin menú. Es lo que usa la tarea programada.

.PARAMETER IntervaloSegundos
    Cada cuántos segundos el motor revisa y detiene los procesos bloqueados.

.PARAMETER CarpetaDatos
    Carpeta donde se guardan la lista, el registro y la copia del script que usa
    la tarea programada. Solo administradores y SYSTEM pueden modificarla.

.PARAMETER NombreTarea
    Nombre de la tarea programada que arranca el motor con Windows.

.PARAMETER ProcesosProtegidos
    Procesos que nunca se pueden bloquear (detenerlos cuelga o reinicia Windows,
    o cierra este mismo programa).

.PARAMETER TamanoMaximoRegistro
    Tamaño a partir del cual registro.log se renombra a registro.log.old.

.PARAMETER NombreMutex
    Nombre del mutex que impide que corran dos motores a la vez.

.NOTES
    Versión : 1.0.1 (2026-12-13)  - corrige el error al desbloquear
    Autor   : <completar>
    Requiere: Windows 10/11, Windows PowerShell 5.1, permisos de administrador.
              Sin módulos externos (usa ScheduledTasks y CIM, incluidos en Windows).

    Códigos de salida:
        0      Correcto
        10000  No se obtuvieron permisos de administrador
        10001  Ya hay otro motor en ejecución
        10002  Error fatal del motor
        10003  Error inesperado del menú

.EXAMPLE
    .\BloqueadorProcesos.ps1
    Abre el menú (pide permisos de administrador si hace falta).

.EXAMPLE
    .\BloqueadorProcesos.ps1 -WhatIf
    Modo simulación: el menú funciona igual, pero el motor solo anota en el
    registro lo que detendría y no se crea ni se quita la tarea programada.

.EXAMPLE
    .\BloqueadorProcesos.ps1 -Motor
    Ejecuta solo el motor (sin menú).
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [switch]$Motor,

    [ValidateRange(1, 3600)]
    [int]$IntervaloSegundos = 2,

    [ValidateNotNullOrEmpty()]
    [string]$CarpetaDatos = (Join-Path $env:ProgramData 'BloqueadorProcesos'),

    [ValidatePattern('^[\w\-\. ]+$')]
    [string]$NombreTarea = 'BloqueadorProcesos',

    [ValidateNotNull()]
    [string[]]$ProcesosProtegidos = @(
        'Idle', 'System', 'System Idle Process', 'Registry', 'Secure System', 'Memory Compression',
        'smss', 'csrss', 'wininit', 'winlogon', 'services', 'lsass', 'LsaIso', 'svchost',
        'fontdrvhost', 'dwm', 'explorer', 'sihost', 'conhost', 'WmiPrvSE', 'MsMpEng',
        'powershell', 'pwsh'
    ),

    [ValidateRange(65536, 104857600)]
    [int]$TamanoMaximoRegistro = 1048576,

    [ValidateNotNullOrEmpty()]
    [string]$NombreMutex = 'Global\BloqueadorProcesos_Motor'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ================================================================== CONSTANTES
$CarpetaDatos = $CarpetaDatos.TrimEnd('\')

$script:Version             = '1.0.1'
$script:Simulacion          = [bool]$WhatIfPreference
$script:RutaEsteScript      = $PSCommandPath
$script:RutaConfig          = Join-Path $CarpetaDatos 'config.json'
$script:RutaRegistro        = Join-Path $CarpetaDatos 'registro.log'
$script:RutaLatido          = Join-Path $CarpetaDatos 'motor.estado'
$script:RutaDetener         = Join-Path $CarpetaDatos 'motor.detener'
$script:RutaScriptInstalado = Join-Path $CarpetaDatos 'BloqueadorProcesos.ps1'
$script:PowerShellExe       = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$script:Utf8                = New-Object System.Text.UTF8Encoding($true)
$script:Utf8SinBom          = New-Object System.Text.UTF8Encoding($false)
$script:Ancho               = 58      # ancho interior de la caja del menú
$script:CodigoSalida        = 0
$script:UltimoEstadoMotor   = $null
$script:TareaActual         = $null

# ======================================================================== MENÚ
# Cada línea es una opción del menú principal.
#   Seccion : título del grupo (los grupos salen en el orden en que aparecen).
#   Tecla   : lo que hay que escribir para elegirla.
#   Texto   : texto fijo, o un bloque { } que se evalúa cada vez que se dibuja.
#   Accion  : lo que se ejecuta.
# Para agregar una opción: escribí la función y sumá una línea acá.
$script:MenuItems = @(
    [pscustomobject]@{ Seccion = 'PROCESOS';     Tecla = '1'; Texto = 'Ver procesos en ejecución y bloquear';    Accion = { Show-Procesos } }
    [pscustomobject]@{ Seccion = 'PROCESOS';     Tecla = '2'; Texto = 'Ver lista de bloqueados / desbloquear';   Accion = { Show-Bloqueados } }
    [pscustomobject]@{ Seccion = 'PROCESOS';     Tecla = '3'; Texto = 'Agregar proceso a mano (nombre o ruta)';  Accion = { Add-ProcesoManual } }
    [pscustomobject]@{ Seccion = 'MOTOR';        Tecla = '4'; Texto = 'Iniciar / pausar / detener';              Accion = { Show-Motor } }
    [pscustomobject]@{ Seccion = 'MOTOR';        Tecla = '5'; Texto = { 'Arrancar con Windows  (ahora: {0})' -f $(if ($script:TareaActual) { 'SÍ' } else { 'NO' }) }; Accion = { Switch-Autoarranque } }
    [pscustomobject]@{ Seccion = 'HERRAMIENTAS'; Tecla = '6'; Texto = 'Ver registro de procesos detenidos';      Accion = { Show-Registro } }
    [pscustomobject]@{ Seccion = 'HERRAMIENTAS'; Tecla = '7'; Texto = 'Exportar / importar lista';               Accion = { Show-ExportarImportar } }
)

# ================================================================== UTILIDADES
function Get-Prop {
    param($Objeto, [string]$Nombre, $PorDefecto = $null)
    if ($null -ne $Objeto -and $Objeto.PSObject.Properties[$Nombre]) {
        return $Objeto.PSObject.Properties[$Nombre].Value
    }
    return $PorDefecto
}

function Test-Contiene {
    param([string]$Texto, [string]$Buscar)
    if ([string]::IsNullOrEmpty($Texto) -or [string]::IsNullOrEmpty($Buscar)) { return $false }
    return ($Texto.IndexOf($Buscar, [StringComparison]::OrdinalIgnoreCase) -ge 0)
}

function Test-NombreValido {
    # Rechaza comodines (* ? [ ]): Get-Process -Name los interpreta como patrón
    # y "*" detendría todos los procesos.
    param([string]$Nombre)
    if ([string]::IsNullOrWhiteSpace($Nombre)) { return $false }
    if ($Nombre.Length -gt 200) { return $false }
    return ($Nombre -notmatch '[\*\?\[\]\\/:"<>|]')
}

function Test-Protegido {
    param([string]$Nombre)
    return ($ProcesosProtegidos -contains $Nombre)
}

function ConvertTo-NombreProceso {
    param([string]$Texto)
    $t = $Texto.Trim().Trim('"')
    if ($t -match '[\\/]') { $t = [IO.Path]::GetFileName($t) }
    return ($t -replace '\.exe$', '')
}

function Test-Administrador {
    $p = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# ==================================================================== ARCHIVOS
function Remove-ArchivoSiExiste {
    param([string]$Ruta)
    try { if ([IO.File]::Exists($Ruta)) { [IO.File]::Delete($Ruta) } } catch { }
}

function Read-TextoCompartido {
    # Lee aunque otro proceso (el motor) tenga el archivo abierto.
    param([string]$Ruta)
    $fs = New-Object IO.FileStream($Ruta, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]'ReadWrite, Delete')
    try {
        $sr = New-Object IO.StreamReader($fs, $true)
        try { return $sr.ReadToEnd() } finally { $sr.Dispose() }
    } finally { $fs.Dispose() }
}

function Write-ArchivoSeguro {
    # Escribe en un temporal y lo reemplaza de una vez, para que el motor nunca
    # lea un archivo a medio escribir. El temporal se borra si algo falla.
    param([string]$Ruta, [string]$Texto)
    $tmp = "$Ruta.tmp"
    try {
        [IO.File]::WriteAllText($tmp, $Texto, $script:Utf8SinBom)
        for ($i = 1; $i -le 10; $i++) {
            try {
                if ([IO.File]::Exists($Ruta)) { [IO.File]::Replace($tmp, $Ruta, [NullString]::Value) }
                else { [IO.File]::Move($tmp, $Ruta) }
                return
            } catch {
                if ($i -eq 10) { throw }
                Start-Sleep -Milliseconds 100
            }
        }
    } finally {
        Remove-ArchivoSiExiste $tmp
    }
}

function Write-Registro {
    # Solo nombre, PID y ruta: nunca líneas de comando (pueden tener datos sensibles).
    param([string]$Tipo, [string]$Mensaje)
    $linea = '{0}  {1,-9} {2}{3}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Tipo, $Mensaje, [Environment]::NewLine
    for ($i = 0; $i -lt 3; $i++) {
        try {
            $fi = New-Object IO.FileInfo $script:RutaRegistro
            if ($fi.Exists -and $fi.Length -gt $TamanoMaximoRegistro) {
                [IO.File]::Copy($script:RutaRegistro, "$($script:RutaRegistro).old", $true)
                [IO.File]::Delete($script:RutaRegistro)
            }
            [IO.File]::AppendAllText($script:RutaRegistro, $linea, $script:Utf8)
            return
        } catch {
            Start-Sleep -Milliseconds 50
        }
    }
}

function Initialize-Carpeta {
    [void][IO.Directory]::CreateDirectory($CarpetaDatos)
    # La tarea corre como SYSTEM y ejecuta el script de esta carpeta, así que
    # solo administradores y SYSTEM pueden modificarla. SIDs = no depende del idioma.
    & icacls.exe $CarpetaDatos /inheritance:r /grant:r '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-545:(OI)(CI)RX' /Q | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Write-Registro 'AVISO' ('No se pudieron ajustar los permisos de {0} (icacls {1}).' -f $CarpetaDatos, $LASTEXITCODE)
    }
}

function Install-Script {
    # Copia este script a la carpeta de datos: la tarea y el motor usan esa copia,
    # así no se rompen si movés o borrás el original.
    [void][IO.Directory]::CreateDirectory($CarpetaDatos)
    $origen  = [IO.Path]::GetFullPath($script:RutaEsteScript)
    $destino = [IO.Path]::GetFullPath($script:RutaScriptInstalado)
    if (-not [string]::Equals($origen, $destino, [StringComparison]::OrdinalIgnoreCase)) {
        [IO.File]::Copy($origen, $destino, $true)
    }
    $WhatIfPreference = $false   # solo en esta función: copiar el script no es una acción destructiva
    try { Unblock-File -LiteralPath $destino -ErrorAction Stop } catch { }
    return $destino
}

# =============================================================== CONFIGURACIÓN
function New-Entrada {
    param([string]$Nombre, [string]$Ruta = '', [string]$Agregado = (Get-Date -Format 'yyyy-MM-dd HH:mm'))
    [pscustomobject]@{ Nombre = $Nombre; Ruta = $Ruta; Agregado = $Agregado }
}

function ConvertTo-ListaEntradas {
    param($Datos)
    foreach ($b in @($Datos)) {
        $n = [string](Get-Prop $b 'Nombre' '')
        if (-not (Test-NombreValido $n)) { continue }
        New-Entrada -Nombre $n -Ruta ([string](Get-Prop $b 'Ruta' '')) -Agregado ([string](Get-Prop $b 'Agregado' ''))
    }
}

function Read-Config {
    $cfg = [pscustomobject]@{ Pausado = $false; Bloqueados = @() }
    if (-not [IO.File]::Exists($script:RutaConfig)) { return $cfg }
    $texto = Read-TextoCompartido $script:RutaConfig
    if ([string]::IsNullOrWhiteSpace($texto)) { return $cfg }
    $json = $texto | ConvertFrom-Json
    $cfg.Pausado    = [bool](Get-Prop $json 'Pausado' $false)
    $cfg.Bloqueados = @(ConvertTo-ListaEntradas (Get-Prop $json 'Bloqueados' $null))
    return $cfg
}

function Save-Config {
    param($Config)
    $datos = [pscustomobject]@{
        Version    = 1
        Pausado    = [bool]$Config.Pausado
        Bloqueados = [object[]]@($Config.Bloqueados)
    }
    Write-ArchivoSeguro $script:RutaConfig (ConvertTo-Json -InputObject $datos -Depth 5)
}

function Test-Bloqueado {
    param($Config, [string]$Nombre)
    return (@($Config.Bloqueados | Where-Object { $_.Nombre -eq $Nombre }).Count -gt 0)
}

# ======================================================================= MOTOR
function Get-MarcaConfig {
    $fi = New-Object IO.FileInfo $script:RutaConfig
    if (-not $fi.Exists) { return 'sin-config' }
    return ('{0}|{1}' -f $fi.LastWriteTimeUtc.Ticks, $fi.Length)
}

function Write-Latido {
    # Estado|PID|Usuario|Simulación|Intervalo. El menú sabe que el motor está
    # vivo porque este archivo se actualiza en cada ciclo.
    param([string]$Estado)
    try {
        $txt = '{0}|{1}|{2}|{3}|{4}' -f $Estado, $PID, [Environment]::UserName, [int]$script:Simulacion, $IntervaloSegundos
        [IO.File]::WriteAllText($script:RutaLatido, $txt, $script:Utf8SinBom)
    } catch { }
}

function Invoke-Ciclo {
    param($Config, [hashtable]$Avisados)
    $nombres = @($Config.Bloqueados | ForEach-Object { $_.Nombre } |
                 Where-Object { (Test-NombreValido $_) -and -not (Test-Protegido $_) })
    if ($nombres.Count -eq 0) { return }

    $permitidos = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($n in $nombres) { [void]$permitidos.Add($n) }
    if ($Avisados.Count -gt 500) { $Avisados.Clear() }

    foreach ($p in @(Get-Process -Name $nombres -ErrorAction Ignore)) {
        # Doble control: el nombre tiene que coincidir exacto.
        if ($p.Id -eq $PID -or -not $permitidos.Contains($p.ProcessName)) { continue }

        $ruta = ''
        try { if ($p.Path) { $ruta = [string]$p.Path } } catch { }
        $detalle = '{0} (PID {1})  {2}' -f $p.ProcessName, $p.Id, $ruta

        if ($script:Simulacion) {
            if (-not $Avisados.ContainsKey($p.Id)) {
                $Avisados[$p.Id] = $true
                Write-Registro 'SIMULADO' $detalle
            }
            continue
        }

        try {
            Stop-Process -Id $p.Id -Force -ErrorAction Stop
            Write-Registro 'DETENIDO' $detalle
        } catch {
            if (-not (Get-Process -Id $p.Id -ErrorAction Ignore)) { continue }   # ya se había cerrado
            if (-not $Avisados.ContainsKey($p.Id)) {
                $Avisados[$p.Id] = $true
                Write-Registro 'ERROR' ('No se pudo detener {0}: {1}' -f $detalle, $_.Exception.Message)
            }
        }
    }
}

function Invoke-Motor {
    $creado = $false
    $mutex  = $null
    try {
        try {
            $mutex = New-Object System.Threading.Mutex($true, $NombreMutex, [ref]$creado)
        } catch {
            # Sin permiso para abrirlo = lo creó otro usuario (p. ej. SYSTEM): ya hay un motor.
            if ($_.Exception.GetBaseException() -is [System.UnauthorizedAccessException]) { $creado = $false }
            else { throw }
        }

        if (-not $creado) {
            Write-Registro 'MOTOR' ('Ya hay otro motor en ejecución; esta instancia (PID {0}) se cierra.' -f $PID)
            $script:CodigoSalida = 10001
            return
        }

        [void][IO.Directory]::CreateDirectory($CarpetaDatos)
        Remove-ArchivoSiExiste $script:RutaDetener
        $modo = ''
        if ($script:Simulacion) { $modo = ', SIMULACIÓN' }
        Write-Registro 'MOTOR' ('Iniciado: PID {0}, usuario {1}, cada {2} s{3}.' -f $PID, [Environment]::UserName, $IntervaloSegundos, $modo)

        $cfg      = Read-Config
        $marca    = Get-MarcaConfig
        $avisados = @{}
        $estado   = 'ACTIVO'
        if ($cfg.Pausado) { $estado = 'PAUSADO' }
        Write-Latido $estado

        while ($true) {
            if ([IO.File]::Exists($script:RutaDetener)) {
                Remove-ArchivoSiExiste $script:RutaDetener
                Write-Registro 'MOTOR' 'Detenido desde el menú.'
                break
            }

            # Relee la lista solo si el archivo cambió.
            $nueva = Get-MarcaConfig
            if ($nueva -ne $marca) {
                $marca = $nueva
                try { $cfg = Read-Config }
                catch { Write-Registro 'ERROR' ('No se pudo leer la lista; se sigue usando la anterior: {0}' -f $_.Exception.Message) }
            }

            if (-not $cfg.Pausado) {
                try { Invoke-Ciclo -Config $cfg -Avisados $avisados }
                catch { Write-Registro 'ERROR' ('Ciclo: {0}' -f $_.Exception.Message) }
            }

            $estado = 'ACTIVO'
            if ($cfg.Pausado) { $estado = 'PAUSADO' }
            Write-Latido $estado
            Start-Sleep -Seconds $IntervaloSegundos
        }
    } catch {
        Write-Registro 'ERROR' ('Fallo del motor: {0}' -f $_.Exception.Message)
        $script:CodigoSalida = 10002
    } finally {
        if ($creado) { Remove-ArchivoSiExiste $script:RutaLatido }
        if ($null -ne $mutex) {
            if ($creado) { try { $mutex.ReleaseMutex() } catch { } }
            $mutex.Dispose()
        }
    }
}

function Get-EstadoMotor {
    $r = [pscustomobject]@{ Activo = $false; Estado = 'DETENIDO'; IdProceso = 0; Usuario = ''; Simulacion = $false; Intervalo = $IntervaloSegundos }
    try {
        $fi = New-Object IO.FileInfo $script:RutaLatido
        if (-not $fi.Exists) { return $r }
        # Si justo se está reescribiendo puede leerse vacío: se reintenta una vez.
        $partes = @()
        for ($i = 0; $i -lt 2 -and $partes.Count -lt 5; $i++) {
            if ($i -gt 0) { Start-Sleep -Milliseconds 150 }
            $partes = @((Read-TextoCompartido $script:RutaLatido).Trim() -split '\|')
        }
        if ($partes.Count -lt 5) { return $r }
        $intervalo = [int]$partes[4]
        if (((Get-Date) - $fi.LastWriteTime).TotalSeconds -gt [Math]::Max(6, $intervalo * 3)) { return $r }
        $r.Activo     = $true
        $r.Estado     = $partes[0]
        $r.IdProceso  = [int]$partes[1]
        $r.Usuario    = $partes[2]
        $r.Simulacion = ($partes[3] -eq '1')
        $r.Intervalo  = $intervalo
    } catch { }
    return $r
}

function Wait-Motor {
    param([scriptblock]$Condicion, [int]$Segundos = 10)
    $fin = (Get-Date).AddSeconds($Segundos)
    while ((Get-Date) -lt $fin) {
        if (& $Condicion (Get-EstadoMotor)) { return $true }
        Start-Sleep -Milliseconds 500
    }
    return $false
}

function Get-ArgumentosMotor {
    param([string]$RutaScript)
    $a = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Motor -IntervaloSegundos {1} -CarpetaDatos "{2}"' -f $RutaScript, $IntervaloSegundos, $CarpetaDatos
    if ($script:Simulacion) { $a += ' -WhatIf' }
    return $a
}

function Start-MotorAhora {
    param($Tarea)
    $WhatIfPreference = $false   # en simulación el motor se inicia igual (con -WhatIf propio)
    $cfg = Read-Config
    if ($cfg.Pausado) { $cfg.Pausado = $false; Save-Config $cfg }

    if ($Tarea -and -not $script:Simulacion) {
        Start-ScheduledTask -TaskName $NombreTarea | Out-Null
        $como = 'con la tarea programada (SYSTEM)'
    } else {
        $rutaScript = Install-Script
        Start-Process -FilePath $script:PowerShellExe -ArgumentList (Get-ArgumentosMotor $rutaScript) -WindowStyle Hidden | Out-Null
        $como = 'en segundo plano con tu usuario'
    }

    if (Wait-Motor -Condicion { param($m) $m.Activo } -Segundos 10) {
        return "Motor iniciado $como."
    }
    return 'El motor no respondió. Revisá el registro (opción 6).'
}

function Stop-MotorAhora {
    [IO.File]::WriteAllText($script:RutaDetener, (Get-Date -Format 'o'), $script:Utf8SinBom)
    if (Wait-Motor -Condicion { param($m) -not $m.Activo } -Segundos ($IntervaloSegundos * 2 + 5)) {
        return 'Motor detenido. Los procesos bloqueados ya no se detienen.'
    }
    return 'El motor no respondió al pedido de detención. Revisá el registro (opción 6).'
}

function Set-Pausa {
    param([bool]$Pausar)
    $cfg = Read-Config
    $cfg.Pausado = $Pausar
    Save-Config $cfg
    if ($Pausar) {
        Write-Registro 'MOTOR' 'Pausado desde el menú.'
        [void](Wait-Motor -Condicion { param($m) $m.Estado -eq 'PAUSADO' } -Segundos ($IntervaloSegundos + 4))
        return 'Motor en pausa: sigue corriendo, pero no detiene nada.'
    }
    Write-Registro 'MOTOR' 'Reanudado desde el menú.'
    [void](Wait-Motor -Condicion { param($m) $m.Estado -eq 'ACTIVO' } -Segundos ($IntervaloSegundos + 4))
    return 'Motor reanudado.'
}

# ============================================================ TAREA PROGRAMADA
function Get-Tarea {
    try { return (Get-ScheduledTask -TaskName $NombreTarea -ErrorAction Stop) } catch { return $null }
}

function Register-Tarea {
    $rutaScript = Install-Script
    $accion     = New-ScheduledTaskAction -Execute $script:PowerShellExe -Argument (Get-ArgumentosMotor $rutaScript)
    $disparador = New-ScheduledTaskTrigger -AtStartup
    # 'SYSTEM' es el nombre de la cuenta LocalSystem y es igual en todos los idiomas.
    $principal  = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $ajustes    = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
                    -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) `
                    -MultipleInstances IgnoreNew
    Register-ScheduledTask -TaskName $NombreTarea -TaskPath '\' -Action $accion -Trigger $disparador `
        -Principal $principal -Settings $ajustes -Force `
        -Description 'Bloqueador de procesos: detiene los procesos de la lista cada pocos segundos.' | Out-Null
}

# ================================================================== PANTALLA
function Get-AnchoConsola {
    try { return [Math]::Max(80, $Host.UI.RawUI.WindowSize.Width - 1) } catch { return 119 }
}

function Get-AltoConsola {
    try { return [Math]::Max(20, $Host.UI.RawUI.WindowSize.Height) } catch { return 30 }
}

function Format-Corto {
    param([string]$Texto, [int]$Max)
    if ($Max -lt 4) { $Max = 4 }
    if ($Texto.Length -le $Max) { return $Texto }
    return ($Texto.Substring(0, $Max - 3) + '...')
}

function Write-LineaCaja {
    param([string]$Texto = '', [ConsoleColor]$Color = [ConsoleColor]::Gray)
    $interior = $script:Ancho - 2
    Write-Host '║  ' -NoNewline -ForegroundColor Cyan
    Write-Host (Format-Corto $Texto $interior).PadRight($interior) -NoNewline -ForegroundColor $Color
    Write-Host '║' -ForegroundColor Cyan
}

function Write-Dato {
    param([string]$Etiqueta, [string]$Valor)
    Write-Host ('  {0,-13}' -f $Etiqueta) -NoNewline -ForegroundColor DarkCyan
    Write-Host $Valor
}

function Write-Mensaje {
    param([string]$Texto)
    if (-not [string]::IsNullOrWhiteSpace($Texto)) {
        Write-Host ''
        foreach ($l in ($Texto.TrimEnd() -split "`n")) { Write-Host ('  ' + $l) -ForegroundColor Yellow }
    }
}

function Wait-Enter {
    Write-Host ''
    [void](Read-Host '  Enter para continuar')
}

function Read-Opcion {
    param([string]$Texto = '  Opción')
    return ([string](Read-Host $Texto)).Trim().ToUpper()
}

function Read-Confirmacion {
    param([string]$Pregunta)
    $r = Read-Opcion ($Pregunta + ' (S/N)')
    return ($r -eq 'S' -or $r -eq 'SI' -or $r -eq 'SÍ')
}

function Show-Encabezado {
    param([string]$Subtitulo = '', [switch]$Abierto)
    $m = Get-EstadoMotor
    $script:UltimoEstadoMotor = $m
    try { $cantidad = [string]@((Read-Config).Bloqueados).Count } catch { $cantidad = '? (config.json dañado)' }
    $borde = '═' * $script:Ancho

    Clear-Host
    Write-Host "╔$borde╗" -ForegroundColor Cyan

    $titulo = 'BLOQUEADOR DE PROCESOS'
    $ver    = 'v' + $script:Version
    Write-LineaCaja ($titulo + (' ' * ($script:Ancho - 2 - $titulo.Length - $ver.Length)) + $ver) White

    $color = switch ($m.Estado) { 'ACTIVO' { 'Green' } 'PAUSADO' { 'Yellow' } default { 'Red' } }
    $txtMotor = 'Motor: ' + $m.Estado
    if ($m.Activo) { $txtMotor += ' (cada {0} s)' -f $m.Intervalo }
    if ($m.Simulacion) { $txtMotor += ' [sim]' }
    Write-LineaCaja ($txtMotor.PadRight(35) + 'Bloqueados: ' + $cantidad) $color

    if ($script:Simulacion) { Write-LineaCaja 'MODO SIMULACIÓN: no se detiene ningún proceso' Yellow }

    Write-Host "╠$borde╣" -ForegroundColor Cyan
    if ($Subtitulo) { Write-LineaCaja $Subtitulo White }
    if (-not $Abierto) { Write-Host "╚$borde╝" -ForegroundColor Cyan }
}

# ============================================================ MENÚ PRINCIPAL
function Show-MenuPrincipal {
    $script:TareaActual = Get-Tarea
    Show-Encabezado -Abierto
    $secciones = @($script:MenuItems | ForEach-Object { $_.Seccion } | Select-Object -Unique)
    foreach ($s in $secciones) {
        Write-LineaCaja $s White
        foreach ($item in @($script:MenuItems | Where-Object { $_.Seccion -eq $s })) {
            $texto = $item.Texto
            if ($texto -is [scriptblock]) { $texto = [string](& $texto) }
            Write-LineaCaja (' [{0}] {1}' -f $item.Tecla, $texto)
        }
        Write-LineaCaja ''
    }
    Write-LineaCaja ' [0] Salir'
    Write-Host ('╚' + ('═' * $script:Ancho) + '╝') -ForegroundColor Cyan
}

function Start-Menu {
    try { $Host.UI.RawUI.WindowTitle = 'Bloqueador de procesos' } catch { }
    while ($true) {
        Show-MenuPrincipal
        $op = Read-Opcion
        if ($op -eq '0') { return }
        $item = $script:MenuItems | Where-Object { $_.Tecla -eq $op } | Select-Object -First 1
        if ($null -eq $item) { continue }
        try {
            & $item.Accion
        } catch {
            Write-Host ''
            Write-Host ('  Error: {0}' -f $_.Exception.Message) -ForegroundColor Red
            Write-Registro 'ERROR' ('Menú, opción {0}: {1}' -f $op, $_.Exception.Message)
            Wait-Enter
        }
    }
}

# ================================================== 1. PROCESOS EN EJECUCIÓN
function Get-ListaProcesos {
    $todos  = @(Get-CimInstance -ClassName Win32_Process -Property Name, ProcessId, ExecutablePath)
    $grupos = $todos | Group-Object -Property { [IO.Path]::GetFileNameWithoutExtension([string]$_.Name) }
    $lista = foreach ($g in $grupos) {
        $ruta = ''
        foreach ($p in $g.Group) { if ($p.ExecutablePath) { $ruta = [string]$p.ExecutablePath; break } }
        [pscustomobject]@{
            Nombre     = $g.Name
            Instancias = $g.Count
            PIDs       = @($g.Group | ForEach-Object { [int]$_.ProcessId })
            Ruta       = $ruta
        }
    }
    return @($lista | Sort-Object Nombre)
}

function Switch-Bloqueo {
    param([string]$Nombre, [string]$Ruta = '')
    if (-not (Test-NombreValido $Nombre)) { return "'$Nombre' no es un nombre de proceso válido." }
    if (Test-Protegido $Nombre) { return "$Nombre está protegido: detenerlo puede colgar o reiniciar Windows." }

    $cfg = Read-Config
    if (Test-Bloqueado $cfg $Nombre) {
        $cfg.Bloqueados = @($cfg.Bloqueados | Where-Object { $_.Nombre -ne $Nombre })
        Save-Config $cfg
        Write-Registro 'QUITADO' $Nombre
        return "Desbloqueado: $Nombre"
    }

    $cfg.Bloqueados = @($cfg.Bloqueados) + @(New-Entrada -Nombre $Nombre -Ruta $Ruta)
    Save-Config $cfg
    Write-Registro 'AGREGADO' ('{0}  {1}' -f $Nombre, $Ruta)
    if ((Get-EstadoMotor).Estado -eq 'ACTIVO') { return "Bloqueado: $Nombre (se detiene en el próximo ciclo)" }
    return "Bloqueado: $Nombre. Ojo: el motor no está activo, activalo con la opción 4."
}

function Show-Procesos {
    Write-Host ''
    Write-Host '  Leyendo procesos...' -ForegroundColor DarkGray
    $lista   = @(Get-ListaProcesos)
    $filtro  = ''
    $pagina  = 0
    $mensaje = ''

    while ($true) {
        $vista = @($lista)
        if ($filtro) { $vista = @($lista | Where-Object { (Test-Contiene $_.Nombre $filtro) -or (Test-Contiene $_.Ruta $filtro) }) }
        $tam     = [Math]::Max(5, (Get-AltoConsola) - 18)
        $paginas = [Math]::Max(1, [int][Math]::Ceiling($vista.Count / $tam))
        if ($pagina -ge $paginas) { $pagina = $paginas - 1 }
        $desde = $pagina * $tam
        $hasta = [Math]::Min($vista.Count, $desde + $tam)

        Show-Encabezado 'PROCESOS EN EJECUCIÓN'
        $cfg   = Read-Config
        $wRuta = [Math]::Max(20, (Get-AnchoConsola) - 53)
        $fmt   = '{0,4}  {1,-11}  {2,-26}  {3,4}  {4}'
        Write-Host ''
        Write-Host ($fmt -f '#', 'Estado', 'Proceso', 'Inst', 'Ubicación') -ForegroundColor DarkCyan
        for ($i = $desde; $i -lt $hasta; $i++) {
            $p = $vista[$i]
            if (Test-Protegido $p.Nombre)        { $est = '[PROTEGIDO]'; $color = 'DarkGray' }
            elseif (Test-Bloqueado $cfg $p.Nombre) { $est = '[BLOQUEADO]'; $color = 'Red' }
            else                                 { $est = '';            $color = 'Gray' }
            $ruta = $p.Ruta
            if (-not $ruta) { $ruta = '-' }
            Write-Host ($fmt -f ($i + 1), $est, (Format-Corto $p.Nombre 26), $p.Instancias, (Format-Corto $ruta $wRuta)) -ForegroundColor $color
        }

        Write-Host ''
        $infoFiltro = ''
        if ($filtro) { $infoFiltro = "  ·  filtro: '$filtro'" }
        Write-Host ('  Página {0} de {1}  ·  {2} procesos{3}' -f ($pagina + 1), $paginas, $vista.Count, $infoFiltro) -ForegroundColor DarkGray
        Write-Host '  Número = bloquear/desbloquear (varios: 1,4,7)   D# = detalle (ej. D3)   F = filtrar' -ForegroundColor Cyan
        Write-Host '  R = refrescar   S = siguiente página   A = página anterior   V = volver' -ForegroundColor Cyan
        Write-Mensaje $mensaje
        $mensaje = ''

        $entrada = Read-Opcion
        switch -Regex ($entrada) {
            '^$'  { break }
            '^V$' { return }
            '^R$' { $lista = @(Get-ListaProcesos); break }
            '^S$' { if ($pagina -lt $paginas - 1) { $pagina++ }; break }
            '^A$' { if ($pagina -gt 0) { $pagina-- }; break }
            '^F$' {
                $filtro = ([string](Read-Host '  Texto a buscar en nombre o ubicación (vacío = sin filtro)')).Trim()
                $pagina = 0
                break
            }
            '^D\s*(\d{1,5})$' {
                $n = [int]$Matches[1]
                if ($n -ge 1 -and $n -le $vista.Count) { Show-Detalle $vista[$n - 1] }
                else { $mensaje = "No existe el número $n." }
                break
            }
            '^[\d,\s]+$' {
                foreach ($t in @($entrada -split '[,\s]+' | Where-Object { $_ -ne '' })) {
                    if ($t -notmatch '^\d{1,5}$') { $mensaje += "Número no válido: $t`n"; continue }
                    $n = [int]$t
                    if ($n -ge 1 -and $n -le $vista.Count) {
                        $p = $vista[$n - 1]
                        $mensaje += (Switch-Bloqueo -Nombre $p.Nombre -Ruta $p.Ruta) + "`n"
                    } else {
                        $mensaje += "No existe el número $n.`n"
                    }
                }
                break
            }
            default { $mensaje = 'Opción no válida.' }
        }
    }
}

function Test-TareaUsa {
    param($Tarea, [string]$Exe)
    foreach ($a in @($Tarea.Actions)) {
        if ($null -eq $a) { continue }
        $cmd = [string](Get-Prop $a 'Execute' '') + ' ' + [string](Get-Prop $a 'Arguments' '')
        if (Test-Contiene $cmd $Exe) { return $true }
    }
    return $false
}

function Show-Detalle {
    param($Proceso)
    $exe = '{0}.exe' -f $Proceso.Nombre
    while ($true) {
        Show-Encabezado ('DETALLE: {0}' -f $Proceso.Nombre)
        $cfg = Read-Config
        $estado = 'normal'
        if (Test-Protegido $Proceso.Nombre) { $estado = 'PROTEGIDO (no se puede bloquear)' }
        elseif (Test-Bloqueado $cfg $Proceso.Nombre) { $estado = 'BLOQUEADO' }
        $ruta = $Proceso.Ruta
        if (-not $ruta) { $ruta = '(sin acceso o proceso del sistema)' }

        Write-Host ''
        Write-Dato 'Proceso'    $exe
        Write-Dato 'Estado'     $estado
        Write-Dato 'Ubicación'  $ruta
        Write-Dato 'Instancias' ('{0}  (PID {1})' -f $Proceso.Instancias, ((@($Proceso.PIDs) | Select-Object -First 10) -join ', '))
        Write-Host ''
        Write-Host '  QUIÉN LO INICIA' -ForegroundColor White
        Write-Host '  Buscando...' -ForegroundColor DarkGray
        $encontrado = $false

        # Proceso padre y línea de comandos (solo en pantalla, nunca en el registro).
        foreach ($id in @(@($Proceso.PIDs) | Select-Object -First 3)) {
            $c = Get-CimInstance -ClassName Win32_Process -Filter ('ProcessId = {0}' -f $id) -ErrorAction Ignore
            if ($null -eq $c) { continue }
            $padre = Get-CimInstance -ClassName Win32_Process -Filter ('ProcessId = {0}' -f $c.ParentProcessId) -ErrorAction Ignore
            $nombrePadre = '(ya no existe)'
            if ($padre) { $nombrePadre = $padre.Name }
            Write-Dato ('PID {0}' -f $id) ('padre: {0} (PID {1})' -f $nombrePadre, $c.ParentProcessId)
            if ($c.CommandLine) { Write-Dato '' ('comando: ' + $c.CommandLine) }
        }

        # Servicios que lo ejecutan o lo alojan.
        $pids = @($Proceso.PIDs)
        $servicios = @(Get-CimInstance -ClassName Win32_Service -Property Name, DisplayName, PathName, ProcessId, State, StartMode -ErrorAction Ignore |
            Where-Object { ($_.ProcessId -ne 0 -and $pids -contains [int]$_.ProcessId) -or (Test-Contiene ([string]$_.PathName) $exe) })
        foreach ($s in $servicios) {
            $encontrado = $true
            Write-Dato 'Servicio' ('{0} ({1})  ·  inicio: {2}  ·  estado: {3}' -f $s.DisplayName, $s.Name, $s.StartMode, $s.State)
        }

        # Tareas programadas que lo ejecutan.
        foreach ($t in @(Get-ScheduledTask -ErrorAction Ignore | Where-Object { Test-TareaUsa $_ $exe })) {
            $encontrado = $true
            Write-Dato 'Tarea' ('{0}{1}  ·  estado: {2}' -f $t.TaskPath, $t.TaskName, $t.State)
        }

        # Claves Run del registro (inicio con Windows / con la sesión).
        $claves = @(
            'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run',
            'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run',
            'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
        )
        foreach ($clave in $claves) {
            $k = Get-Item -LiteralPath $clave -ErrorAction Ignore
            if ($null -eq $k) { continue }
            foreach ($valor in $k.GetValueNames()) {
                if (Test-Contiene ([string]$k.GetValue($valor)) $exe) {
                    $encontrado = $true
                    Write-Dato 'Inicio (Run)' ('{0}  ->  {1}' -f $clave, $valor)
                }
            }
        }

        if (-not $encontrado) {
            Write-Host '  No se encontró un servicio, tarea ni clave Run que lo inicie.' -ForegroundColor DarkGray
            Write-Host '  Puede lanzarlo otra aplicación: fijate en el proceso padre.' -ForegroundColor DarkGray
        }

        Write-Host ''
        Write-Host '  B = bloquear/desbloquear   V = volver' -ForegroundColor Cyan
        $op = Read-Opcion
        if ($op -eq 'V' -or $op -eq '') { return }
        if ($op -eq 'B') {
            Write-Mensaje (Switch-Bloqueo -Nombre $Proceso.Nombre -Ruta $Proceso.Ruta)
            Wait-Enter
            return
        }
    }
}

# ================================================================ 2. BLOQUEADOS
function Show-Bloqueados {
    $mensaje = ''
    while ($true) {
        Show-Encabezado 'LISTA DE BLOQUEADOS'
        $lista = @((Read-Config).Bloqueados)
        if ($lista.Count -eq 0) {
            Write-Mensaje $mensaje
            Write-Host ''
            Write-Host '  No hay procesos bloqueados. Agregalos con la opción 1 o 3.' -ForegroundColor DarkGray
            Wait-Enter
            return
        }

        $nombres = @($lista | ForEach-Object { $_.Nombre })
        $vivos   = @(Get-Process -Name $nombres -ErrorAction Ignore | ForEach-Object { $_.ProcessName } | Select-Object -Unique)
        $wRuta   = [Math]::Max(20, (Get-AnchoConsola) - 66)
        $fmt     = '{0,4}  {1,-26}  {2,-10}  {3,-16}  {4}'

        Write-Host ''
        Write-Host ($fmt -f '#', 'Proceso', 'Ahora', 'Agregado', 'Ubicación registrada') -ForegroundColor DarkCyan
        for ($i = 0; $i -lt $lista.Count; $i++) {
            $e = $lista[$i]
            $ahora = '-'
            $color = 'Gray'
            if ($vivos -contains $e.Nombre) { $ahora = 'corriendo'; $color = 'Yellow' }
            $ruta = $e.Ruta
            if (-not $ruta) { $ruta = '-' }
            Write-Host ($fmt -f ($i + 1), (Format-Corto $e.Nombre 26), $ahora, $e.Agregado, (Format-Corto $ruta $wRuta)) -ForegroundColor $color
        }

        Write-Host ''
        Write-Host '  "corriendo" = está abierto en este momento (el motor lo cierra en el próximo ciclo).' -ForegroundColor DarkGray
        Write-Host '  Número = desbloquear   V = volver' -ForegroundColor Cyan
        Write-Mensaje $mensaje
        $mensaje = ''

        $op = Read-Opcion
        if ($op -eq 'V') { return }
        if ($op -match '^\d{1,5}$') {
            $n = [int]$op
            if ($n -ge 1 -and $n -le $lista.Count) {
                $nombre = $lista[$n - 1].Nombre
                if (Read-Confirmacion ("  ¿Desbloquear ${nombre}?")) { $mensaje = Switch-Bloqueo -Nombre $nombre }
            } else {
                $mensaje = "No existe el número $n."
            }
        } elseif ($op -ne '') {
            $mensaje = 'Opción no válida.'
        }
    }
}

# ============================================================== 3. AGREGAR A MANO
function Add-ProcesoManual {
    Show-Encabezado 'AGREGAR PROCESO A MANO'
    Write-Host ''
    Write-Host '  Escribí el nombre (ej. OneDrive u OneDrive.exe) o la ruta completa del .exe.'
    Write-Host '  El bloqueo es por nombre: se detiene cualquier proceso que se llame así.' -ForegroundColor DarkGray
    Write-Host '  Enter vacío = volver.' -ForegroundColor DarkGray
    Write-Host ''
    $entrada = ([string](Read-Host '  Proceso')).Trim()
    if (-not $entrada) { return }

    $ruta = ''
    if ($entrada -match '[\\/]') {
        $ruta = $entrada.Trim('"')
        if (-not [IO.File]::Exists($ruta)) { Write-Mensaje 'Aviso: ese archivo no existe en este equipo; se bloquea igual por nombre.' }
    }
    $nombre = ConvertTo-NombreProceso $entrada

    if (Test-Bloqueado (Read-Config) $nombre) { Write-Mensaje "$nombre ya está bloqueado." }
    else { Write-Mensaje (Switch-Bloqueo -Nombre $nombre -Ruta $ruta) }
    Wait-Enter
}

# ===================================================================== 4. MOTOR
function Show-Motor {
    $mensaje = ''
    while ($true) {
        Show-Encabezado 'MOTOR'
        $m     = $script:UltimoEstadoMotor
        $tarea = Get-Tarea

        Write-Host ''
        if ($m.Activo) {
            Write-Dato 'Estado'     $m.Estado
            Write-Dato 'Proceso'    ('PID {0}, usuario {1}' -f $m.IdProceso, $m.Usuario)
            Write-Dato 'Frecuencia' ('cada {0} s' -f $m.Intervalo)
        } else {
            Write-Dato 'Estado' 'DETENIDO: no se está bloqueando nada.'
        }
        Write-Dato 'Con Windows' $(if ($tarea) { 'SÍ (tarea programada)' } else { 'NO (opción 5 del menú)' })
        Write-Host ''

        $opciones = [ordered]@{}
        if (-not $m.Activo)             { $opciones['1'] = 'Iniciar' }
        elseif ($m.Estado -eq 'PAUSADO') { $opciones['1'] = 'Reanudar'; $opciones['2'] = 'Detener (cierra el motor)' }
        else                            { $opciones['1'] = 'Pausar (sigue corriendo, pero no detiene nada)'; $opciones['2'] = 'Detener (cierra el motor)' }
        foreach ($k in $opciones.Keys) { Write-Host ('  [{0}] {1}' -f $k, $opciones[$k]) }
        Write-Host '  [V] Volver'
        if ($tarea -and $m.Activo) {
            Write-Host ''
            Write-Host '  Si lo detenés, vuelve a arrancar solo con el próximo reinicio de Windows.' -ForegroundColor DarkGray
        }
        Write-Mensaje $mensaje
        $mensaje = ''

        $op = Read-Opcion
        if ($op -eq 'V') { return }
        if (-not $opciones.Contains($op)) { continue }
        $accion = [string]$opciones[$op]
        if     ($accion -like 'Iniciar*')  { $mensaje = Start-MotorAhora -Tarea $tarea }
        elseif ($accion -like 'Reanudar*') { $mensaje = Set-Pausa $false }
        elseif ($accion -like 'Pausar*')   { $mensaje = Set-Pausa $true }
        elseif ($accion -like 'Detener*')  { $mensaje = Stop-MotorAhora }
    }
}

# ==================================================== 5. ARRANCAR CON WINDOWS
function Switch-Autoarranque {
    Show-Encabezado 'ARRANCAR CON WINDOWS'
    $tarea = Get-Tarea
    Write-Host ''

    if ($tarea) {
        Write-Host ("  La tarea programada '{0}' existe: el motor arranca con Windows." -f $NombreTarea) -ForegroundColor Green
        Write-Host ''
        if (-not (Read-Confirmacion '  ¿Quitar el arranque automático?')) { return }
        if ($script:Simulacion) { Write-Mensaje '[Simulación] No se quitó la tarea.'; Wait-Enter; return }
        Unregister-ScheduledTask -TaskName $NombreTarea -Confirm:$false
        Write-Registro 'TAREA' 'Arranque con Windows desactivado.'
        Write-Mensaje 'Listo. Si el motor está corriendo, sigue activo hasta que lo detengas o reinicies.'
        Wait-Enter
        return
    }

    Write-Host '  Se va a crear una tarea programada que:'
    Write-Host ('    · se llama "{0}"' -f $NombreTarea)
    Write-Host '    · arranca al iniciar Windows, antes de que alguien inicie sesión'
    Write-Host '    · corre como SYSTEM, sin ventana, y se reinicia sola si falla'
    Write-Host ('    · usa la copia del script en {0}' -f $CarpetaDatos)
    Write-Host ''
    if (-not (Read-Confirmacion '  ¿Crear la tarea?')) { return }
    if ($script:Simulacion) { Write-Mensaje '[Simulación] No se creó la tarea.'; Wait-Enter; return }

    Register-Tarea
    $script:TareaActual = Get-Tarea
    Write-Registro 'TAREA' 'Arranque con Windows activado.'
    Write-Mensaje 'Tarea creada.'

    $m = Get-EstadoMotor
    if ($m.Activo -and $m.Usuario -ne 'SYSTEM') {
        Write-Host ''
        Write-Host '  El motor actual corre con tu usuario y se cierra al cerrar sesión.' -ForegroundColor DarkGray
        if (Read-Confirmacion '  ¿Pasarlo ahora a la tarea programada?') {
            Write-Mensaje (Stop-MotorAhora)
            Write-Mensaje (Start-MotorAhora -Tarea $script:TareaActual)
        }
    } elseif (-not $m.Activo) {
        Write-Host ''
        if (Read-Confirmacion '  ¿Iniciar el motor ahora?') { Write-Mensaje (Start-MotorAhora -Tarea $script:TareaActual) }
    }
    Wait-Enter
}

# ================================================================= 6. REGISTRO
function Show-Registro {
    while ($true) {
        Show-Encabezado 'REGISTRO (últimas líneas)'
        Write-Host ''
        $lineas = @()
        if ([IO.File]::Exists($script:RutaRegistro)) {
            $lineas = @((Read-TextoCompartido $script:RutaRegistro) -split "`r?`n" | Where-Object { $_ -ne '' })
        }
        if ($lineas.Count -eq 0) { Write-Host '  El registro está vacío.' -ForegroundColor DarkGray }

        $max   = [Math]::Max(5, (Get-AltoConsola) - 13)
        $ancho = (Get-AnchoConsola) - 3
        foreach ($l in @($lineas | Select-Object -Last $max)) {
            $tipo = ''
            if ($l -match '^\S+ \S+  (\S+)') { $tipo = $Matches[1] }
            $color = switch ($tipo) {
                'DETENIDO' { 'Red' }
                'ERROR'    { 'Magenta' }
                'AVISO'    { 'Magenta' }
                'SIMULADO' { 'Yellow' }
                default    { 'Gray' }
            }
            Write-Host ('  ' + (Format-Corto $l $ancho)) -ForegroundColor $color
        }

        Write-Host ''
        Write-Host ('  Archivo: {0}' -f $script:RutaRegistro) -ForegroundColor DarkGray
        Write-Host '  Enter = refrescar   B = borrar registro   V = volver' -ForegroundColor Cyan
        $op = Read-Opcion
        if ($op -eq 'V') { return }
        if ($op -eq 'B' -and (Read-Confirmacion '  ¿Borrar el registro?')) {
            Remove-ArchivoSiExiste $script:RutaRegistro
            Remove-ArchivoSiExiste "$($script:RutaRegistro).old"
            Write-Registro 'REGISTRO' 'Registro borrado desde el menú.'
        }
    }
}

# ===================================================== 7. EXPORTAR / IMPORTAR
function Show-ExportarImportar {
    Show-Encabezado 'EXPORTAR / IMPORTAR LISTA'
    Write-Host ''
    Write-Host '  [E] Exportar la lista a un archivo'
    Write-Host '  [I] Importar una lista (se suma a la actual)'
    Write-Host '  [V] Volver'
    Write-Host ''
    switch (Read-Opcion) {
        'E' { Export-Lista }
        'I' { Import-Lista }
    }
}

function Export-Lista {
    $cfg = Read-Config
    $porDefecto = Join-Path ([Environment]::GetFolderPath('Desktop')) ('bloqueados_{0}.json' -f (Get-Date -Format 'yyyyMMdd'))
    $ruta = ([string](Read-Host ('  Archivo [{0}]' -f $porDefecto))).Trim().Trim('"')
    if (-not $ruta) { $ruta = $porDefecto }
    $json = ConvertTo-Json -InputObject ([pscustomobject]@{ Version = 1; Bloqueados = [object[]]@($cfg.Bloqueados) }) -Depth 5
    [IO.File]::WriteAllText($ruta, $json, $script:Utf8SinBom)
    Write-Mensaje ('Se exportaron {0} procesos a {1}' -f @($cfg.Bloqueados).Count, $ruta)
    Wait-Enter
}

function Import-Lista {
    $ruta = ([string](Read-Host '  Archivo a importar')).Trim().Trim('"')
    if (-not $ruta) { return }
    if (-not [IO.File]::Exists($ruta)) { Write-Mensaje 'No existe ese archivo.'; Wait-Enter; return }

    $datos  = [IO.File]::ReadAllText($ruta) | ConvertFrom-Json
    $origen = $datos
    if ($null -ne $datos -and -not ($datos -is [array]) -and $datos.PSObject.Properties['Bloqueados']) { $origen = $datos.Bloqueados }

    $cfg = Read-Config
    $agregados = 0
    $omitidos  = 0
    foreach ($e in @(ConvertTo-ListaEntradas $origen)) {
        if ((Test-Protegido $e.Nombre) -or (Test-Bloqueado $cfg $e.Nombre)) { $omitidos++; continue }
        if (-not $e.Agregado) { $e.Agregado = Get-Date -Format 'yyyy-MM-dd HH:mm' }
        $cfg.Bloqueados = @($cfg.Bloqueados) + @($e)
        $agregados++
    }
    if ($agregados -gt 0) {
        Save-Config $cfg
        Write-Registro 'AGREGADO' ('Importados {0} procesos desde {1}' -f $agregados, $ruta)
    }
    Write-Mensaje ('Importados: {0}   Omitidos (repetidos o protegidos): {1}' -f $agregados, $omitidos)
    Wait-Enter
}

# ==================================================================== INICIO
try {
    if ($Motor) {
        Invoke-Motor
    } elseif (-not (Test-Administrador)) {
        Write-Host 'Se necesitan permisos de administrador. Pidiendo elevación...' -ForegroundColor Yellow
        $a = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -IntervaloSegundos {1} -CarpetaDatos "{2}"' -f $script:RutaEsteScript, $IntervaloSegundos, $CarpetaDatos
        if ($script:Simulacion) { $a += ' -WhatIf' }
        $WhatIfPreference = $false
        try {
            Start-Process -FilePath $script:PowerShellExe -ArgumentList $a -Verb RunAs | Out-Null
        } catch {
            Write-Host 'No se obtuvieron permisos de administrador.' -ForegroundColor Red
            $script:CodigoSalida = 10000
        }
    } else {
        Initialize-Carpeta
        Start-Menu
        Clear-Host
    }
} catch {
    $script:CodigoSalida = 10003
    try { Write-Registro 'ERROR' ('Error inesperado: {0}' -f $_.Exception.Message) } catch { }
    Write-Host ('Error inesperado: {0}' -f $_.Exception.Message) -ForegroundColor Red
}
exit $script:CodigoSalida
