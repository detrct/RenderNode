param(
    [switch]$RotateSecret,
    [int]$EnrollPort = 22223,
    [int]$SshPort = 22222
)

# Single foreground PowerShell console for the Render Rig.
# Leave this window open:
#   - keeps WSL2 + render-worker alive
#   - monitors laptop AC/battery power (auto-pauses renders on battery)
#   - accepts secret-key-gated agent entry requests
#   - handles admitted agents' install/folder-access approvals & security failsafe alerts

$ErrorActionPreference = 'Stop'

$mutexName = 'Global\RenderNodeRigConsole'
$createdNew = $false
$mutex = New-Object System.Threading.Mutex($true, $mutexName, [ref]$createdNew)
if (-not $createdNew) {
    Write-Warning 'Start-RenderNode.ps1 is already running in another PowerShell window.'
    exit 0
}

. (Join-Path $PSScriptRoot 'RenderRigCore.ps1')

function Disable-ConsoleQuickEdit {
    try {
        $sig = @'
using System;
using System.Runtime.InteropServices;
public static class Win32Console {
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern IntPtr GetStdHandle(int nStdHandle);
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool GetConsoleMode(IntPtr hConsoleHandle, out uint lpMode);
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool SetConsoleMode(IntPtr hConsoleHandle, uint dwMode);
}
'@
        Add-Type -TypeDefinition $sig -ErrorAction SilentlyContinue
        $hIn = [Win32Console]::GetStdHandle(-10)
        [uint32]$mode = 0
        if ([Win32Console]::GetConsoleMode($hIn, [ref]$mode)) {
            $mode = ($mode -band (-bnot 0x0040)) -bor 0x0080  # Clear ENABLE_QUICK_EDIT_MODE, set ENABLE_EXTENDED_FLAGS
            [void][Win32Console]::SetConsoleMode($hIn, $mode)
        }
    } catch {}
}

Disable-ConsoleQuickEdit

$listener = $null
$keepaliveProc = $null

try {
    $secretPath = (Join-Path $RigRoot 'enroll-secret.txt')
    $enrollSecret = Ensure-EnrollSecret -Path $secretPath -Rotate:$RotateSecret
    $pwrState = Update-PowerStateFile
    $lastOnAc = [bool]$pwrState.on_ac_power

    # Keep render-host WSL2 alive (prevents WSL idle auto-shutdown while console is open)
    $existingKeep = Get-CimInstance Win32_Process -Filter "Name = 'wsl.exe'" | Where-Object { $_.CommandLine -like '*render-host*sleep infinity*' }
    if (-not $existingKeep) {
        $keepaliveProc = Start-Process -FilePath 'wsl.exe' -WindowStyle Hidden -ArgumentList @('-d', 'render-host', '-u', 'root', '--', 'sleep', 'infinity') -PassThru
        Start-Sleep -Seconds 2
    }

    Write-Output 'Syncing agent registry and keys...'
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'Manage-Agents.ps1') -Action sync | Out-Null

    Write-RigComposeEnv
    Write-Output 'Starting render-worker container...'
    & wsl.exe -d render-host -u root -- sh -c "systemctl is-active --quiet docker || systemctl start docker; cd $RigRootWsl/docker && docker compose up -d"
    if ($LASTEXITCODE -ne 0) {
        throw 'Failed to start render-worker container.'
    }

    $wslIpRaw = & wsl.exe -d render-host -u root -- hostname -I 2>&1
    $wslIp = ($wslIpRaw -split '\s+' | Where-Object { $_ -match '^\d+\.\d+\.\d+\.\d+$' } | Select-Object -First 1)

    $configPath = (Join-Path $RigRoot 'config.json')
    if (Test-Path $configPath) {
        $cfg = Get-Content -Path $configPath -Raw | ConvertFrom-Json
        $cfgPort = if ($cfg.Port) { [int]$cfg.Port } else { $SshPort }
        $cfgEnroll = if ($cfg.EnrollPort) { [int]$cfg.EnrollPort } else { $EnrollPort }
        $cfgRemote = if ($cfg.RemoteAddress) { [string]$cfg.RemoteAddress } elseif ($cfg.AllowedClientIP) { [string]$cfg.AllowedClientIP } else { 'LocalSubnet' }
        $proxyTable = netsh interface portproxy show v4tov4 | Out-String
        if ($wslIp -and ($proxyTable -notmatch [regex]::Escape("$wslIp") -or $proxyTable -notmatch "\s+$cfgPort\s+")) {
            Write-Output "WSL2 IP changed to $wslIp; updating portproxy rule..."
            $netArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $PSScriptRoot 'Configure-Network.ps1'), '-Port', $cfgPort, '-EnrollPort', $cfgEnroll)
            if ($cfgRemote -and $cfgRemote -ne 'LocalSubnet') {
                $netArgs += @('-AllowedClientIP', $cfgRemote)
            }
            & powershell.exe @netArgs
        }
        $SshPort = $cfgPort
        $EnrollPort = $cfgEnroll
    } else {
        Write-Warning 'Run scripts\Configure-Network.ps1 once (Admin prompt) to open LAN ports 22222 & 22223 (Private profile only, works with dynamic laptop IPs).'
    }

    $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Any, $EnrollPort)
    $listener.Start()

    $lanIp = (Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.InterfaceAlias -notlike '*Loopback*' -and $_.InterfaceAlias -notlike '*vEthernet*' -and $_.IPAddress -notlike '169.254.*' } | Select-Object -First 1 -ExpandProperty IPAddress)
    $registered = Get-RegisteredAgents
    $agentList = if ($registered.Count -gt 0) { $registered -join ', ' } else { '(none yet)' }
    $containerStatus = (& wsl.exe -d render-host -u root -- docker ps --filter 'name=^render-worker$' --format '{{.Status}}' 2>&1 | Out-String).Trim()
    $pwrLabel = if ($pwrState.on_ac_power) { "AC Power ($($pwrState.battery_percent)%)" } else { "ON BATTERY ($($pwrState.battery_percent)% - RENDERS PAUSED!)" }
    $winRenderCtx = New-WinRenderContext
    $nativeBlLabel = if ($winRenderCtx.BlenderExe) { $winRenderCtx.BlenderExe } elseif ($RigNativeRender) { '(not found)' } else { 'OFF (see settings.example.json)' }
    $state = New-RigState
    $script:RigTick = @{ Ctx = $winRenderCtx; OnAc = $lastOnAc; LastPower = [DateTime]::MinValue; Power = $pwrState }

    Write-Output ''
    Write-Output '=================================================================='
    Write-Output '              RENDER RIG CONSOLE (ACTIVE)'
    Write-Output '=================================================================='
    Write-Output "Rig Address:           $lanIp  (or $($env:COMPUTERNAME).local)"
    Write-Output "SSH Port (agents):     $SshPort  (ed25519 key + agent-gate failsafe)"
    Write-Output "Enroll Port (new):     $EnrollPort  (HMAC-SHA256 secret key required)"
    Write-Output "Enrollment Secret Key: $enrollSecret"
    Write-Output "Power Safety Guard:    $pwrLabel"
    Write-Output "Native Blender GPU:    $nativeBlLabel (render-win, --disable-autoexec)"
    Write-Output "Container:             $containerStatus"
    Write-Output "Admitted Agents:       $agentList"
    Write-Output "Shared Root:           $RigSharedRoot  <->  /render (isolated)"
    Write-Output '------------------------------------------------------------------'
    Write-Output 'Battery Safety: Renders auto-pause on battery & tell agents to ask you to plug in.'
    Write-Output 'Security Failsafe: Out-of-bounds attempts warn & kick offending agent (3 strikes = auto-suspend).'
    Write-Output 'Leave this single PowerShell window open. Press Ctrl+C to stop.'
    Write-Output '=================================================================='
    Write-Output ''

    Write-RigLog 'RIG_CONSOLE_STARTED'

    $promptCallback = {
        param($title, $body, $meta)
        return Show-RigApprovalDialog -Title $title -Body $body
    }
    $alertCallback = {
        param($title, $body, $alert)
        return Show-SecurityAlertDialog -Title $title -Body $body
    }

    $statusMon = New-StatusMonitorState
    $curPwr = $pwrState
    Update-RigConsoleStatus -MonState $statusMon -WinRenderCtx $winRenderCtx -PowerState $curPwr

    $lastDropboxPoll = [DateTime]::MinValue
    $lastStatusPoll = [DateTime]::UtcNow
    while ($true) {
        while ($listener.Pending()) {
            $client = $listener.AcceptTcpClient()
            Handle-EnrollTcpClient -Client $client -Secret $enrollSecret -State $state -PromptCallback $promptCallback -SshPort $SshPort
        }

        # Battery guard + native renders. Popups also run this, so an open popup cannot freeze it.
        Invoke-RigBackgroundTick
        $curPwr = $script:RigTick.Power

        if (([DateTime]::UtcNow - $lastDropboxPoll).TotalSeconds -ge 1) {
            $pollRes = Invoke-PollApprovalDropboxes -PromptCallback $promptCallback -AlertCallback $alertCallback
            if ($pollRes -and $pollRes.emergency_stop) {
                Write-RigLog 'EMERGENCY_STOP_INITIATED'
                break
            }
            $lastDropboxPoll = [DateTime]::UtcNow
        }

        if (([DateTime]::UtcNow - $lastStatusPoll).TotalSeconds -ge 3) {
            Update-RigConsoleStatus -MonState $statusMon -WinRenderCtx $winRenderCtx -PowerState $curPwr
            $lastStatusPoll = [DateTime]::UtcNow
        }

        Start-Sleep -Milliseconds 250
    }
} finally {
    Write-RigLog 'RIG_CONSOLE_STOPPING'
    if ($null -ne $winRenderCtx) {
        try { Stop-ActiveWinRender -Ctx $winRenderCtx } catch {}
    }
    if ($null -ne $listener) {
        try { $listener.Stop() } catch {}
    }
    try {
        & wsl.exe -d render-host -u root -- sh -c "cd $RigRootWsl/docker && docker compose down" 2>$null | Out-Null
    } catch {}
    if ($null -ne $keepaliveProc) {
        try { Stop-Process -Id $keepaliveProc.Id -Force -ErrorAction SilentlyContinue } catch {}
    }
    $extraKeep = Get-CimInstance Win32_Process -Filter "Name = 'wsl.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -like '*render-host*sleep infinity*' }
    foreach ($k in $extraKeep) {
        try { Stop-Process -Id $k.ProcessId -Force -ErrorAction SilentlyContinue } catch {}
    }
    try { $mutex.ReleaseMutex() | Out-Null } catch {}
    try { $mutex.Dispose() } catch {}
    Write-Output 'Render Rig stopped cleanly.'
}
