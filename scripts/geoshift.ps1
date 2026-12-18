# GeoShift CLI for Windows.
# Usage: geoshift <command>
# Or directly: powershell -ExecutionPolicy Bypass -File geoshift.ps1 <command>

$ErrorActionPreference = 'Stop'

$InstallDir = 'C:\Program Files\GeoShift'
$MihomoApi  = 'http://127.0.0.1:9090'

$Tasks = @('GeoShift-Tunnel-US', 'GeoShift-Tunnel-JP', 'GeoShift-Mihomo')

function usage {
    Write-Host 'Usage: geoshift <command>'
    Write-Host ''
    Write-Host 'Commands (no elevated privileges required unless noted):'
    Write-Host '  config   Run the configuration wizard (geoshift.env, NordVPN, custom rules)'
    Write-Host '  sync     Fetch latest config and rules from GitHub, write to config dir'
    Write-Host '  reload   Reload Mihomo config via REST API (no restart needed)'
    Write-Host '  test     Test one tunnel: geoshift test <us|jp>'
    Write-Host '  status   Show running/stopped state of all GeoShift scheduled tasks'
    Write-Host '  start    Start all GeoShift scheduled tasks  [requires Administrator]'
    Write-Host '  stop     Stop all GeoShift scheduled tasks   [requires Administrator]'
    Write-Host '  restart  Stop then re-start all tasks in correct order  [requires Administrator]'
    exit 1
}

function Invoke-TunnelTest {
    param([string]$Region)

    $name = $Region.Trim().ToLowerInvariant()
    $ports = @{ us = 1080; jp = 1081 }
    if (-not $ports.ContainsKey($name)) {
        Write-Host 'Usage: geoshift test <us|jp>' -ForegroundColor Red
        exit 1
    }

    $port = $ports[$name]
    $label = $name.ToUpperInvariant()
    $proxy = "socks5h://127.0.0.1:$port"
    Write-Host ("geoshift test {0}" -f $label)
    Write-Host ("  tunnel     {0} SOCKS5 127.0.0.1:{1}" -f $label, $port)

    $listening = $false
    $conn = Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($conn) { $listening = $true }
    if (-not $listening) {
        $tcp = New-Object System.Net.Sockets.TcpClient
        try {
            $wait = $tcp.BeginConnect('127.0.0.1', $port, $null, $null)
            if ($wait.AsyncWaitHandle.WaitOne(500, $false) -and $tcp.Connected) { $listening = $true }
        } catch {
            $listening = $false
        } finally {
            $tcp.Close()
        }
    }
    if ($listening) {
        Write-Host '  listen     up' -ForegroundColor Green
    } else {
        Write-Host '  listen     down' -ForegroundColor Red
        Write-Host '  verdict    tunnel is not listening' -ForegroundColor Red
        exit 1
    }

    $curl = (Get-Command curl.exe -ErrorAction SilentlyContinue)
    if (-not $curl) {
        Write-Host '  verdict    curl.exe not found' -ForegroundColor Red
        exit 1
    }

    function Invoke-CurlResult {
        param([string]$Url, [int]$TimeoutSec, [switch]$Body)
        $curlArgs = @('-sS', '--max-time', "$TimeoutSec", '--proxy', $proxy, '-w', 'code=%{http_code} time=%{time_total} size=%{size_download} speed=%{speed_download}')
        if (-not $Body) { $curlArgs += @('-o', 'NUL') }
        $curlArgs += $Url
        # Start curl directly. PowerShell turns curl's stderr into a terminating
        # error when ErrorActionPreference is Stop, which hides the result line.
        $quoted = foreach ($a in $curlArgs) {
            if ($a -match '[\s"]') { '"' + ($a -replace '"', '\"') + '"' } else { $a }
        }
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = 'curl.exe'
        $psi.Arguments = ($quoted -join ' ')
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        [void]$proc.Start()
        $stdout = $proc.StandardOutput.ReadToEnd()
        $stderr = $proc.StandardError.ReadToEnd()
        $proc.WaitForExit()
        $raw = $stdout + $stderr
        $code = if ($raw -match 'code=(\d+)') { $Matches[1] } else { '000' }
        $time = if ($raw -match 'time=([0-9.]+)') { $Matches[1] } else { '?' }
        $size = if ($raw -match 'size=(\d+)') { [int64]$Matches[1] } else { 0 }
        $speed = if ($raw -match 'speed=([0-9.]+)') { [double]$Matches[1] } else { 0 }
        $text = ''
        if ($Body) {
            $text = ($raw -replace 'code=\d+ time=[0-9.]+ size=\d+ speed=[0-9.]+', '').Trim()
        }
        return @{ Code = $code; Time = $time; Size = $size; Speed = $speed; Body = $text }
    }

    $ip = Invoke-CurlResult -Url 'https://api.ipify.org' -TimeoutSec 8 -Body
    if ($ip.Body -match '^\d{1,3}(\.\d{1,3}){3}$' -and $ip.Code -eq '200') {
        Write-Host ("  exit ip    {0}  ({1}s)" -f $ip.Body, $ip.Time) -ForegroundColor Green
    } else {
        Write-Host ("  exit ip    failed  (code={0} time={1}s)" -f $ip.Code, $ip.Time) -ForegroundColor Red
        Write-Host '  verdict    tunnel is listening but did not return an exit IP' -ForegroundColor Red
        exit 1
    }

    $lat = Invoke-CurlResult -Url 'https://www.gstatic.com/generate_204' -TimeoutSec 8
    $latColor = if ($lat.Code -eq '204') { 'Green' } else { 'Yellow' }
    Write-Host ("  latency    generate_204 {0} in {1}s" -f $lat.Code, $lat.Time) -ForegroundColor $latColor

    $down = Invoke-CurlResult -Url 'https://speed.cloudflare.com/__down?bytes=262144' -TimeoutSec 12
    $kbps = [math]::Round($down.Speed / 1024)
    $downColor = if ($down.Code -eq '200' -and $down.Size -ge 262144) { 'Green' } else { 'Yellow' }
    Write-Host ("  download   {0} KB in {1}s ({2} KB/s)" -f ([math]::Round($down.Size / 1024)), $down.Time, $kbps) -ForegroundColor $downColor

    foreach ($site in @('https://claude.ai/', 'https://chatgpt.com/')) {
        $hit = Invoke-CurlResult -Url $site -TimeoutSec 12
        $hostName = ([Uri]$site).Host
        $color = if ($hit.Code -eq '000') { 'Red' } else { 'Green' }
        Write-Host ("  {0,-10} {1} in {2}s" -f $hostName, $hit.Code, $hit.Time) -ForegroundColor $color
    }

    Write-Host '  note       403 from curl on claude.ai is the Cloudflare check, not a dead tunnel'
    if ($lat.Code -eq '204' -and $down.Code -eq '200' -and $down.Size -ge 262144) {
        Write-Host '  verdict    tunnel is passing traffic' -ForegroundColor Green
        exit 0
    }
    Write-Host '  verdict    tunnel is up, but slow or incomplete' -ForegroundColor Yellow
    exit 0
}

function Invoke-TaskOp {
    param([string]$Op)
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) {
        Write-Host "geoshift: '$Op' requires Administrator privileges." -ForegroundColor Red
        Write-Host "Re-run this command from an elevated prompt."
        exit 1
    }
}

$cmd = if ($args.Count -gt 0) { $args[0] } else { '' }
if (-not $cmd) { usage }

switch ($cmd) {
    'config' {
        $cfgScript = Join-Path $InstallDir 'geoshift-config.ps1'
        if (-not (Test-Path $cfgScript)) {
            Write-Host "geoshift: config wizard not found at $cfgScript" -ForegroundColor Red
            exit 1
        }
        # Launch interactive PowerShell so Read-Host works (geoshift.bat uses -NonInteractive)
        & powershell.exe -ExecutionPolicy Bypass -File $cfgScript
    }
    'sync' {
        $syncScript = Join-Path $InstallDir 'geoshift-sync.ps1'
        if (-not (Test-Path $syncScript)) {
            Write-Host "geoshift: sync script not found at $syncScript" -ForegroundColor Red
            exit 1
        }
        & powershell.exe -NonInteractive -ExecutionPolicy Bypass -File $syncScript
    }
    'test' {
        $region = if ($args.Count -gt 1) { [string]$args[1] } else { '' }
        Invoke-TunnelTest $region
    }
    'reload' {
        Write-Host 'geoshift: reloading Mihomo config...'
        try {
            Invoke-RestMethod -Method Put -Uri "$MihomoApi/configs?force=true" `
                -ContentType 'application/json' -Body '{}' | Out-Null
            Write-Host 'geoshift: reloaded via API'
        } catch {
            Write-Warning "geoshift: API not reachable ($_)"
            Write-Host 'To reload manually, restart the GeoShift-Mihomo scheduled task:'
            Write-Host '  Start-ScheduledTask -TaskName GeoShift-Mihomo'
        }
    }
    'status' {
        foreach ($name in $Tasks) {
            $raw = & schtasks.exe /query /tn $name /fo LIST 2>$null
            if ($LASTEXITCODE -eq 0 -and $raw) {
                $stateLine = $raw | Where-Object { $_ -match '^Status:' } | Select-Object -First 1
                $state = if ($stateLine) { ($stateLine -replace '^Status:\s*', '').Trim() } else { 'Unknown' }
                $color = if ($state -eq 'Running') { 'Green' } else { 'Yellow' }
                Write-Host ("  {0,-25} {1}" -f $name, $state) -ForegroundColor $color
            } else {
                Write-Host ("  {0,-25} {1}" -f $name, 'NOT FOUND') -ForegroundColor Red
            }
        }
    }
    'stop' {
        Invoke-TaskOp 'stop'
        # Stop Mihomo first (it depends on tunnels), then tunnels
        $stopOrder = @('GeoShift-Mihomo', 'GeoShift-Tunnel-US', 'GeoShift-Tunnel-JP')
        foreach ($name in $stopOrder) {
            Write-Host "  Stopping $name..."
            Stop-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
        }
        Write-Host 'geoshift: all tasks stopped.'
    }
    'start' {
        Invoke-TaskOp 'start'
        # Start tunnels first; give them a moment before Mihomo
        $tunnelTasks = @('GeoShift-Tunnel-US', 'GeoShift-Tunnel-JP')
        foreach ($name in $tunnelTasks) {
            Write-Host "  Starting $name..."
            Start-ScheduledTask -TaskName $name
        }
        Write-Host '  Waiting 5 s for tunnels to come up...'
        Start-Sleep -Seconds 5
        Write-Host '  Starting GeoShift-Mihomo...'
        Start-ScheduledTask -TaskName 'GeoShift-Mihomo'
        Write-Host 'geoshift: all tasks started.'
    }
    'restart' {
        Invoke-TaskOp 'restart'
        Write-Host 'geoshift: stopping all tasks...'
        $stopOrder = @('GeoShift-Mihomo', 'GeoShift-Tunnel-US', 'GeoShift-Tunnel-JP')
        foreach ($name in $stopOrder) {
            Write-Host "  Stopping $name..."
            Stop-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
        }
        $tunnelTasks = @('GeoShift-Tunnel-US', 'GeoShift-Tunnel-JP')
        foreach ($name in $tunnelTasks) {
            Write-Host "  Starting $name..."
            Start-ScheduledTask -TaskName $name
        }
        Write-Host '  Waiting 5 s for tunnels to come up...'
        Start-Sleep -Seconds 5
        Write-Host '  Starting GeoShift-Mihomo...'
        Start-ScheduledTask -TaskName 'GeoShift-Mihomo'
        Write-Host 'geoshift: all tasks restarted.'
    }
    default {
        Write-Host "geoshift: unknown command: $cmd" -ForegroundColor Red
        usage
    }
}
