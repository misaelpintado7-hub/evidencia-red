# arreglar_roblox.ps1
# Deja de una vez el Roblox "Uniendose a un servidor": abre el UDP entrante
# que el juego necesita y cambia el DNS que mandaba a Frankfurt (198 ms)
# por uno que da el edge de Miami (~99 ms).
# Se auto-eleva: muestra UNA ventana UAC y trabaja dentro de ella.
# Uso normal:  powershell -ExecutionPolicy Bypass -File arreglar_roblox.ps1
#   (la misma linea lanzada elevado ya hace todo sin preguntar)

$ErrorActionPreference = 'Continue'
$iface   = 'Ethernet'
$dns1    = '172.16.1.1'   # router del proveedor: da el edge de Miami
$dns2    = '192.168.0.1'  # tu Tenda, de respaldo
$exes    = @('RobloxPlayerBeta','RobloxPlayerLauncher','RobloxStudioBrowser')
$logFile = Join-Path $PSScriptRoot 'arreglar_roblox.log'

function Log($m) {
    $line = "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] $m"
    Add-Content -Path $logFile -Value $line -Encoding utf8
    Write-Host $line
}

# --- 0. Self-elevacion: el perfil Public y el firewall piden admin ---
$isAdmin = ([Security.Principal.WindowsPrincipal] `
            [Security.Principal.WindowsIdentity]::GetCurrent()
           ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Log "sin privilegios: pidiendo UAC una sola vez."
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName       = 'powershell.exe'
    $psi.Arguments      = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
    $psi.Verb           = 'runas'
    $psi.UseShellExecute = $true
    try {
        $p = [Diagnostics.Process]::Start($psi)
        $p.WaitForExit()
        exit $p.ExitCode
    } catch {
        Log "cancelaste el UAC: no se puede arreglar el firewall sin el."
        exit 1
    }
}
Log "elevado OK."

# --- utilidades de medida ---
function Measure-Edge($ip) {
    # mejor de 5 intentos TCP:443; 9999 = no conecta
    $best = 9999
    for ($i = 0; $i -lt 5; $i++) {
        $c = New-Object Net.Sockets.TcpClient
        $sw = [Diagnostics.Stopwatch]::StartNew()
        try {
            if ($c.ConnectAsync($ip, 443).Wait(2000) -and $c.Connected) {
                if ($sw.ElapsedMilliseconds -lt $best) { $best = $sw.ElapsedMilliseconds }
            }
        } catch {} finally { $c.Close(); $sw.Stop() }
    }
    return $best
}

function Query-Dns($Server, $Name) {
    $id = Get-Random -Minimum 1 -Maximum 65535
    $q = New-Object Collections.Generic.List[byte]
    $q.Add([byte]($id -shr 8)); $q.Add([byte]($id -band 0xFF))
    $q.AddRange([byte[]](0x01,0x00,0x00,0x01,0x00,0x00,0x00,0x00,0x00,0x00))
    foreach ($lab in ($Name -split '\.')) {
        $q.Add([byte]$lab.Length)
        foreach ($ch in $lab.ToCharArray()) { $q.Add([byte][char]$ch) }
    }
    $q.Add(0); $q.AddRange([byte[]](0x00,0x01,0x00,0x01))
    $udp = New-Object Net.Sockets.UdpClient
    try {
        $udp.Client.ReceiveTimeout = 2000
        $null = $udp.Send($q.ToArray(), $q.Count, $Server, 53)
        $ep = New-Object Net.IPEndPoint([Net.IPAddress]::Any, 0)
        $buf = $udp.Receive([ref]$ep)
        $i = 12; while ($buf[$i] -ne 0) { $i += $buf[$i] + 1 }
        $i += 5; $ips = @()
        while ($i -lt $buf.Length) {
            if (($buf[$i] -band 0xC0) -eq 0xC0) { $i += 2 }
            else { while ($buf[$i] -ne 0) { $i += $buf[$i] + 1 }; $i++ }
            $type = $buf[$i]*256 + $buf[$i+1]
            $rdl  = $buf[$i+8]*256 + $buf[$i+9]
            $i += 10
            if ($type -eq 1 -and $rdl -eq 4) {
                $ips += "$($buf[$i]).$($buf[$i+1]).$($buf[$i+2]).$($buf[$i+3])"
            }
            $i += $rdl
        }
        return $ips
    } catch { return @() } finally { $udp.Close() }
}

# --- 1. Perfil Public -> Private (perfil Public bloquea UDP entrante) ---
try {
    $cat = (Get-NetConnectionProfile -InterfaceAlias $iface -ErrorAction SilentlyContinue).NetworkCategory
    Log "perfil de $iface antes: $cat"
    if ($cat -ne 'Private') {
        Set-NetConnectionProfile -InterfaceAlias $iface -NetworkCategory Private
        Start-Sleep 2
        Log "perfil ahora: $((Get-NetConnectionProfile -InterfaceAlias $iface).NetworkCategory)"
    } else { Log "ya estaba Private." }
} catch { Log "no se pudo cambiar el perfil: $($_.Exception.Message)" }

# --- 2. Reglas de firewall para el cliente de Roblox ---
foreach ($exe in $exes) {
    $found = @(Get-ChildItem "$env:LOCALAPPDATA\Roblox\Versions" -Recurse -Filter "$exe.exe" -ErrorAction SilentlyContinue)
    if ($found.Count -eq 0) { Log "no existe $exe.exe, se salta." ; continue }
    foreach ($f in $found) {
        $base = 'Roblox'
        $inN  = "$base UDP-in  ($($f.Directory.Name))"
        $outN = "$base UDP-out ($($f.Directory.Name))"
        foreach ($n in @($inN, $outN)) {
            if (Get-NetFirewallRule -DisplayName $n -ErrorAction SilentlyContinue) { continue }
            try {
                New-NetFirewallRule -DisplayName $n -Direction Inbound  -Program $f.FullName `
                    -Action Allow -Protocol UDP -Enabled True -Profile Any | Out-Null
                New-NetFirewallRule -DisplayName $n -Direction Outbound -Program $f.FullName `
                    -Action Allow -Protocol UDP -Enabled True -Profile Any | Out-Null
                Log "regla creada: $n -> $($f.FullName)"
            } catch { Log "fallo la regla ${n}: $($_.Exception.Message)" }
        }
    }
}
# El servicio de comparticion de red es el que gestiona los perfiles; si esta parado
# el cambio de perfil no se aplica.
if ((Get-Service netprofm -ErrorAction SilentlyContinue).Status -ne 'Running') {
    Start-Service netprofm -ErrorAction SilentlyContinue
    Log "netprofm arrancado."
}

# --- 3. DNS: quitar el 1.0.0.1 fijo que llevaba a Europa ---
try {
    $act = (Get-DnsClientServerAddress -InterfaceAlias $iface -AddressFamily IPv4).ServerAddresses
    Log "DNS de $iface antes: $($act -join ', ')"
    Set-DnsClientServerAddress -InterfaceAlias $iface -ServerAddresses @($dns1, $dns2)
    ipconfig /flushdns *> $null
    Log "DNS aplicado: $dns1 / $dns2"
} catch { Log "no se pudo cambiar el DNS: $($_.Exception.Message)" }

# --- 4. Verificacion real: a que edge te manda ahora? ---
Start-Sleep 2
$fra = Measure-Edge '128.116.5.3'
Log "edge Frankfurt (el malo)   : $(if($fra -eq 9999){'no conecta'}else{"$fra ms"})"
foreach ($s in @($dns1, $dns2, '1.0.0.1')) {
    $ips = Query-Dns $s 'assetdelivery.roblox.com'
    if ($ips.Count -eq 0) { Log "DNS $s : sin respuesta"; continue }
    $det = foreach ($ip in $ips) {
        $ms = Measure-Edge $ip
        "$ip $(if($ms -eq 9999){'(no conecta)'}else{"$ms ms"})"
    }
    Log "DNS $s -> $($det -join ' | ')"
}

# --- 5. Quitar el cliente colgado y re-entrar al mismo juego ---
$placeId = '101770480176177'   # Operacion Dia Z, leido del log del intento real
$hung = @(Get-Process -Name 'RobloxPlayerBeta','RobloxCrashHandler' -ErrorAction SilentlyContinue)
if ($hung.Count -gt 0) {
    Log "cerrando cliente colgado: $($hung.Name -join ', ')"
    $hung | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep 2
}
try {
    Start-Process "roblox://placeId=$placeId"
    Log "re-abriendo la partida (place $placeId)."
} catch {
    Log "no se pudo abrir solo: pulsa REINTENTAR en Roblox (ya tiene DNS y firewall buenos)."
}

Log "terminado. Si sigue sin entrar, vuelve a correr este archivo y mira arriba que edge dio el DNS."
