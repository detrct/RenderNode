param(
    [string]$AllowedClientIP = '',
    [int]$Port = 22222,
    [int]$WslSshPort = 2222,
    [int]$EnrollPort = 22223
)

. (Join-Path $PSScriptRoot 'RigPaths.ps1')

# Determine firewall RemoteAddress: defaults to LocalSubnet (supports dynamic laptop IPs!)
# Access is still strictly gated by the Enrollment Secret Key (HMAC-SHA256) and ed25519 SSH keys.
$remoteAddress = 'LocalSubnet'
if (-not [string]::IsNullOrWhiteSpace($AllowedClientIP)) {
    $parsedIp = $null
    if (-not [System.Net.IPAddress]::TryParse($AllowedClientIP, [ref]$parsedIp) -or $parsedIp.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) {
        Write-Error "Invalid IPv4 address: $AllowedClientIP"
        exit 1
    }
    $remoteAddress = $parsedIp.IPAddressToString
}

if ($Port -lt 1 -or $Port -gt 65535 -or $EnrollPort -lt 1 -or $EnrollPort -gt 65535 -or $Port -eq $EnrollPort) {
    Write-Error "Invalid port configuration: SSH=$Port, Enroll=$EnrollPort"
    exit 1
}

# Re-launch elevated if not running as Administrator
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Output 'Requesting Administrator privileges to configure Windows Firewall and port forwarding...'
    $scriptPath = $PSCommandPath
    $argList = @(
        '-NoProfile',
        '-ExecutionPolicy', 'Bypass',
        '-File', "`"$scriptPath`"",
        '-Port', $Port,
        '-WslSshPort', $WslSshPort,
        '-EnrollPort', $EnrollPort
    )
    if ($remoteAddress -ne 'LocalSubnet') {
        $argList += @('-AllowedClientIP', $remoteAddress)
    }
    $proc = Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $argList -Wait -PassThru
    exit $proc.ExitCode
}

$configPath = (Join-Path $RigRoot 'config.json')
$cfg = [ordered]@{
    RemoteAddress = $remoteAddress
    Port          = $Port
    WslSshPort    = $WslSshPort
    EnrollPort    = $EnrollPort
    UpdatedAt     = (Get-Date).ToUniversalTime().ToString('o')
}
[System.IO.File]::WriteAllText($configPath, ($cfg | ConvertTo-Json).Replace("`r`n", "`n"), [System.Text.UTF8Encoding]::new($false))

# Ensure render-host WSL2 distro is running and grab its IPv4
$wslIpRaw = & wsl.exe -d render-host -u root -- hostname -I 2>&1
if ($LASTEXITCODE -ne 0) {
    Write-Error "Failed to query render-host IP: $wslIpRaw"
    exit 1
}
$wslIp = ($wslIpRaw -split '\s+' | Where-Object { $_ -match '^\d+\.\d+\.\d+\.\d+$' } | Select-Object -First 1)
if (-not $wslIp) {
    Write-Error "Could not parse IPv4 address from WSL output: $wslIpRaw"
    exit 1
}

# Configure netsh portproxy from host :$Port -> WSL2 :$WslSshPort (SSH container)
netsh interface portproxy delete v4tov4 listenport=$Port listenaddress=0.0.0.0 | Out-Null
netsh interface portproxy add v4tov4 listenport=$Port listenaddress=0.0.0.0 connectport=$WslSshPort connectaddress=$wslIp
if ($LASTEXITCODE -ne 0) {
    Write-Error 'Failed to add netsh portproxy rule.'
    exit 1
}

# Remove legacy/prior rules and create Private-profile key-gated firewall rules
$sshRule = "RenderNode-SSH-$Port"
$enrollRule = "RenderNode-Enroll-$EnrollPort"
Get-NetFirewallRule -DisplayName $sshRule -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue
Get-NetFirewallRule -DisplayName $enrollRule -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue

New-NetFirewallRule `
    -DisplayName $sshRule `
    -Direction Inbound `
    -Protocol TCP `
    -LocalPort $Port `
    -Action Allow `
    -Profile Private `
    -RemoteAddress $remoteAddress `
    -Description "Key-gated SSH access to isolated RenderNode container (Private LAN: $remoteAddress)" | Out-Null

New-NetFirewallRule `
    -DisplayName $enrollRule `
    -Direction Inbound `
    -Protocol TCP `
    -LocalPort $EnrollPort `
    -Action Allow `
    -Profile Private `
    -RemoteAddress $remoteAddress `
    -Description "HMAC secret-key-gated agent enrollment endpoint (Private LAN: $remoteAddress)" | Out-Null

Write-Output '=== Network Configuration Complete (Key-Gated) ==='
Write-Output "Allowed Scope (Private LAN): $remoteAddress (works with dynamic laptop IPs)"
Write-Output "SSH Port (ed25519 key only): $Port -> ${wslIp}:$WslSshPort"
Write-Output "Enroll Port (HMAC secret):   $EnrollPort -> local PowerShell console"
Write-Output ''
netsh interface portproxy show v4tov4
Get-NetFirewallRule -DisplayName $sshRule, $enrollRule | Select-Object DisplayName, Enabled, Profile, Direction, Action | Format-Table -AutoSize
