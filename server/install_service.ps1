param(
    [switch]$Uninstall,
    [switch]$HttpOnly
)

$ErrorActionPreference = "Stop"
$TaskName = "RemoteC_SystemService"
$RootDir = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$PythonExe = Join-Path $RootDir ".venv\Scripts\python.exe"
$LogDir = Join-Path $RootDir "logs"

function Stop-RemoteCProcesses {
    $pids = New-Object System.Collections.Generic.HashSet[int]

    # 1. Any process currently holding TCP port 8765 (catches venv child python.exe processes!)
    try {
        Get-NetTCPConnection -LocalPort 8765 -ErrorAction SilentlyContinue | ForEach-Object {
            if ($_.OwningProcess -gt 0) { [void]$pids.Add([int]$_.OwningProcess) }
        }
    } catch {}

    # 2. Any python process running server.main or server.session_launcher
    Get-CimInstance Win32_Process | Where-Object {
        $_.CommandLine -and (
            $_.CommandLine -like "*server.main*" -or
            $_.CommandLine -like "*server.session_launcher*"
        )
    } | ForEach-Object {
        [void]$pids.Add([int]$_.ProcessId)
    }

    foreach ($p in $pids) {
        if (-not (Get-Process -Id $p -ErrorAction SilentlyContinue)) {
            continue
        }
        Write-Host "  Stopping existing process tree PID $p ..." -ForegroundColor Yellow
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        try {
            & taskkill.exe /F /T /PID $p 2>$null | Out-Null
        } catch {}
        $ErrorActionPreference = $prevEap
    }
}

# Check Administrator privilege
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host "[ERROR] Administrator privilege is required. Please accept the UAC prompt or right-click install_service.bat -> Run as administrator." -ForegroundColor Red
    Read-Host "Press Enter to exit"
    exit 1
}

try {
    if ($Uninstall) {
        Write-Host "Uninstalling $TaskName ..." -ForegroundColor Cyan
        try { Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue } catch {}
        try { Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue } catch {}
        Stop-RemoteCProcesses
        Write-Host "[OK] RemoteC System Service has been uninstalled." -ForegroundColor Green
        Read-Host "Press Enter to exit"
        exit 0
    }

    if (-not (Test-Path $PythonExe)) {
        throw "Virtualenv Python not found at: $PythonExe"
    }

    New-Item -ItemType Directory -Force -Path $LogDir | Out-Null

    # 1. Stop any old manual start.bat / start_https.bat / service processes so port 8765 is free
    Write-Host "[1/4] Cleaning up any existing RemoteC processes..." -ForegroundColor Cyan
    try { Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue } catch {}
    Stop-RemoteCProcesses
    Start-Sleep -Milliseconds 600

    # 2. Open Windows Firewall inbound TCP 8765 (HTTPS Auth/API) + UDP 8766 (Native 120FPS Stream)
    Write-Host "[2/4] Configuring Windows Firewall (TCP 8765 + UDP 8766)..." -ForegroundColor Cyan
    $ruleTcp = "RemoteC Server (TCP 8765)"
    if (-not (Get-NetFirewallRule -DisplayName $ruleTcp -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -DisplayName $ruleTcp -Direction Inbound -Protocol TCP -LocalPort 8765 -Action Allow | Out-Null
        Write-Host "  [OK] TCP 8765 firewall rule added." -ForegroundColor Green
    } else {
        Write-Host "  [OK] TCP 8765 firewall rule already exists." -ForegroundColor Green
    }
    $ruleUdp = "RemoteC Native UDP (UDP 8766)"
    if (-not (Get-NetFirewallRule -DisplayName $ruleUdp -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -DisplayName $ruleUdp -Direction Inbound -Protocol UDP -LocalPort 8766 -Action Allow | Out-Null
        Write-Host "  [OK] UDP 8766 firewall rule added." -ForegroundColor Green
    } else {
        Write-Host "  [OK] UDP 8766 firewall rule already exists." -ForegroundColor Green
    }
    $ruleTcpNative = "RemoteC Native Stream (TCP 8767)"
    if (-not (Get-NetFirewallRule -DisplayName $ruleTcpNative -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -DisplayName $ruleTcpNative -Direction Inbound -Protocol TCP -LocalPort 8767 -Action Allow | Out-Null
        Write-Host "  [OK] TCP 8767 firewall rule added." -ForegroundColor Green
    } else {
        Write-Host "  [OK] TCP 8767 firewall rule already exists." -ForegroundColor Green
    }

    # 3. Ensure config & TLS cert exist before starting background service
    Write-Host "[3/4] Ensuring config & TLS certificate..." -ForegroundColor Cyan
    Push-Location $RootDir
    & $PythonExe -c "from pathlib import Path; from server.config import load_config; from server.tls_util import ensure_self_signed_cert; c = load_config(); ensure_self_signed_cert(Path(c.tls_cert_path), Path(c.tls_key_path))"
    Pop-Location

    # 4. Register NT AUTHORITY\SYSTEM AtStartup Task running session_launcher
    #    (automatically launches server.main inside active Session 1 as SYSTEM!)
    Write-Host "[4/4] Registering & starting RemoteC SYSTEM Service..." -ForegroundColor Cyan
    $launchArgs = if ($HttpOnly) { "-m server.session_launcher" } else { "-m server.session_launcher --https" }
    $action = New-ScheduledTaskAction -Execute $PythonExe -Argument $launchArgs -WorkingDirectory $RootDir
    $trigger = New-ScheduledTaskTrigger -AtStartup
    $principalSys = New-ScheduledTaskPrincipal -UserId "NT AUTHORITY\SYSTEM" -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet `
        -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries `
        -StartWhenAvailable `
        -ExecutionTimeLimit ([TimeSpan]::Zero) `
        -RestartCount 999 `
        -RestartInterval (New-TimeSpan -Minutes 1)

    Register-ScheduledTask `
        -TaskName $TaskName `
        -Action $action `
        -Trigger $trigger `
        -Principal $principalSys `
        -Settings $settings `
        -Description "RemoteC Windows SYSTEM Service (Boot Auto-Start + Lock Screen Remote Unlock + 60FPS H.264)" `
        -Force | Out-Null

    Start-ScheduledTask -TaskName $TaskName

    # Wait up to 10 seconds and verify live TCP connection to 127.0.0.1:8765
    $listening = $false
    for ($i = 0; $i -lt 20; $i++) {
        Start-Sleep -Milliseconds 500
        try {
            $tcp = New-Object System.Net.Sockets.TcpClient
            $iar = $tcp.BeginConnect("127.0.0.1", 8765, $null, $null)
            if ($iar.AsyncWaitHandle.WaitOne(300, $false) -and $tcp.Connected) {
                $listening = $true
                $tcp.Close()
                break
            }
            $tcp.Close()
        } catch {}
    }

    $cfg = Get-Content (Join-Path $RootDir "config.json") -Raw | ConvertFrom-Json
    $scheme = if ($HttpOnly) { "http" } else { "https" }
    $lanIp = (& $PythonExe -c "import sys; sys.path.insert(0, r'$RootDir'); from server.config import get_lan_ips; print(get_lan_ips()[0])").Trim()

    Write-Host ""
    Write-Host "================================================================" -ForegroundColor Cyan
    if ($listening) {
        Write-Host "  [SUCCESS] RemoteC SYSTEM Service is installed & RUNNING!" -ForegroundColor Green
    } else {
        Write-Host "  [WARNING] Task registered, but port 8765 not listening yet." -ForegroundColor Yellow
        Write-Host "  Check log: $LogDir\service.log" -ForegroundColor Yellow
    }
    Write-Host "  iPad URL  : ${scheme}://${lanIp}:$($cfg.port)" -ForegroundColor White
    Write-Host "  Access PIN: $($cfg.pin)" -ForegroundColor White
    Write-Host "  Privilege : NT AUTHORITY\SYSTEM (Session 1 Lock/Unlock Ready)" -ForegroundColor Gray
    Write-Host "  Log file  : $LogDir\service.log" -ForegroundColor Gray
    Write-Host "================================================================" -ForegroundColor Cyan
} catch {
    Write-Host ""
    Write-Host "[ERROR] Installation failed: $($_.Exception.Message)" -ForegroundColor Red
}

Write-Host ""
Read-Host "Press Enter to close this window"
