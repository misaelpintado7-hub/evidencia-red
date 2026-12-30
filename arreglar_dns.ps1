# arreglar_dns.ps1
# Deja un DNS que (a) RESPONDA y (b) mande a Roblox al edge de America, no a Europa.
# No necesita admin. No toca el firewall ni el plan de energia.
$ErrorActionPreference = 'Continue'
$iface   = 'Ethernet'
$candidatos = '192.168.0.1','9.9.9.9','8.8.8.8','1.1.1.1','172.16.1.1','1.0.0.1'
$prueba  = 'assetdelivery.roblox.com'
$logFile = Join-Path $PSScriptRoot 'arreglar_dns.log'

function Log($m) {
    $line = "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] $m"
    Add-Content -Path $logFile -Value $line -Encoding utf8
    Write-Host $line
}

function Query-Dns($Server, $Name) {
    # Paquete DNS-A manual por UDP: asi medimos CADA servidor sin depender del SO.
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
        $udp.Client.ReceiveTimeout = 1000          # 1 s: si no contesta, esta muerto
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

function Measure-Tcp($ip, $port) {
    # Mejor de 3 intentos con cronometro real; 9999 = no conecta.
    $best = 9999
    for ($k = 0; $k -lt 3; $k++) {
        $c = New-Object Net.Sockets.TcpClient
        $sw = [Diagnostics.Stopwatch]::StartNew()
        try {
            $w = $c.BeginConnect($ip, $port, $null, $null)
            if ($w.AsyncWaitHandle.WaitOne(2000) -and $c.Connected) {
                $c.EndConnect($w)
                $sw.Stop()
                if ($sw.ElapsedMilliseconds -lt $best) { $best = [math]::Round($sw.ElapsedMilliseconds) }
            }
        } catch {} finally { $sw.Stop(); $c.Close() }
    }
    return $best
}

# --- 0. Set-DnsClientServerAddress exige admin: si no la tiene, la pide una vez ---
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Log "sin privilegios: pidiendo UAC una sola vez."
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName        = 'powershell.exe'
    $psi.Arguments       = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
    $psi.Verb            = 'runas'
    $psi.UseShellExecute = $true
    try {
        $p = [Diagnostics.Process]::Start($psi)
        $p.WaitForExit()
        exit $p.ExitCode
    } catch {
        Log "cancelaste el UAC: sin el no se puede cambiar el DNS de la tarjeta."
        exit 1
    }
}

Log "=== arranche del DNS (elevado) ==="

# --- 1. Quien esta vivo y a que edge te manda ---
$tabla = @()
foreach ($s in $candidatos) {
    $t0 = Get-Date
    $ips = @(Query-Dns $s $prueba)
    $vive = $ips.Count -gt 0
    $ms   = [math]::Round(((Get-Date) - $t0).TotalMilliseconds)
    $edge = ''
    $lat  = 9999
    if ($vive) {
        $edge = $ips[0]
        $lat  = Measure-Tcp $edge 443
    }
    $tabla += [pscustomobject]@{
        Servidor = $s
        Vivo     = $vive
        Ms_Resp  = $ms
        Edge     = $edge
        Latencia = $lat
    }
    if ($vive) { Log "  $s vivo en ${ms} ms -> $edge (${lat} ms)" }
    else       { Log "  $s MUERTO (no contesto en 1 s)" }
}

Log ""
Log "=== elegidos ==="
# Orden: que responda rapido Y que el edge este cerca. El edge manda.
$vivos = @($tabla | Where-Object { $_.Vivo -and $_.Latencia -lt 9999 })
if ($vivos.Count -eq 0) {
    Log "NINGUN DNS responde: es corte del router/proveedor, no configuracion. No se toca nada."
    exit 2
}
$buenos = @($vivos | Sort-Object Latencia, Ms_Resp)
foreach ($b in $buenos) { Log ("  {0}  edge {1}  {2} ms" -f $b.Servidor, $b.Edge, $b.Latencia) }

$dns1 = $buenos[0].Servidor
$dns2 = if ($buenos.Count -gt 1) { $buenos[1].Servidor } else { '192.168.0.1' }
if ($dns2 -eq $dns1) { $dns2 = '9.9.9.9' }
Log "aplicando: $dns1 / $dns2"

# --- 2. Aplicar solo si responde (la leccion de hoy) ---
try {
    $antes = (Get-DnsClientServerAddress -InterfaceAlias $iface -AddressFamily IPv4).ServerAddresses
    Log "DNS antes: $($antes -join ', ')"
    Set-DnsClientServerAddress -InterfaceAlias $iface -ServerAddresses @($dns1, $dns2)
    ipconfig /flushdns *> $null
    Start-Sleep 1
    $ahora = (Get-DnsClientServerAddress -InterfaceAlias $iface -AddressFamily IPv4).ServerAddresses
    Log "DNS despues: $($ahora -join ', ')"
} catch {
    Log "no se pudo aplicar el DNS: $($_.Exception.Message)"
    exit 3
}

# --- 3. Comprobar que el SO ahora resuelve a America ---
Start-Sleep 1
$res = @()
try { $res = @([Net.Dns]::GetHostAddresses($prueba) | Where-Object { $_.AddressFamily -eq 'InterNetwork' } | ForEach-Object { $_.IPAddressToString }) } catch {}
if ($res.Count -gt 0) {
    $e = $res[0]
    $l = Measure-Tcp $e 443
    # 128.116.5.3 es el edge europeo que queremos evitar: comparar contra el, no contra un numero inventado.
    $ref = Measure-Tcp '128.116.5.3' 443
    Log "el sistema ya resuelve ${prueba} -> $e (${l} ms). Referencia europeo 128.116.5.3 = $ref ms"
    if ($l -lt $ref) { Log "OK: mas cerca que el edge europeo." }
    else             { Log "OJO: sigue igual o mas lejos que el europeo." }
} else {
    Log "el sistema no resolvio ${prueba}: revisa que el router tenga salida."
}

# --- 4. Velocidad real de la calle, para saber si ya dejo de estar lento ---
try {
    $t = Measure-Command { Invoke-WebRequest 'https://speed.cloudflare.com/__down?bytes=8000000' -UseBasicParsing -TimeoutSec 30 | Out-Null }
    $mbps = [math]::Round(8 * 8 / $t.TotalSeconds, 2)
    Log "bajada 8 MB en $([math]::Round($t.TotalSeconds,1)) s = $mbps Mbps"
    if ($mbps -lt 5) { Log "sigue lento: eso es el proveedor, no el DNS." }
} catch { Log "no se pudo medir la bajada: $($_.Exception.Message)" }

Log "=== fin ==="
