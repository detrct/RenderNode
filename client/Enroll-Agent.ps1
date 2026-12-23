param(
    [Parameter(Mandatory = $true)]
    [string]$AgentName,

    [Parameter(Mandatory = $true)]
    [string]$Secret,

    [Parameter(Mandatory = $true)]
    [Alias('RigIP')]
    [string]$RigHost,

    [int]$EnrollPort = 22223,
    [int]$SshPort = 22222,
    [string]$Reason = 'Render agent',
    [string]$SshDir = "$env:USERPROFILE\.ssh",
    [switch]$SkipSshConfig,
    [switch]$SkipSshTest
)

# Client-side enrollment script: run this on the PC where your AI agent lives.
# Generates an ed25519 SSH key locally, proves knowledge of the Enrollment Secret Key
# using HMAC-SHA256 challenge-response (never sends the secret in cleartext),
# waits for the render rig owner to click Yes/No, then configures ~/.ssh/config.

$ErrorActionPreference = 'Stop'

$AgentName = $AgentName.Trim()
if ($AgentName -notmatch '^[a-z][a-z0-9_-]{1,23}$') {
    Write-Error "Invalid AgentName '$AgentName'. Use 2-24 chars: lowercase letters, digits, '-' or '_', starting with a letter."
    exit 1
}

function Get-HmacHex {
    param([string]$Key, [string]$Message)
    $utf8 = [System.Text.UTF8Encoding]::new($false)
    $hmac = New-Object System.Security.Cryptography.HMACSHA256
    try {
        $hmac.Key = $utf8.GetBytes($Key)
        $hash = $hmac.ComputeHash($utf8.GetBytes($Message))
        return ([System.BitConverter]::ToString($hash)).Replace('-', '').ToLowerInvariant()
    } finally {
        $hmac.Dispose()
    }
}

function Read-HttpErrorBody {
    param($ErrorRecord)
    if ($null -ne $ErrorRecord.ErrorDetails -and -not [string]::IsNullOrWhiteSpace($ErrorRecord.ErrorDetails.Message)) {
        return $ErrorRecord.ErrorDetails.Message.Trim()
    }
    try {
        $resp = $ErrorRecord.Exception.Response
        if ($null -eq $resp) { return $ErrorRecord.Exception.Message }
        $stream = $resp.GetResponseStream()
        if ($null -eq $stream) { return $ErrorRecord.Exception.Message }
        if ($stream.CanSeek) { $stream.Position = 0 }
        $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8)
        $text = $reader.ReadToEnd()
        $reader.Close()
        if (-not [string]::IsNullOrWhiteSpace($text)) { return $text.Trim() }
        return $ErrorRecord.Exception.Message
    } catch {
        return $ErrorRecord.Exception.Message
    }
}

if (-not (Test-Path $SshDir)) {
    New-Item -ItemType Directory -Path $SshDir -Force | Out-Null
}

$privKey = Join-Path $SshDir "${AgentName}_ed25519"
$pubKeyPath = "${privKey}.pub"
if (-not (Test-Path $privKey)) {
    Write-Output "Generating local ed25519 SSH keypair for '$AgentName'..."
    & ssh-keygen.exe -t ed25519 -N '""' -C "render-agent-$AgentName" -f $privKey
    if ($LASTEXITCODE -ne 0) {
        Write-Error 'ssh-keygen failed.'
        exit 1
    }
}
if (-not (Test-Path $pubKeyPath)) {
    Write-Error "Public key missing: $pubKeyPath"
    exit 1
}
& icacls.exe $privKey /inheritance:r /grant:r "$($env:USERNAME):(R)" | Out-Null

$pubKey = ([System.IO.File]::ReadAllText($pubKeyPath)).Trim()
$baseUrl = "http://${RigHost}:${EnrollPort}"

Write-Output "Requesting challenge from $baseUrl..."
try {
    $challenge = Invoke-RestMethod -Method Get -Uri "$baseUrl/challenge" -TimeoutSec 10
} catch {
    $errBody = Read-HttpErrorBody $_
    Write-Error "Failed to contact render rig enrollment endpoint: $errBody"
    exit 1
}

$nonce = [string]$challenge.nonce
if (-not $nonce) {
    Write-Error 'Render rig did not return a valid challenge nonce.'
    exit 1
}

$signature = Get-HmacHex -Key $Secret.Trim() -Message "$nonce|$AgentName|$pubKey"
$bodyObj = [ordered]@{
    agent      = $AgentName
    public_key = $pubKey
    reason     = $Reason
    nonce      = $nonce
    signature  = $signature
}
$bodyJson = $bodyObj | ConvertTo-Json -Compress

Write-Output "Sending HMAC-signed enrollment request for '$AgentName' (waiting for owner approval on render rig)..."
try {
    $resp = Invoke-RestMethod -Method Post -Uri "$baseUrl/enroll" -ContentType 'application/json; charset=utf-8' -Body $bodyJson -TimeoutSec 180
} catch {
    $errBody = Read-HttpErrorBody $_
    Write-Error "Enrollment rejected: $errBody"
    exit 1
}

if ($resp.status -ne 'approved') {
    Write-Error "Enrollment not approved: $($resp | ConvertTo-Json -Compress)"
    exit 1
}

Write-Output "APPROVED! Agent '$AgentName' admitted to render rig ($($resp.render_dir), SSH port $($resp.ssh_port))."

if ($null -ne $resp.rig_info) {
    $ri = $resp.rig_info
    Write-Output ''
    Write-Output '--- Render Rig Specs (live) ---'
    if ($ri.cpu) { Write-Output "Processor: $($ri.cpu.model) ($($ri.cpu.cores) logical cores)" }
    if ($ri.ram -and $null -ne $ri.ram.total_gb) { Write-Output "RAM:       $($ri.ram.available_gb) GiB available / $($ri.ram.total_gb) GiB total" }
    if ($ri.gpus -and $ri.gpus.Count -gt 0) {
        foreach ($g in $ri.gpus) {
            Write-Output "GPU:       $($g.name) ($($g.vram_free_mb) MiB free / $($g.vram_total_mb) MiB VRAM, driver $($g.driver_version))"
        }
    } else {
        Write-Output 'GPU:       None (CPU-only)'
    }
    if ($ri.disk -and $null -ne $ri.disk.total_gb) { Write-Output "Disk:      $($ri.disk.available_gb) GiB available / $($ri.disk.total_gb) GiB total (/render)" }
    Write-Output ''
}

if (-not $SkipSshConfig) {
    $cfgPath = Join-Path $SshDir 'config'
    $alias = "render-$AgentName"
    $identityForward = $privKey.Replace('\', '/')
    $block = @"

Host $alias
    HostName $RigHost
    Port $($resp.ssh_port)
    User $AgentName
    IdentityFile "$identityForward"
    IdentitiesOnly yes
"@
    $existing = if (Test-Path $cfgPath) { Get-Content -Path $cfgPath -Raw -Encoding UTF8 } else { '' }
    if ($existing -notmatch "(?m)^Host\s+$([regex]::Escape($alias))\s*$") {
        Add-Content -Path $cfgPath -Value $block -Encoding UTF8
        Write-Output "Added SSH host alias '$alias' to $cfgPath."
    } else {
        Write-Output "SSH host alias '$alias' already exists in $cfgPath."
    }
}

if (-not $SkipSshTest -and -not $SkipSshConfig) {
    Write-Output "Testing SSH connection to render-$AgentName..."
    & ssh.exe -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 "render-$AgentName" 'whoami && pwd && rig-info && render-status'
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "SSH test exited with code $LASTEXITCODE."
        exit $LASTEXITCODE
    }
}

exit 0
