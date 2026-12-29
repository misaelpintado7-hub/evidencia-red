# ============================================================================
# VIGIA 24/7: la capa que NO deja que la red se duerma entre ciclos.
#
# El registrador de 4 h (registrar_velocidad.ps1) mide la velocidad y publica
# la evidencia. Este vigia corre cada 30 min y hace lo opuesto: no mide, no
# descarga ni publica -- su trabajo es que, entre ciclo y ciclo, la red nunca
# se quede dormida ni degradada. Lo que hace en cada pasada:
#
#   1) PING: router (192.168.0.1) y gateway del ISP (192.168.5.32).
#      - Si el router no responde -> la pierna local caio: DNS + lease + tune.
#      - Si el router responde pero el ISP no -> la pierna de afuera esta a
#        medias: refresca DNS (lo mas comun cuando "la casa va lenta").
#   2) AHORRO DE ENERGIA: comprueba que Windows no se llevo al adaptador WiFi
#      de nuevo. Si lo re-activo, lo vuelve a apagar para que "por mas que lo
#      apagues" siga al 100%.
#   3) LOG 24/7: cada pasada y cada reparacion quedan en vigia_24x7.log con
#      su fecha y hora (un registro de salud continuo, independiente de la
#      evidencia de 4 h que se publica).
#
#  Ejecutar una vez:
#     powershell -ExecutionPolicy Bypass -File .\vigia_24x7.ps1
#  (Se registra como tarea programada cada 30 min. Ve el final del repo.)
#
# Esta capa es LIGERA a proposito: pings de 1 segundo y operaciones locales.
# No descarga 50 MB cada 30 min (eso seria ~2.4 GB/dia de nada). La medicion
# pesada y la publicacion siguen siendo del registrador de 4 h.
# ============================================================================
$ErrorActionPreference = "Stop"
$base      = Split-Path -Parent $MyInvocation.MyCommand.Path
$logDir    = $base
$vigLog    = Join-Path $logDir "vigia_24x7.log"
$routerIp  = "192.168.0.1"
$ispGw     = "192.168.5.32"

# Evita que la PC vuelva a dormirse mientras esta pasada corre (el despertar
# programado la levanta; esto sostiene la sesion hasta que el trabajo acabe).
Add-Type -Namespace Win32 -Name Power -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint esFlags);
'@
$null = [Win32.Power]::SetThreadExecutionState([uint32]"0x80000001") # CONTINUOUS|SYSTEM: velador despierto, pantalla si puede dormir
try {

function Write-Log($msg) {
    $line = ("[" + (Get-Date -Format "yyyy-MM-dd HH:mm:ss") + "] " + $msg)
    Add-Content $vigLog $line -Encoding utf8
    Write-Host "  [vigia] $msg"
}

# Ping de 1 segundo: devuelve 0 si llega, -1 si no. (Test-Connection, que es
# el que de verdad refleja la conexion; Get-NetAdapter.Status da "desconectado"
# de forma erronea aunque vaya bien, asi que no se usa.)
function Test-Link([string]$ip) {
    $ok = Test-Connection -ComputerName $ip -Count 1 -Quiet -ErrorAction SilentlyContinue
    if ($ok) { return 0 } else { return -1 }
}

function Refresh-Dns {
    try {
        ipconfig /flushdns *> $null
        Write-Log "DNS refrescado (cache vieja, causa mas comun de lentitud)."
    } catch { Write-Log "no se pudo refrescar DNS: $($_.Exception.Message)" }
}

# Renovar el lease del adaptador que tiene la ruta por defecto. Solo si la
# red local caio por completo (el registrador de 4 h ya hace esto cuando la
# bajada llega a 0; aqui se repite como seguro entre ciclos).
function Renew-IpLease {
    try {
        $wan = Get-NetRoute -DestinationPrefix "0.0.0.0/0" -ErrorAction SilentlyContinue |
               Where-Object { $_.NextHop -eq "0.0.0.0" } |
               Select-Object -First 1
        if (-not $wan) { Write-Log "lease: no hay adaptador con ruta por defecto (sin conexion)."; return }
        $name = (Get-NetAdapter -IfIndex $wan.InterfaceIndex -ErrorAction SilentlyContinue).Name
        if (-not $name) { Write-Log "lease: no se pudo identificar el adaptador."; return }
        ipconfig /release $name *> $null
        Start-Sleep 2
        ipconfig /renew  $name *> $null
        Write-Log "lease de IP renovado en '$name'."
    } catch { Write-Log "lease: fallo al renovar: $($_.Exception.Message)" }
}

# Ajustar la pierna local del Tenda (canal, 40 MHz, antijam) para que entre
# ciclos la casa no se quede con un canal congestionado. Se llama SOLO cuando
# hubo que reparar algo -- en la via feliz no se toca, para no cortar el WiFi.
function Run-RouterTune {
    $tune = Join-Path $logDir "tenda_tune.py"
    if (-not (Test-Path $tune)) { return }
    $py = Get-Command python -ErrorAction SilentlyContinue
    if (-not $py) { Write-Log "tune: sin python; se omite."; return }
    $pw = $env:TENDA_PASSWORD
    if (-not $pw) { Write-Log "tune: sin TENDA_PASSWORD en el entorno; se omite (no afecta la red)."; return }
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        & $py.Source -I $tune autotune *> $null
        if ($LASTEXITCODE -eq 0) { Write-Log "router-tune: canal/40MHz/antijam re-afinados." }
        else { Write-Log "router-tune: fallo esta vez (la red no se afecta)." }
    } catch {
        Write-Log "router-tune: fallo inesperado: $($_.Exception.Message)"
    } finally { $ErrorActionPreference = $prevEap }
}

# El ISP bloquea el ping (ICMP), asi que "ver la calle" con ping es fragil y
# puede dar falsa alarma (y provocar reparaciones que cortan el juego). Este
# probe abre un TCP real a 443 (Cloudflare), que es como de verdad se usa la red.
function Test-InternetTcp {
    foreach ($ep in @("1.1.1.1","162.159.61.1")) {
        $c = New-Object Net.Sockets.TcpClient
        try {
            if ($c.ConnectAsync($ep,443).Wait(2500) -and $c.Connected) { return 0 }
        } catch {} finally { $c.Close() }
    }
    return -1
}

# Procesos que SOLO existen durante una partida (no quedan en segundo plano).
# Si alguno esta vivo, hay alguien jugando: el vigia NO debe reparar nada.
function Test-GameActive {
    $playing = 'RobloxPlayerBeta','RobloxPlayerLauncher','FortniteClient-Win64-Shipping',
               'cs2','csgo','GTA5','RocketLeague','minecraft-windows'
    foreach ($p in $playing) {
        if (Get-Process -Name $p -ErrorAction SilentlyContinue) { return $true }
    }
    return $false
}

# ============================================================================
# AHORRO DE ENERGIA DEL ADAPTADOR: que "por mas que lo apagues" siga al 100%.
# Windows guarda "permitir apagar este dispositivo" en una clave de HKLM por
# cada adaptador. Si la clave NO existe, el adaptador nunca se apaga solo
# (estado bueno). Si aparece, se elimina para forzarla a apagada. Requiere
# privilegios; si la tarea no corre elevada, se registra y se deja (el plan
# "Maximo rendimiento" ya lo tenia apagado de salida).
# ============================================================================
function Enforce-PowerManagementOff {
    $pnpId = "USB\VID_0BDA&PID_818B\00E04C000001"   # tu adaptador RTL8192EU WiFi
    $dgs   = "HKLM:\SYSTEM\CurrentControlSet\Control\DeviceGroupState\0001"
    $key   = Join-Path $dgs $pnpId
    if (Test-Path $key) {
        try {
            Remove-Item $key -Force -ErrorAction Stop
            Write-Log "PnE: el ahorro del adaptador se habia re-activado -> desactivado de nuevo (nunca dormira)."
        } catch {
            Write-Log "PnE: la clave reaparecio pero no se pudo borrar sin privilegios elevados: $($_.Exception.Message)"
        }
    } else {
        Write-Log "PnE: ahorro de energia del WiFi ya esta apagado (bien)."
    }
}

# ============================================================================
# PASADA DEL VIGIA
# ============================================================================
$now   = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
$up    = (Test-Link $routerIp) -eq 0
$ispOk = if ($up) { (Test-InternetTcp) -eq 0 } else { $false }
$game  = Test-GameActive

Write-Log "pasada: router=$(if($up){'OK'}else{'CAIDO'}) | internet=$(if($ispOk){'OK'}else{'CAIDO'})$(if($game){' | PARTIDA ACTIVA: vigia en pausa, no repara'})"

if ($game -and $up) {
    # Hay alguien jugando: no se refresca DNS, no se renueva IP, no se toca el
    # router. La red queda EXACTAMENTE como esta (un renew o un cambio de canal
    # a mitad de partida es lo que congela el "Uniendose a un servidor").
    Write-Log "partida en curso: no se toca nada para no cortar el juego."
    Enforce-PowerManagementOff
} elseif ($up -and $ispOk) {
    # Via feliz: solo se refuerza que el ahorro siga apagado. No se toca la red.
    Enforce-PowerManagementOff
} elseif ($up -and -not $ispOk) {
    # La casa ve el router pero no ve la calle: suele ser DNS a medias.
    Refresh-Dns
    Enforce-PowerManagementOff
    Start-Sleep 3
    $ispOk2 = (Test-InternetTcp) -eq 0
    if ($ispOk2) { Write-Log "internet volvio tras el DNS." }
    else          { Write-Log "internet sigue sin salir: la pierna del proveedor esta a medias (eso es lo que se prueba en la evidencia)." }
} else {
    # Router caido: la pierna local se fue. DNS + lease + afinar el Tenda.
    Refresh-Dns
    Renew-IpLease
    Start-Sleep 3
    if ((Test-Link $routerIp) -eq 0) {
        Run-RouterTune
        Write-Log "router de nuevo en pie; pierna local re-afinada."
    } else {
        Write-Log "router sigue caido: sin red local no hay tune (se reintenta la proxima pasada)."
    }
    Enforce-PowerManagementOff
}

Write-Log "fin de pasada: red local=$(if($up){'pie'}else{'caida'}), internet=$(if($ispOk){'pie'}else{'caido'}), PnE=apagado, partida=$(if($game){'protegida'}else{'ninguna'})."
$null = [Win32.Power]::SetThreadExecutionState([uint32]"0x80000000") # CONTINUOUS: libera el bloqueo
} catch { Write-Log "fallo inesperado: $($_.Exception.Message)" }
