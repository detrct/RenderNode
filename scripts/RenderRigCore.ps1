# Core library for the single-window Render Rig Console (Start-RenderNode.ps1).
# Handles:
#   1. Enrollment secret generation & NTFS ACL locking
#   2. HMAC-SHA256 one-time-nonce challenge-response enrollment server (TCP)
#   3. Rate limiting & constant-time signature checks (wrong secret NEVER prompts)
#   4. Per-agent approval dropbox polling (only admitted agents can trigger approvals)
#   5. Topmost native Windows Forms Yes/No approval dialog

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

. (Join-Path $PSScriptRoot 'RigPaths.ps1')

$script:RigQueueRoot = Join-Path $RigRoot 'install-queue'
$script:RigRegistryPath = Join-Path $RigRoot 'agents.json'
$script:RigManageAgentsScript = Join-Path $PSScriptRoot 'Manage-Agents.ps1'
$script:RigLogFile = Join-Path $RigRoot 'approval.log'
$script:RigSecurityLogFile = Join-Path $RigRoot 'security-alerts.log'
$script:RigStrikesFile = Join-Path $RigRoot 'security-strikes.json'
$script:RigPowerFile = Join-Path $RigRoot 'power\power-state.json'
$script:RigWslDistro = 'render-host'
$script:RigContainerName = 'render-worker'

$script:AptRegex = '^[a-z0-9][a-z0-9.+_-]{0,63}$'
$script:PipRegex = '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}(==[0-9A-Za-z._+-]+|>=[0-9A-Za-z._+-]+)?$'
$script:SkillNameRegex = '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$'
$script:AgentNameRegex = '^[a-z][a-z0-9_-]{1,23}$'
$script:PubKeyRegex = '^ssh-ed25519 [A-Za-z0-9+/=]{40,120}( [A-Za-z0-9._@-]{1,64})?$'
$script:GithubUrlRegex = '^https://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+(\.git)?$'
$script:RelPathRegex = '^[A-Za-z0-9._/-]{1,128}$'
$script:IdRegex = '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
$script:ReservedNames = @('root','daemon','bin','sys','sync','games','man','lp','mail','news','uucp','proxy','www-data','backup','list','irc','nobody','sshd','ubuntu','renderuser','render_agents','admin','all')

function Write-RigLog {
    param([string]$Message)
    $stamp = (Get-Date).ToUniversalTime().ToString('o')
    $line = "$stamp $Message"
    try {
        Add-Content -Path $script:RigLogFile -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue
    } catch {}
    $localTime = (Get-Date).ToString('HH:mm:ss')
    Write-Output "[$localTime] $Message"
}

function Ensure-EnrollSecret {
    param(
        [string]$Path = (Join-Path $RigRoot 'enroll-secret.txt'),
        [switch]$Rotate
    )
    if ((Test-Path $Path) -and (-not $Rotate)) {
        $existing = ([System.IO.File]::ReadAllText($Path)).Trim()
        if ($existing.Length -ge 16) {
            return $existing
        }
    }

    $chars = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789'
    $bytes = New-Object byte[] 32
    $rng = [System.Security.Cryptography.RNGCryptoServiceProvider]::new()
    try {
        $rng.GetBytes($bytes)
    } finally {
        $rng.Dispose()
    }
    $sb = New-Object System.Text.StringBuilder
    foreach ($b in $bytes) {
        [void]$sb.Append($chars[$b % $chars.Length])
    }
    $secret = $sb.ToString()

    $dir = Split-Path -Parent $Path
    if (-not (Test-Path $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    [System.IO.File]::WriteAllText($Path, $secret, [System.Text.UTF8Encoding]::new($false))
    & icacls.exe $Path /inheritance:r /grant:r "$($env:USERNAME):(F)" | Out-Null
    return $secret
}

function Get-HmacHex {
    param(
        [string]$Secret,
        [string]$Message
    )
    $utf8 = [System.Text.UTF8Encoding]::new($false)
    $hmac = New-Object System.Security.Cryptography.HMACSHA256
    try {
        $hmac.Key = $utf8.GetBytes($Secret)
        $hash = $hmac.ComputeHash($utf8.GetBytes($Message))
        return ([System.BitConverter]::ToString($hash)).Replace('-', '').ToLowerInvariant()
    } finally {
        $hmac.Dispose()
    }
}

function Test-ConstantTimeEqual {
    param(
        [string]$A,
        [string]$B
    )
    if ($null -eq $A -or $null -eq $B) { return $false }
    $utf8 = [System.Text.UTF8Encoding]::new($false)
    $ba = $utf8.GetBytes($A)
    $bb = $utf8.GetBytes($B)
    if ($ba.Length -ne $bb.Length) { return $false }
    $diff = 0
    for ($i = 0; $i -lt $ba.Length; $i++) {
        $diff = $diff -bor ($ba[$i] -bxor $bb[$i])
    }
    return ($diff -eq 0)
}

function Show-RigApprovalDialog {
    param(
        [string]$Title,
        [string]$Body
    )
    try { [System.Media.SystemSounds]::Exclamation.Play() } catch {}
    $owner = New-Object System.Windows.Forms.Form
    $owner.TopMost = $true
    $owner.ShowInTaskbar = $false
    $owner.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
    $owner.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
    $owner.Size = New-Object System.Drawing.Size(1, 1)
    $owner.Opacity = 0
    $owner.Show()
    $owner.BringToFront()
    $owner.Activate()
    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 1000
    $timer.add_Tick({ try { Invoke-RigBackgroundTick | Out-Null } catch {} })
    $timer.Start()
    try {
        $result = [System.Windows.Forms.MessageBox]::Show(
            $owner,
            $Body,
            $Title,
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Question,
            [System.Windows.Forms.MessageBoxDefaultButton]::Button2
        )
        return ($result -eq [System.Windows.Forms.DialogResult]::Yes)
    } finally {
        $timer.Stop()
        $timer.Dispose()
        $owner.Close()
        $owner.Dispose()
    }
}

function New-RigState {
    return @{
        Nonces       = @{}
        FailedByIp   = @{}
        MaxNonceAge  = 60
        MaxNonces    = 100
        MaxFails     = 5
        FailWindow   = 60
    }
}

function Get-RegisteredAgents {
    if (-not (Test-Path $script:RigRegistryPath)) { return @() }
    try {
        $raw = Get-Content -Path $script:RigRegistryPath -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) { return @() }
        $obj = $raw | ConvertFrom-Json
        if ($null -eq $obj.agents) { return @() }
        return @($obj.agents | ForEach-Object { [string]$_.name })
    } catch {
        return @()
    }
}

function Test-RateLimited {
    param(
        [hashtable]$State,
        [string]$ClientIp
    )
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    if (-not $State.FailedByIp.ContainsKey($ClientIp)) { return $false }
    $recent = @($State.FailedByIp[$ClientIp] | Where-Object { ($now - $_) -lt $State.FailWindow })
    $State.FailedByIp[$ClientIp] = $recent
    return ($recent.Count -ge $State.MaxFails)
}

function Add-AuthFailure {
    param(
        [hashtable]$State,
        [string]$ClientIp
    )
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $recent = @()
    if ($State.FailedByIp.ContainsKey($ClientIp)) {
        $recent = @($State.FailedByIp[$ClientIp] | Where-Object { ($now - $_) -lt $State.FailWindow })
    }
    $recent += $now
    $State.FailedByIp[$ClientIp] = $recent
}

function New-OneTimeNonce {
    param([hashtable]$State)
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $expired = @($State.Nonces.Keys | Where-Object { ($now - $State.Nonces[$_]) -gt $State.MaxNonceAge })
    foreach ($k in $expired) { $State.Nonces.Remove($k) }
    while ($State.Nonces.Count -ge $State.MaxNonces) {
        $oldest = $State.Nonces.Keys | Select-Object -First 1
        if ($oldest) { $State.Nonces.Remove($oldest) } else { break }
    }
    $bytes = New-Object byte[] 16
    $rng = [System.Security.Cryptography.RNGCryptoServiceProvider]::new()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    $nonce = ([System.BitConverter]::ToString($bytes)).Replace('-', '').ToLowerInvariant()
    $State.Nonces[$nonce] = $now
    return $nonce
}

function Consume-OneTimeNonce {
    param(
        [hashtable]$State,
        [string]$Nonce
    )
    if ([string]::IsNullOrWhiteSpace($Nonce)) { return $false }
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    if (-not $State.Nonces.ContainsKey($Nonce)) { return $false }
    $issuedAt = [int64]$State.Nonces[$Nonce]
    $State.Nonces.Remove($Nonce)
    return (($now - $issuedAt) -le $State.MaxNonceAge)
}

function Send-HttpJsonResponse {
    param(
        [System.Net.Sockets.NetworkStream]$Stream,
        [int]$StatusCode,
        [string]$StatusText,
        $BodyObj
    )
    $json = $BodyObj | ConvertTo-Json -Compress -Depth 4
    $bodyBytes = [System.Text.UTF8Encoding]::new($false).GetBytes($json)
    $header = "HTTP/1.1 $StatusCode $StatusText`r`nContent-Type: application/json; charset=utf-8`r`nContent-Length: $($bodyBytes.Length)`r`nConnection: close`r`n`r`n"
    $headerBytes = [System.Text.Encoding]::ASCII.GetBytes($header)
    $Stream.Write($headerBytes, 0, $headerBytes.Length)
    $Stream.Write($bodyBytes, 0, $bodyBytes.Length)
    $Stream.Flush()
}

function Read-HttpRequest {
    param([System.Net.Sockets.NetworkStream]$Stream)
    $maxHeaderBytes = 8192
    $maxBodyBytes = 16384
    $mem = New-Object System.IO.MemoryStream
    $buf = New-Object byte[] 1024
    $headerEnd = -1

    while ($mem.Length -lt $maxHeaderBytes) {
        $read = $Stream.Read($buf, 0, $buf.Length)
        if ($read -le 0) { break }
        $mem.Write($buf, 0, $read)
        $all = $mem.ToArray()
        for ($i = 0; $i -le ($all.Length - 4); $i++) {
            if ($all[$i] -eq 13 -and $all[$i + 1] -eq 10 -and $all[$i + 2] -eq 13 -and $all[$i + 3] -eq 10) {
                $headerEnd = $i
                break
            }
        }
        if ($headerEnd -ge 0) { break }
    }

    if ($headerEnd -lt 0) {
        $mem.Dispose()
        return $null
    }

    $allBytes = $mem.ToArray()
    $headerText = [System.Text.Encoding]::ASCII.GetString($allBytes, 0, $headerEnd)
    $bodyStart = $headerEnd + 4
    $alreadyReadBody = $allBytes.Length - $bodyStart

    $lines = $headerText -split "`r`n"
    if ($lines.Count -lt 1) {
        $mem.Dispose()
        return $null
    }
    $reqParts = $lines[0] -split ' '
    if ($reqParts.Count -lt 2) {
        $mem.Dispose()
        return $null
    }
    $method = $reqParts[0].ToUpperInvariant()
    $path = ($reqParts[1] -split '\?')[0]

    $contentLength = 0
    for ($i = 1; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^\s*Content-Length\s*:\s*(\d+)\s*$') {
            $contentLength = [int]$matches[1]
            break
        }
    }
    if ($contentLength -lt 0 -or $contentLength -gt $maxBodyBytes) {
        $mem.Dispose()
        return @{ error = 'Payload too large'; status = 413 }
    }

    $bodyMem = New-Object System.IO.MemoryStream
    if ($alreadyReadBody -gt 0) {
        $take = [Math]::Min($alreadyReadBody, $contentLength)
        $bodyMem.Write($allBytes, $bodyStart, $take)
    }
    while ($bodyMem.Length -lt $contentLength) {
        $need = [Math]::Min($buf.Length, $contentLength - [int]$bodyMem.Length)
        $read = $Stream.Read($buf, 0, $need)
        if ($read -le 0) { break }
        $bodyMem.Write($buf, 0, $read)
    }

    $bodyText = [System.Text.UTF8Encoding]::new($false).GetString($bodyMem.ToArray())
    $bodyMem.Dispose()
    $mem.Dispose()
    return @{ method = $method; path = $path; body = $bodyText }
}

function Handle-EnrollTcpClient {
    param(
        [System.Net.Sockets.TcpClient]$Client,
        [string]$Secret,
        [hashtable]$State,
        [scriptblock]$PromptCallback,
        [int]$SshPort = 22222
    )
    $stream = $null
    try {
        $Client.ReceiveTimeout = 5000
        $Client.SendTimeout = 5000
        $clientIp = ([System.Net.IPEndPoint]$Client.Client.RemoteEndPoint).Address.IPAddressToString
        $stream = $Client.GetStream()

        $req = Read-HttpRequest -Stream $stream
        if ($null -eq $req) { return }
        if ($req.ContainsKey('error')) {
            Send-HttpJsonResponse -Stream $stream -StatusCode $req.status -StatusText 'Error' -BodyObj @{ status = 'rejected'; error = $req.error }
            return
        }

        if ($req.method -eq 'GET' -and $req.path -eq '/health') {
            Send-HttpJsonResponse -Stream $stream -StatusCode 200 -StatusText 'OK' -BodyObj @{ status = 'ok' }
            return
        }

        if ($req.method -eq 'GET' -and $req.path -eq '/challenge') {
            if (Test-RateLimited -State $State -ClientIp $clientIp) {
                Send-HttpJsonResponse -Stream $stream -StatusCode 429 -StatusText 'Too Many Requests' -BodyObj @{ status = 'rejected'; error = 'Too many failed attempts. Wait 60 seconds.' }
                return
            }
            $nonce = New-OneTimeNonce -State $State
            Send-HttpJsonResponse -Stream $stream -StatusCode 200 -StatusText 'OK' -BodyObj @{ nonce = $nonce; expires_in = $State.MaxNonceAge }
            return
        }

        if ($req.method -eq 'POST' -and $req.path -eq '/enroll') {
            if (Test-RateLimited -State $State -ClientIp $clientIp) {
                Write-RigLog "RATE_LIMITED ip=$clientIp"
                Send-HttpJsonResponse -Stream $stream -StatusCode 429 -StatusText 'Too Many Requests' -BodyObj @{ status = 'rejected'; error = 'Too many failed attempts. Wait 60 seconds.' }
                return
            }

            try {
                $payload = $req.body | ConvertFrom-Json -ErrorAction Stop
            } catch {
                Send-HttpJsonResponse -Stream $stream -StatusCode 400 -StatusText 'Bad Request' -BodyObj @{ status = 'rejected'; error = 'Invalid JSON body.' }
                return
            }

            $agent = if ($null -ne $payload.agent) { ([string]$payload.agent).Trim() } else { '' }
            $pubKey = if ($null -ne $payload.public_key) { ([string]$payload.public_key).Trim() } else { '' }
            $reason = if ($null -ne $payload.reason) { ([string]$payload.reason).Trim() } else { '' }
            if ($reason.Length -gt 300) { $reason = $reason.Substring(0, 300) }
            $nonce = if ($null -ne $payload.nonce) { ([string]$payload.nonce).Trim() } else { '' }
            $sig = if ($null -ne $payload.signature) { ([string]$payload.signature).Trim().ToLowerInvariant() } else { '' }

            # Stage 1A: Consume one-time nonce
            if (-not (Consume-OneTimeNonce -State $State -Nonce $nonce)) {
                Add-AuthFailure -State $State -ClientIp $clientIp
                Write-RigLog "AUTH_FAILED reason=invalid_or_replayed_nonce ip=$clientIp agent=$agent"
                Send-HttpJsonResponse -Stream $stream -StatusCode 403 -StatusText 'Forbidden' -BodyObj @{ status = 'rejected'; error = 'Invalid or expired challenge nonce.' }
                return
            }

            # Stage 1B: Verify HMAC-SHA256 signature using Enrollment Secret (NO prompt on failure!)
            $expected = Get-HmacHex -Secret $Secret -Message "$nonce|$agent|$pubKey"
            if (-not (Test-ConstantTimeEqual -A $sig -B $expected)) {
                Add-AuthFailure -State $State -ClientIp $clientIp
                Write-RigLog "AUTH_FAILED reason=bad_secret ip=$clientIp agent=$agent"
                Send-HttpJsonResponse -Stream $stream -StatusCode 403 -StatusText 'Forbidden' -BodyObj @{ status = 'rejected'; error = 'Invalid enrollment secret.' }
                return
            }

            # Validate agent name & SSH ed25519 public key strictly
            if ([string]::IsNullOrWhiteSpace($agent) -or ($agent -notmatch $script:AgentNameRegex) -or ($script:ReservedNames -contains $agent)) {
                Send-HttpJsonResponse -Stream $stream -StatusCode 400 -StatusText 'Bad Request' -BodyObj @{ status = 'rejected'; error = 'Invalid agent name. Use 2-24 lowercase chars (a-z, 0-9, -, _) starting with a letter.' }
                return
            }
            if ([string]::IsNullOrWhiteSpace($pubKey) -or ($pubKey -notmatch $script:PubKeyRegex)) {
                Send-HttpJsonResponse -Stream $stream -StatusCode 400 -StatusText 'Bad Request' -BodyObj @{ status = 'rejected'; error = 'Invalid SSH ed25519 public key.' }
                return
            }

            # Reject if already registered (do NOT prompt)
            $registered = Get-RegisteredAgents
            if ($registered -contains $agent) {
                Write-RigLog "ENROLL_CONFLICT ip=$clientIp agent=$agent"
                Send-HttpJsonResponse -Stream $stream -StatusCode 409 -StatusText 'Conflict' -BodyObj @{ status = 'conflict'; error = "Agent '$agent' is already enrolled." }
                return
            }

            # Stage 1C: Valid secret verified -> prompt the rig owner!
            $keyPreview = if ($pubKey.Length -gt 48) { $pubKey.Substring(0, 48) + '...' } else { $pubKey }
            $displayReason = if ($reason) { $reason } else { '(none provided)' }
            $dialogTitle = 'Render Rig - New Agent Entry Request'
            $dialogBody = @"
A new agent has passed the Enrollment Secret Key check and wants to join this rig:

Agent Name:  $agent
From IP:     $clientIp
Reason:      $displayReason
Public Key:  $keyPreview

Private Folder: /render/$agent (separate from other agents' folders)

Do you want to LET THIS AGENT IN?
(Choose 'No' to deny.)
"@
            Write-RigLog "ENROLL_PROMPT ip=$clientIp agent=$agent reason=$displayReason"
            $approved = [bool](& $PromptCallback $dialogTitle $dialogBody @{ type = 'enroll'; agent = $agent; ip = $clientIp; reason = $displayReason })
            if (-not $approved) {
                Write-RigLog "ENROLL_DENIED ip=$clientIp agent=$agent"
                Send-HttpJsonResponse -Stream $stream -StatusCode 403 -StatusText 'Forbidden' -BodyObj @{ status = 'denied'; error = 'Denied by render rig owner.' }
                return
            }

            # Provision agent live via Manage-Agents.ps1
            $addOut = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script:RigManageAgentsScript -Action add -AgentName $agent -PublicKey $pubKey 2>&1
            if ($LASTEXITCODE -ne 0) {
                $errText = ($addOut | Out-String).Trim()
                Write-RigLog "ENROLL_ERROR agent=$agent err=$errText"
                Send-HttpJsonResponse -Stream $stream -StatusCode 500 -StatusText 'Internal Server Error' -BodyObj @{ status = 'error'; error = "Failed to provision agent: $errText" }
                return
            }

            Write-RigLog "ENROLL_APPROVED ip=$clientIp agent=$agent"
            $rigInfo = $null
            try {
                $infoRaw = (& wsl.exe -d $script:RigWslDistro -u root -- docker exec $script:RigContainerName /usr/local/bin/rig-info --json 2>$null | Out-String).Trim()
                if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($infoRaw)) {
                    $rigInfo = $infoRaw | ConvertFrom-Json
                }
            } catch {}

            $okResp = @{
                status     = 'approved'
                agent      = $agent
                ssh_port   = $SshPort
                render_dir = "/render/$agent"
            }
            if ($null -ne $rigInfo) { $okResp['rig_info'] = $rigInfo }
            Send-HttpJsonResponse -Stream $stream -StatusCode 200 -StatusText 'OK' -BodyObj $okResp
            return
        }

        Send-HttpJsonResponse -Stream $stream -StatusCode 404 -StatusText 'Not Found' -BodyObj @{ status = 'rejected'; error = 'Endpoint not found.' }
    } catch {
        Write-RigLog "ENROLL_CONN_ERR $($_.Exception.Message)"
    } finally {
        if ($null -ne $stream) { try { $stream.Close(); $stream.Dispose() } catch {} }
        try { $Client.Close() } catch {}
    }
}

function Write-DropboxResult {
    param(
        [string]$QueueDir,
        [string]$RequestId,
        [string]$Status,
        [string]$OutputText
    )
    if ($RequestId -notmatch $script:IdRegex) { return }
    $tmpPath = Join-Path $QueueDir "$RequestId.result.tmp"
    $resPath = Join-Path $QueueDir "$RequestId.result.json"
    $obj = [ordered]@{
        id           = $RequestId
        status       = $Status
        output       = $OutputText
        completed_at = (Get-Date).ToUniversalTime().ToString('o')
    }
    $json = $obj | ConvertTo-Json -Depth 4
    [System.IO.File]::WriteAllText($tmpPath, $json, [System.Text.UTF8Encoding]::new($false))
    Move-Item -Path $tmpPath -Destination $resPath -Force
}

function Test-DropboxRequest {
    param(
        $Req,
        [string]$FromAgent,
        [string[]]$RegisteredAgents
    )
    if ($null -eq $Req) { return @{ ok = $false; error = 'Empty JSON request.' } }
    $id = [string]$Req.id
    if ($id -notmatch $script:IdRegex) { return @{ ok = $false; error = 'Invalid request ID.' } }
    $type = [string]$Req.type
    $reason = if ($null -ne $Req.reason) { ([string]$Req.reason).Trim() } else { '' }
    if ($reason.Length -gt 500) { $reason = $reason.Substring(0, 500) }

    if ($type -eq 'apt') {
        $pkgs = @($Req.packages | ForEach-Object { [string]$_ })
        if ($pkgs.Count -lt 1 -or $pkgs.Count -gt 10) { return @{ ok = $false; error = 'apt requires 1 to 10 packages.' } }
        foreach ($p in $pkgs) {
            if ($p -notmatch $script:AptRegex) { return @{ ok = $false; error = "Invalid apt package name: $p" } }
        }
        return @{ ok = $true; id = $id; from = $FromAgent; type = 'apt'; packages = $pkgs; reason = $reason; summary = ($pkgs -join ', ') }
    }

    if ($type -eq 'pip') {
        $pkgs = @($Req.packages | ForEach-Object { [string]$_ })
        if ($pkgs.Count -lt 1 -or $pkgs.Count -gt 10) { return @{ ok = $false; error = 'pip requires 1 to 10 packages.' } }
        foreach ($p in $pkgs) {
            if ($p -notmatch $script:PipRegex) { return @{ ok = $false; error = "Invalid pip package spec: $p" } }
        }
        return @{ ok = $true; id = $id; from = $FromAgent; type = 'pip'; packages = $pkgs; reason = $reason; summary = ($pkgs -join ', ') }
    }

    if ($type -eq 'skill-git') {
        $name = [string]$Req.name
        $url = [string]$Req.url
        if ($name -notmatch $script:SkillNameRegex) { return @{ ok = $false; error = "Invalid skill name: $name" } }
        if ($url -notmatch $script:GithubUrlRegex) { return @{ ok = $false; error = "Invalid GitHub URL: $url" } }
        return @{ ok = $true; id = $id; from = $FromAgent; type = 'skill-git'; name = $name; url = $url; reason = $reason; summary = "$name <- $url" }
    }

    if ($type -eq 'skill-local') {
        $name = [string]$Req.name
        $rel = [string]$Req.path
        if ($name -notmatch $script:SkillNameRegex) { return @{ ok = $false; error = "Invalid skill name: $name" } }
        if ($rel -notmatch $script:RelPathRegex -or $rel.StartsWith('/') -or ($rel.Split('/') -contains '..')) {
            return @{ ok = $false; error = "Invalid relative path inside /render/${FromAgent}: $rel" }
        }
        return @{ ok = $true; id = $id; from = $FromAgent; type = 'skill-local'; name = $name; path = $rel; reason = $reason; summary = "$name <- /render/$FromAgent/$rel" }
    }

    if ($type -eq 'folder-access') {
        $target = [string]$Req.target
        $mode = [string]$Req.mode
        if ($target -notmatch $script:AgentNameRegex) { return @{ ok = $false; error = "Invalid target agent name: $target" } }
        if ($target -eq $FromAgent) { return @{ ok = $false; error = 'Agent already owns its own folder.' } }
        if ($RegisteredAgents -notcontains $target) { return @{ ok = $false; error = "Target agent '$target' is not registered inside RenderShared." } }
        if ($mode -notin @('ro', 'rw')) { return @{ ok = $false; error = "Invalid access mode: $mode (must be ro or rw)." } }
        return @{ ok = $true; id = $id; from = $FromAgent; type = 'folder-access'; target = $target; mode = $mode; reason = $reason; summary = "$FromAgent -> /render/$target ($mode)" }
    }

    return @{ ok = $false; error = "Unsupported request type: $type" }
}

function Invoke-ApprovedDropboxRequest {
    param($V)
    if ($V.type -eq 'apt') {
        $cmd = 'export DEBIAN_FRONTEND=noninteractive && apt-get update && apt-get install -y --no-install-recommends -- "$@"'
        $out = & wsl.exe -d $script:RigWslDistro -u root -- docker exec -u 0 $script:RigContainerName sh -c $cmd '_' @($V.packages) 2>&1
        return @{ exitCode = $LASTEXITCODE; output = ($out | Out-String).Trim() }
    }
    if ($V.type -eq 'pip') {
        $out = & wsl.exe -d $script:RigWslDistro -u root -- docker exec -u 0 $script:RigContainerName /opt/render-venv/bin/pip install --no-cache-dir -- @($V.packages) 2>&1
        return @{ exitCode = $LASTEXITCODE; output = ($out | Out-String).Trim() }
    }
    if ($V.type -eq 'skill-git') {
        $cmd = 'rm -rf -- "/opt/skills/$1" && git clone --depth 1 -- "$2" "/opt/skills/$1" && chmod -R a+rX,go-w -- "/opt/skills/$1"'
        $out = & wsl.exe -d $script:RigWslDistro -u root -- docker exec -u 0 $script:RigContainerName sh -c $cmd '_' $V.name $V.url 2>&1
        return @{ exitCode = $LASTEXITCODE; output = ($out | Out-String).Trim() }
    }
    if ($V.type -eq 'skill-local') {
        $cmd = 'base="/render/$1"; src=$(realpath -e -- "$base/$3") || exit 1; case "$src" in "$base"/*) ;; *) echo "Invalid path outside agent folder"; exit 1;; esac; rm -rf -- "/opt/skills/$2" && cp -r -- "$src" "/opt/skills/$2" && chmod -R a+rX,go-w -- "/opt/skills/$2"'
        $out = & wsl.exe -d $script:RigWslDistro -u root -- docker exec -u 0 $script:RigContainerName sh -c $cmd '_' $V.from $V.name $V.path 2>&1
        return @{ exitCode = $LASTEXITCODE; output = ($out | Out-String).Trim() }
    }
    if ($V.type -eq 'folder-access') {
        $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script:RigManageAgentsScript -Action grant -FromAgent $V.from -ToAgent $V.target -Mode $V.mode 2>&1
        return @{ exitCode = $LASTEXITCODE; output = ($out | Out-String).Trim() }
    }
    return @{ exitCode = 1; output = 'Unknown request type.' }
}

function Show-SecurityAlertDialog {
    param(
        [string]$Title,
        [string]$Body
    )
    try { [System.Media.SystemSounds]::Hand.Play() } catch {}
    $owner = New-Object System.Windows.Forms.Form
    $owner.TopMost = $true
    $owner.ShowInTaskbar = $false
    $owner.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
    $owner.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
    $owner.Size = New-Object System.Drawing.Size(1, 1)
    $owner.Opacity = 0
    $owner.Show()
    $owner.BringToFront()
    $owner.Activate()
    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 1000
    $timer.add_Tick({ try { Invoke-RigBackgroundTick | Out-Null } catch {} })
    $timer.Start()
    try {
        $result = [System.Windows.Forms.MessageBox]::Show(
            $owner,
            $Body,
            $Title,
            [System.Windows.Forms.MessageBoxButtons]::YesNoCancel,
            [System.Windows.Forms.MessageBoxIcon]::Warning,
            [System.Windows.Forms.MessageBoxDefaultButton]::Button1
        )
        if ($result -eq [System.Windows.Forms.DialogResult]::Yes) { return 'suspend' }
        if ($result -eq [System.Windows.Forms.DialogResult]::Cancel) { return 'emergency_stop' }
        return 'warn'
    } finally {
        $timer.Stop()
        $timer.Dispose()
        $owner.Close()
        $owner.Dispose()
    }
}

function Update-PowerStateFile {
    param([string]$Path = $script:RigPowerFile)
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $ps = [System.Windows.Forms.SystemInformation]::PowerStatus
    $onAc = ($ps.PowerLineStatus -eq [System.Windows.Forms.PowerLineStatus]::Online)
    $pct = [int][math]::Round($ps.BatteryLifePercent * 100)
    $obj = [ordered]@{
        on_ac_power       = $onAc
        power_line_status = [string]$ps.PowerLineStatus
        battery_percent   = $pct
        updated_at        = (Get-Date).ToUniversalTime().ToString('o')
    }
    $tmp = "$Path.tmp"
    [System.IO.File]::WriteAllText($tmp, ($obj | ConvertTo-Json).Replace("`r`n", "`n"), [System.Text.UTF8Encoding]::new($false))
    Move-Item -Path $tmp -Destination $Path -Force
    return $obj
}

function Add-SecurityStrike {
    param([string]$AgentName)
    $map = @{}
    if (Test-Path $script:RigStrikesFile) {
        try {
            $raw = Get-Content -Path $script:RigStrikesFile -Raw -Encoding UTF8
            $parsed = $raw | ConvertFrom-Json
            foreach ($p in $parsed.PSObject.Properties) {
                $map[$p.Name] = [int]$p.Value
            }
        } catch {}
    }
    $count = if ($map.ContainsKey($AgentName)) { [int]$map[$AgentName] + 1 } else { 1 }
    $map[$AgentName] = $count
    $json = ($map | ConvertTo-Json)
    [System.IO.File]::WriteAllText($script:RigStrikesFile, $json.Replace("`r`n", "`n"), [System.Text.UTF8Encoding]::new($false))
    return $count
}

function Invoke-PollApprovalDropboxes {
    param(
        [scriptblock]$PromptCallback,
        [scriptblock]$AlertCallback = $null
    )
    $emergencyStop = $false
    # Stage 2: ONLY poll dropboxes belonging to already-admitted agents!
    $registered = Get-RegisteredAgents
    foreach ($agent in $registered) {
        $agentDir = Join-Path $script:RigQueueRoot $agent
        if (-not (Test-Path $agentDir)) { continue }

        # Process security alerts first (written by agent-gate ForceCommand on unauthorized access)
        $alerts = Get-ChildItem -Path $agentDir -Filter '*.alert.json' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime
        foreach ($alertFile in $alerts) {
            try {
                $alert = Get-Content -Path $alertFile.FullName -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            } catch {
                Remove-Item -Path $alertFile.FullName -Force -ErrorAction SilentlyContinue
                continue
            }
            $strikes = Add-SecurityStrike -AgentName $agent
            $stamp = (Get-Date).ToUniversalTime().ToString('o')
            $cmdText = [string]$alert.command
            $reasonText = [string]$alert.reason
            $logLine = "$stamp SECURITY_ALERT agent=$agent strike=$strikes reason=`"$reasonText`" cmd=`"$cmdText`""
            try { Add-Content -Path $script:RigSecurityLogFile -Value $logLine -Encoding UTF8 -ErrorAction SilentlyContinue } catch {}
            Write-RigLog "SECURITY_ALERT agent=$agent strike=$strikes/3 reason=$reasonText"

            if ($strikes -ge 3) {
                Write-RigLog "AUTO_SUSPEND agent=$agent reason=3_security_strikes"
                & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script:RigManageAgentsScript -Action suspend -AgentName $agent | Out-Null
            } elseif ($null -ne $AlertCallback) {
                $aTitle = "Render Rig SECURITY ALERT - Agent '$agent' (Strike $strikes/3)"
                $aBody = @"
Unauthorized access attempt was BLOCKED and the agent session was pulled out!

Agent:   $agent
Strike:  $strikes of 3 (auto-suspends at 3)
Reason:  $reasonText
Command: $cmdText

Choose action:
  YES    = Suspend & lock out ONLY '$agent' (other renders keep running)
  NO     = Warn only (keep '$agent' allowed)
  CANCEL = EMERGENCY STOP entire render rig
"@
                $decision = [string](& $AlertCallback $aTitle $aBody $alert)
                if ($decision -eq 'suspend') {
                    Write-RigLog "OWNER_SUSPENDED agent=$agent"
                    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script:RigManageAgentsScript -Action suspend -AgentName $agent | Out-Null
                } elseif ($decision -eq 'emergency_stop') {
                    Write-RigLog "OWNER_EMERGENCY_STOP triggered_by=$agent"
                    $emergencyStop = $true
                }
            }
            Remove-Item -Path $alertFile.FullName -Force -ErrorAction SilentlyContinue
            if ($emergencyStop) { return @{ emergency_stop = $true } }
        }

        $files = Get-ChildItem -Path $agentDir -Filter '*.request.json' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime
        foreach ($file in $files) {
            $rawId = $file.Name -replace '\.request\.json$', ''
            try {
                $content = Get-Content -Path $file.FullName -Raw -Encoding UTF8 -ErrorAction Stop
                $req = $content | ConvertFrom-Json -ErrorAction Stop
            } catch {
                Write-RigLog "INVALID_JSON agent=$agent file=$($file.Name) err=$($_.Exception.Message)"
                if ($rawId -match $script:IdRegex) {
                    Write-DropboxResult -QueueDir $agentDir -RequestId $rawId -Status 'denied' -OutputText 'Malformed JSON request rejected.'
                }
                Remove-Item -Path $file.FullName -Force -ErrorAction SilentlyContinue
                continue
            }

            $v = Test-DropboxRequest -Req $req -FromAgent $agent -RegisteredAgents $registered
            if (-not $v.ok) {
                Write-RigLog "REJECTED_INVALID agent=$agent file=$($file.Name) reason=$($v.error)"
                if ($rawId -match $script:IdRegex) {
                    Write-DropboxResult -QueueDir $agentDir -RequestId $rawId -Status 'denied' -OutputText "Validation failed: $($v.error)"
                }
                Remove-Item -Path $file.FullName -Force -ErrorAction SilentlyContinue
                continue
            }

            if ($rawId -ne $v.id) {
                Write-RigLog "REJECTED_ID_MISMATCH agent=$agent file=$($file.Name) json_id=$($v.id)"
                Remove-Item -Path $file.FullName -Force -ErrorAction SilentlyContinue
                continue
            }

            $displayReason = if ($v.reason) { $v.reason } else { '(none provided)' }
            if ($v.type -eq 'folder-access') {
                $dialogTitle = 'Render Rig - Cross-Agent Folder Access Request'
                $dialogBody = @"
Admitted agent '$($v.from)' is requesting access to ANOTHER agent's folder inside RenderShared:

From Agent:  $($v.from)
Target:      /render/$($v.target)
Access Mode: $($v.mode) (ro = read-only, rw = read/write)
Reason:      $displayReason
Request:     $($v.id)

(This only covers folders inside the shared render folder.)

Do you want to APPROVE this folder access?
(Choose 'No' to deny.)
"@
            } else {
                $dialogTitle = 'Render Rig - Install Approval Request'
                $dialogBody = @"
Admitted agent '$($v.from)' is requesting to install into the isolated render container:

Agent:     $($v.from)
Type:      $($v.type)
Target(s): $($v.summary)
Reason:    $displayReason
Request:   $($v.id)

Do you want to APPROVE and install this now?
(Choose 'No' to deny.)
"@
            }

            $approved = [bool](& $PromptCallback $dialogTitle $dialogBody $v)
            if (-not $approved) {
                Write-RigLog "DENIED agent=$agent id=$($v.id) type=$($v.type) target=$($v.summary)"
                Write-DropboxResult -QueueDir $agentDir -RequestId $v.id -Status 'denied' -OutputText 'Denied by render rig owner.'
                Remove-Item -Path $file.FullName -Force -ErrorAction SilentlyContinue
                continue
            }

            Write-RigLog "APPROVED agent=$agent id=$($v.id) type=$($v.type) target=$($v.summary)"
            $res = Invoke-ApprovedDropboxRequest -V $v
            if ($res.exitCode -eq 0) {
                Write-RigLog "COMPLETED agent=$agent id=$($v.id) status=ok"
                Write-DropboxResult -QueueDir $agentDir -RequestId $v.id -Status 'approved' -OutputText $res.output
            } else {
                Write-RigLog "ERROR agent=$agent id=$($v.id) exit=$($res.exitCode)"
                Write-DropboxResult -QueueDir $agentDir -RequestId $v.id -Status 'error' -OutputText $res.output
            }
            Remove-Item -Path $file.FullName -Force -ErrorAction SilentlyContinue
        }
    }
    return @{ emergency_stop = $emergencyStop }
}

# =====================================================================
# Optional native Windows Blender bridge (no --python, always --disable-autoexec)
# =====================================================================

$script:WinRenderSharedRoot = $RigSharedRoot
$script:WinRenderIdRegex = '^[0-9a-fA-F]{8}$'
$script:WinRenderBlendRegex = '^[A-Za-z0-9._/-]{1,180}\.blend$'
$script:WinRenderOutRegex = '^[A-Za-z0-9._/#-]{1,180}$'
$script:WinRenderFormats = @('PNG', 'JPEG', 'OPEN_EXR', 'WEBP', 'FFMPEG')
$script:WinRenderBackends = @('VULKAN', 'OPENGL')

function Initialize-NativeWinProcessHelper {
    if ('RenderRigWinProcess' -as [type]) { return }
    $cs = @'
using System;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;

public class RenderRigWinProcess : IDisposable {
    [DllImport("ntdll.dll")]
    private static extern int NtSuspendProcess(IntPtr processHandle);
    [DllImport("ntdll.dll")]
    private static extern int NtResumeProcess(IntPtr processHandle);

    public Process Proc { get; private set; }
    private StreamWriter _writer;
    private readonly object _lockObj = new object();
    public bool IsPaused { get; private set; }

    public RenderRigWinProcess(string exePath, string arguments, string logPath) {
        _writer = new StreamWriter(new FileStream(logPath, FileMode.Append, FileAccess.Write, FileShare.ReadWrite));
        _writer.AutoFlush = true;

        var psi = new ProcessStartInfo {
            FileName = exePath,
            Arguments = arguments,
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true
        };

        Proc = new Process { StartInfo = psi, EnableRaisingEvents = true };
        Proc.OutputDataReceived += (s, e) => WriteLineSafe(e.Data);
        Proc.ErrorDataReceived += (s, e) => WriteLineSafe(e.Data);
        Proc.Start();
        Proc.BeginOutputReadLine();
        Proc.BeginErrorReadLine();
    }

    public void WriteLineSafe(string line) {
        if (line == null) return;
        lock (_lockObj) {
            if (_writer != null) {
                try { _writer.WriteLine(line); } catch {}
            }
        }
    }

    public bool HasExited {
        get { return Proc == null || Proc.HasExited; }
    }

    public int ExitCode {
        get { return Proc != null && Proc.HasExited ? Proc.ExitCode : -1; }
    }

    public void Suspend() {
        if (!HasExited && !IsPaused) {
            try {
                NtSuspendProcess(Proc.Handle);
                IsPaused = true;
            } catch {}
        }
    }

    public void Resume() {
        if (!HasExited && IsPaused) {
            try {
                NtResumeProcess(Proc.Handle);
                IsPaused = false;
            } catch {}
        }
    }

    public void KillSafe() {
        if (!HasExited) {
            try { Resume(); } catch {}
            try { Proc.Kill(); } catch {}
            try { Proc.WaitForExit(3000); } catch {}
        }
    }

    public void Dispose() {
        lock (_lockObj) {
            if (Proc != null) {
                try { Proc.WaitForExit(1000); } catch {}
                try { Proc.Dispose(); } catch {}
                Proc = null;
            }
            if (_writer != null) {
                try { _writer.Flush(); } catch {}
                try { _writer.Dispose(); } catch {}
                _writer = null;
            }
        }
    }
}
'@
    Add-Type -TypeDefinition $cs -ErrorAction Stop
}

function ConvertTo-WinCmdArg {
    param([string]$Arg)
    if ($Arg -notmatch '[\s"]') { return $Arg }
    return '"' + ($Arg -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
}

function Find-NativeBlenderExe {
    $preferred = 'C:\Program Files\Blender Foundation\Blender 5.3\blender.exe'
    if (Test-Path $preferred) { return $preferred }
    $root = 'C:\Program Files\Blender Foundation'
    if (Test-Path $root) {
        $match = Get-ChildItem -Path $root -Directory -Filter 'Blender*' -ErrorAction SilentlyContinue |
            Sort-Object Name -Descending |
            ForEach-Object { Join-Path $_.FullName 'blender.exe' } |
            Where-Object { Test-Path $_ } |
            Select-Object -First 1
        if ($match) { return $match }
    }
    return $null
}

function Test-NoReparsePointsUnder {
    param(
        [string]$BaseDir,
        [string]$TargetPath
    )
    $baseNorm = [System.IO.Path]::GetFullPath($BaseDir).TrimEnd('\')
    $cur = [System.IO.Path]::GetFullPath($TargetPath)
    while ($cur.Length -ge $baseNorm.Length) {
        if (Test-Path $cur) {
            $item = Get-Item -Path $cur -Force -ErrorAction SilentlyContinue
            if ($null -ne $item -and ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
                return $false
            }
        }
        if ($cur.TrimEnd('\') -ieq $baseNorm) { break }
        $parent = Split-Path -Parent $cur
        if ([string]::IsNullOrEmpty($parent) -or $parent -eq $cur) { break }
        $cur = $parent
    }
    return $true
}

function Test-SafeWinRenderPath {
    param(
        [string]$AgentName,
        [string]$RelPath,
        [switch]$MustExist,
        [switch]$RequireRendersSubdir
    )
    if ([string]::IsNullOrWhiteSpace($RelPath)) { return @{ ok = $false; error = 'Empty path.' } }
    if ($RelPath -match ':' -or $RelPath.StartsWith('/') -or $RelPath.StartsWith('\')) {
        return @{ ok = $false; error = "Absolute paths or drive letters are forbidden: $RelPath" }
    }
    $normRel = $RelPath.Replace('/', '\')
    $parts = $normRel.Split('\')
    if ($parts -contains '..') {
        return @{ ok = $false; error = "Path traversal '..' is forbidden: $RelPath" }
    }
    if ($RequireRendersSubdir -and ($parts.Count -lt 2 -or $parts[0] -ine 'renders')) {
        return @{ ok = $false; error = "Output path must be inside renders/: $RelPath" }
    }

    $agentRoot = [System.IO.Path]::GetFullPath((Join-Path $script:WinRenderSharedRoot $AgentName))
    $requiredPrefix = if ($RequireRendersSubdir) {
        (Join-Path $agentRoot 'renders').TrimEnd('\') + '\'
    } else {
        $agentRoot.TrimEnd('\') + '\'
    }
    $full = [System.IO.Path]::GetFullPath((Join-Path $agentRoot $normRel))
    if (-not $full.StartsWith($requiredPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
        return @{ ok = $false; error = "Resolved path escapes agent workspace: $RelPath" }
    }
    if (-not (Test-NoReparsePointsUnder -BaseDir $script:WinRenderSharedRoot -TargetPath $full)) {
        return @{ ok = $false; error = 'Symlinks/reparse points are forbidden inside RenderShared.' }
    }
    if ($MustExist -and -not (Test-Path -Path $full -PathType Leaf)) {
        return @{ ok = $false; error = "Blend file does not exist: $RelPath" }
    }
    return @{ ok = $true; fullPath = $full }
}

function Write-WinRenderResult {
    param(
        [string]$QueueDir,
        [string]$JobId,
        [int]$ExitCode,
        [double]$DurationSeconds,
        [string]$ErrorText = ''
    )
    if ($JobId -notmatch $script:WinRenderIdRegex) { return }
    $tmp = Join-Path $QueueDir "$JobId.winrender.result.tmp"
    $dst = Join-Path $QueueDir "$JobId.winrender.result.json"
    $obj = [ordered]@{
        job_id           = $JobId
        exit_code        = $ExitCode
        duration_seconds = [math]::Round($DurationSeconds, 2)
        completed_at     = (Get-Date).ToUniversalTime().ToString('o')
    }
    if ($ErrorText) { $obj['error'] = $ErrorText }
    [System.IO.File]::WriteAllText($tmp, ($obj | ConvertTo-Json).Replace("`r`n", "`n"), [System.Text.UTF8Encoding]::new($false))
    Move-Item -Path $tmp -Destination $dst -Force
}

function New-WinRenderContext {
    # Off by default: a .blend opened here runs as YOUR Windows user, outside the container.
    $blenderExe = if ($RigNativeRender) { Find-NativeBlenderExe } else { $null }
    return @{
        BlenderExe = $blenderExe
        Active     = $null
    }
}

function Stop-ActiveWinRender {
    param(
        [hashtable]$Ctx,
        [switch]$NoResult
    )
    if ($null -eq $Ctx -or $null -eq $Ctx.Active) { return }
    $act = $Ctx.Active
    try { $act.Helper.KillSafe() } catch {}
    try { $act.Helper.Dispose() } catch {}
    if (-not $NoResult) { Write-WinRenderResult -QueueDir $act.QueueDir -JobId $act.JobId -ExitCode 130 -DurationSeconds (([DateTime]::UtcNow - $act.StartedAt).TotalSeconds) -ErrorText 'Cancelled by render rig shutdown.' }
    Remove-Item -Path $act.ReqFile -Force -ErrorAction SilentlyContinue
    $Ctx.Active = $null
}

function Invoke-RigBackgroundTick {
    # Runs from the main loop AND from a timer while an approval popup is open.
    $t = $script:RigTick
    if ($null -eq $t) { return }
    if (([DateTime]::UtcNow - $t.LastPower).TotalSeconds -ge 2) {
        $t.LastPower = [DateTime]::UtcNow
        $t.Power = Update-PowerStateFile
        $onAc = [bool]$t.Power.on_ac_power
        if ($onAc -ne $t.OnAc) {
            $t.OnAc = $onAc
            if ($onAc) {
                Write-RigLog "POWER_AC_RESTORED battery=$($t.Power.battery_percent)% - renders resuming"
            } else {
                Write-RigLog "POWER_ON_BATTERY battery=$($t.Power.battery_percent)% - renders paused! Plug in charger."
            }
        }
    }
    Step-WinRenderJob -Ctx $t.Ctx -OnAcPower $t.OnAc
}

function Step-WinRenderJob {
    param(
        [hashtable]$Ctx,
        [bool]$OnAcPower = $true
    )
    if ($null -eq $Ctx) { return }

    # 1. Monitor active native Windows Blender job (non-blocking)
    if ($null -ne $Ctx.Active) {
        $act = $Ctx.Active
        if ($act.Helper.HasExited) {
            $ec = $act.Helper.ExitCode
            $dur = ([DateTime]::UtcNow - $act.StartedAt).TotalSeconds
            try { $act.Helper.Dispose() } catch {}
            Write-WinRenderResult -QueueDir $act.QueueDir -JobId $act.JobId -ExitCode $ec -DurationSeconds $dur
            Remove-Item -Path $act.ReqFile -Force -ErrorAction SilentlyContinue
            Write-RigLog "WIN_RENDER_DONE agent=$($act.Agent) job=$($act.JobId) engine=$($act.Engine) exit=$ec dur=$([math]::Round($dur, 1))s"
            $Ctx.Active = $null
            return
        }

        # Request file removed = the agent cancelled, or was suspended/removed by the owner
        if (-not (Test-Path $act.ReqFile)) {
            Stop-ActiveWinRender -Ctx $Ctx -NoResult
            Write-RigLog "WIN_RENDER_CANCELLED agent=$($act.Agent) job=$($act.JobId)"
            return
        }

        # Enforce Battery Power Safety Guard on native Windows Blender
        if (-not $OnAcPower -and -not $act.Helper.IsPaused) {
            $act.Helper.Suspend()
            $act.Helper.WriteLineSafe('[POWER-GUARD] PAUSED (ON BATTERY): Native Windows Blender paused safely — please ask the user to plug in the charger.')
            Write-RigLog "WIN_RENDER_PAUSED_BATTERY agent=$($act.Agent) job=$($act.JobId)"
        } elseif ($OnAcPower -and $act.Helper.IsPaused) {
            $act.Helper.Resume()
            $act.Helper.WriteLineSafe('[POWER-GUARD] AC power restored — resuming native Windows Blender.')
            Write-RigLog "WIN_RENDER_RESUMED_AC agent=$($act.Agent) job=$($act.JobId)"
        }
        return
    }

    # 2. Idle: scan per-agent dropboxes for next *.winrender.json (do not start on battery!)
    if (-not $OnAcPower) { return }

    $registered = Get-RegisteredAgents
    foreach ($agent in $registered) {
        $agentDir = Join-Path $script:RigQueueRoot $agent
        if (-not (Test-Path $agentDir)) { continue }
        $reqFiles = Get-ChildItem -Path $agentDir -Filter '*.winrender.json' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime
        foreach ($rf in $reqFiles) {
            $rawId = $rf.Name -replace '\.winrender\.json$', ''
            try {
                $req = Get-Content -Path $rf.FullName -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            } catch {
                if ($rawId -match $script:WinRenderIdRegex) {
                    Write-WinRenderResult -QueueDir $agentDir -JobId $rawId -ExitCode 2 -DurationSeconds 0 -ErrorText 'Malformed winrender JSON.'
                }
                Remove-Item -Path $rf.FullName -Force -ErrorAction SilentlyContinue
                continue
            }

            $jid = [string]$req.id
            if ($jid -notmatch $script:WinRenderIdRegex -or $jid -ne $rawId) {
                Remove-Item -Path $rf.FullName -Force -ErrorAction SilentlyContinue
                continue
            }

            if ([string]::IsNullOrWhiteSpace($Ctx.BlenderExe) -or -not (Test-Path $Ctx.BlenderExe)) {
                Write-WinRenderResult -QueueDir $agentDir -JobId $jid -ExitCode 1 -DurationSeconds 0 -ErrorText 'Native Windows rendering is disabled by the rig owner, or Blender was not found.'
                Remove-Item -Path $rf.FullName -Force -ErrorAction SilentlyContinue
                continue
            }

            $blendRel = [string]$req.blend
            $outRel = [string]$req.output
            $engine = ([string]$req.engine).ToUpperInvariant()
            if ($engine -notin @('BLENDER_EEVEE', 'CYCLES')) {
                Write-WinRenderResult -QueueDir $agentDir -JobId $jid -ExitCode 2 -DurationSeconds 0 -ErrorText "Invalid engine: $engine"
                Remove-Item -Path $rf.FullName -Force -ErrorAction SilentlyContinue
                continue
            }
            if ($blendRel -notmatch $script:WinRenderBlendRegex -or $outRel -notmatch $script:WinRenderOutRegex) {
                Write-WinRenderResult -QueueDir $agentDir -JobId $jid -ExitCode 2 -DurationSeconds 0 -ErrorText 'Invalid blend or output path syntax.'
                Remove-Item -Path $rf.FullName -Force -ErrorAction SilentlyContinue
                continue
            }

            $blendChk = Test-SafeWinRenderPath -AgentName $agent -RelPath $blendRel -MustExist
            $outChk = Test-SafeWinRenderPath -AgentName $agent -RelPath $outRel -RequireRendersSubdir
            if (-not $blendChk.ok -or -not $outChk.ok) {
                $err = if (-not $blendChk.ok) { $blendChk.error } else { $outChk.error }
                Write-RigLog "WIN_RENDER_BLOCKED agent=$agent job=$jid reason=$err"
                Write-WinRenderResult -QueueDir $agentDir -JobId $jid -ExitCode 126 -DurationSeconds 0 -ErrorText $err
                Remove-Item -Path $rf.FullName -Force -ErrorAction SilentlyContinue
                continue
            }

            $outParent = Split-Path -Parent $outChk.fullPath
            if (-not (Test-Path $outParent)) { New-Item -ItemType Directory -Path $outParent -Force | Out-Null }

            # Strict allowlisted CLI arguments ONLY (NO --python, ALWAYS --disable-autoexec!)
            $argTokens = @('--background', $blendChk.fullPath, '--disable-autoexec', '-E', $engine)
            if ($null -ne $req.gpu_backend -and -not [string]::IsNullOrWhiteSpace([string]$req.gpu_backend)) {
                $be = ([string]$req.gpu_backend).ToUpperInvariant()
                if ($be -notin $script:WinRenderBackends) {
                    Write-WinRenderResult -QueueDir $agentDir -JobId $jid -ExitCode 2 -DurationSeconds 0 -ErrorText "Invalid gpu_backend: $be"
                    Remove-Item -Path $rf.FullName -Force -ErrorAction SilentlyContinue
                    continue
                }
                $argTokens += @('--gpu-backend', $be)
            }
            if ($null -ne $req.format -and -not [string]::IsNullOrWhiteSpace([string]$req.format)) {
                $fmt = ([string]$req.format).ToUpperInvariant()
                if ($fmt -notin $script:WinRenderFormats) {
                    Write-WinRenderResult -QueueDir $agentDir -JobId $jid -ExitCode 2 -DurationSeconds 0 -ErrorText "Invalid format: $fmt"
                    Remove-Item -Path $rf.FullName -Force -ErrorAction SilentlyContinue
                    continue
                }
                $argTokens += @('-F', $fmt)
            }
            $argTokens += @('-o', $outChk.fullPath)

            if ($null -ne $req.frame) {
                $fr = [int]$req.frame
                if ($fr -lt 0 -or $fr -gt 1000000) {
                    Write-WinRenderResult -QueueDir $agentDir -JobId $jid -ExitCode 2 -DurationSeconds 0 -ErrorText 'Invalid frame number.'
                    Remove-Item -Path $rf.FullName -Force -ErrorAction SilentlyContinue
                    continue
                }
                $argTokens += @('-f', "$fr")
            } elseif ($null -ne $req.start -and $null -ne $req.end) {
                $s = [int]$req.start
                $e = [int]$req.end
                if ($s -lt 0 -or $e -lt $s -or $e -gt 1000000) {
                    Write-WinRenderResult -QueueDir $agentDir -JobId $jid -ExitCode 2 -DurationSeconds 0 -ErrorText 'Invalid frame range.'
                    Remove-Item -Path $rf.FullName -Force -ErrorAction SilentlyContinue
                    continue
                }
                $argTokens += @('-s', "$s", '-e', "$e", '-a')
            } else {
                $argTokens += @('-f', '1')
            }

            if ($engine -eq 'CYCLES') {
                $argTokens += @('--', '--cycles-device', 'CUDA')
            }

            $argLine = ($argTokens | ForEach-Object { ConvertTo-WinCmdArg $_ }) -join ' '
            $logPath = Join-Path (Join-Path $script:WinRenderSharedRoot $agent) "renders\$jid.log"
            try {
                Initialize-NativeWinProcessHelper
                $helper = [RenderRigWinProcess]::new($Ctx.BlenderExe, $argLine, $logPath)
                $helper.WriteLineSafe("[WIN-RENDER] Launched native Windows Blender ($engine, --disable-autoexec) for agent '$agent' job '$jid'.")
                Write-RigLog "WIN_RENDER_STARTED agent=$agent job=$jid engine=$engine blend=$blendRel"
                $Ctx.Active = @{
                    Agent     = $agent
                    JobId     = $jid
                    Engine    = $engine
                    QueueDir  = $agentDir
                    ReqFile   = $rf.FullName
                    Helper    = $helper
                    StartedAt = [DateTime]::UtcNow
                }
                return
            } catch {
                Write-RigLog "WIN_RENDER_LAUNCH_ERR agent=$agent job=$jid err=$($_.Exception.Message)"
                Write-WinRenderResult -QueueDir $agentDir -JobId $jid -ExitCode 1 -DurationSeconds 0 -ErrorText $_.Exception.Message
                Remove-Item -Path $rf.FullName -Force -ErrorAction SilentlyContinue
            }
        }
    }
}

# =====================================================================
# Live Console Status & Waiting Queue Monitor
# =====================================================================

function Format-RigDuration {
    param($Seconds)
    if ($null -eq $Seconds) { return 'unknown' }
    $s = [int][math]::Max(0, [math]::Round([double]$Seconds))
    if ($s -lt 60) { return "${s}s" }
    $h = [int][math]::Floor($s / 3600)
    $rem = $s % 3600
    $m = [int][math]::Floor($rem / 60)
    $sec = $rem % 60
    if ($h -gt 0) {
        if ($sec -eq 0) { return "${h}h ${m}m" }
        return "${h}h ${m}m ${sec}s"
    }
    if ($sec -eq 0) { return "${m}m" }
    return "${m}m ${sec}s"
}

function Get-RigQueueSnapshot {
    try {
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        $raw = & wsl.exe -d $script:RigWslDistro -u root -- docker exec $script:RigContainerName /usr/local/bin/render-status --json 2>$null
        $rc = $LASTEXITCODE
        $ErrorActionPreference = $prevEap
        if ($rc -ne 0) { return $null }
        $txt = ($raw | Out-String).Trim()
        if ([string]::IsNullOrWhiteSpace($txt)) { return $null }
        return ($txt | ConvertFrom-Json)
    } catch {
        return $null
    }
}

function New-StatusMonitorState {
    return @{
        LastSignature    = ''
        LastJobId        = ''
        LastWaitingSig   = ''
        LastPaused       = $false
        LastHeartbeatUtc = [DateTime]::MinValue
    }
}

function Update-RigConsoleStatus {
    param(
        [hashtable]$MonState,
        [hashtable]$WinRenderCtx = $null,
        [hashtable]$PowerState = $null
    )
    if ($null -eq $MonState) { return }
    $snap = Get-RigQueueSnapshot
    if ($null -eq $snap) { return }

    $nowLocal = (Get-Date).ToString('HH:mm:ss')
    $nowUtc = [DateTime]::UtcNow

    $onAc = if ($null -ne $PowerState -and $null -ne $PowerState.on_ac_power) {
        [bool]$PowerState.on_ac_power
    } elseif ($null -ne $snap.power -and $null -ne $snap.power.on_ac_power) {
        [bool]$snap.power.on_ac_power
    } else {
        $true
    }
    $pct = if ($null -ne $PowerState -and $null -ne $PowerState.battery_percent) {
        [int]$PowerState.battery_percent
    } elseif ($null -ne $snap.power -and $null -ne $snap.power.battery_percent) {
        [int]$snap.power.battery_percent
    } else {
        $null
    }
    $pwrShort = if ($onAc) {
        if ($null -ne $pct) { "AC ${pct}%" } else { 'AC' }
    } else {
        if ($null -ne $pct) { "BATTERY ${pct}%" } else { 'BATTERY' }
    }

    $active = $snap.active
    $waiting = if ($null -ne $snap.waiting) { @($snap.waiting) } else { @() }
    $waitCount = $waiting.Count

    $isNativeWin = ($null -ne $WinRenderCtx -and $null -ne $WinRenderCtx.Active)
    $backendTag = if ($isNativeWin) { "Native Windows Blender ($($WinRenderCtx.Active.Engine))" } else { 'Docker' }

    # 1. Update live Window Title Bar (no console spam!)
    $title = 'Render Rig Console'
    if ($null -eq $active) {
        if (-not $onAc) {
            $title = "Render Rig Console | PAUSED ON BATTERY ($pct%) | Plug in charger!"
        } else {
            $title = "Render Rig Console | IDLE | $pwrShort"
        }
    } else {
        $remStr = if ($null -ne $active.remaining_seconds) { (Format-RigDuration $active.remaining_seconds) + ' left' } else { 'running' }
        if (-not $onAc -or $active.power_paused) {
            $title = "Render Rig Console | PAUSED ON BATTERY ($pct%): $($active.agent) | Queue: $waitCount"
        } else {
            $title = "Render Rig Console | BUSY: $($active.agent) ($remStr) | Queue: $waitCount | $pwrShort"
        }
    }
    try { $Host.UI.RawUI.WindowTitle = $title } catch {}

    # 2. Event-driven color-coded console lines (only when state changes + 30s heartbeat while BUSY)
    $jobId = if ($null -ne $active) { [string]$active.job_id } else { '' }
    $isPaused = (-not $onAc) -or ($null -ne $active -and [bool]$active.power_paused)
    $waitParts = @()
    $idx = 1
    foreach ($w in $waiting) {
        $wEta = Format-RigDuration $w.eta_seconds
        $waitParts += "#${idx} $($w.agent) ('$($w.description)', eta $wEta)"
        $idx++
    }
    $waitSig = $waitParts -join ', '
    $sig = "$($snap.status)|$jobId|$isPaused|$waitSig"

    if ($jobId -ne $MonState.LastJobId) {
        if ($null -ne $active) {
            $etaStr = Format-RigDuration $active.eta_seconds
            Write-Host "[$nowLocal] >>> BUSY: Agent '$($active.agent)' running '$($active.description)' (id: $jobId, est: $etaStr) [$backendTag]" -ForegroundColor Cyan
            $MonState.LastHeartbeatUtc = $nowUtc
        } elseif ($MonState.LastJobId -ne '') {
            Write-Host "[$nowLocal] <<< IDLE: Rig is free and ready for next job (Power: $pwrShort)" -ForegroundColor Green
        }
    } elseif ($MonState.LastSignature -eq '' -and $null -eq $active) {
        if (-not $onAc) {
            Write-Host "[$nowLocal] !!! PAUSED ON BATTERY ($pwrShort): Plug in charger before starting renders." -ForegroundColor Red
        } else {
            Write-Host "[$nowLocal] <<< IDLE: Rig is free and ready for next job (Power: $pwrShort)" -ForegroundColor Green
        }
    }

    if ($isPaused -and (-not $MonState.LastPaused)) {
        if ($null -ne $active) {
            Write-Host "[$nowLocal] !!! PAUSED ON BATTERY ($pwrShort): Plug in charger to resume '$($active.agent)' ('$($active.description)')" -ForegroundColor Red
        } else {
            Write-Host "[$nowLocal] !!! PAUSED ON BATTERY ($pwrShort): New renders are held until AC power returns." -ForegroundColor Red
        }
    } elseif ((-not $isPaused) -and $MonState.LastPaused) {
        Write-Host "[$nowLocal] >>> AC POWER RESTORED ($pwrShort): Rig ready / resuming." -ForegroundColor Green
    }

    if ($waitSig -ne $MonState.LastWaitingSig) {
        if ($waitCount -gt 0) {
            Write-Host "[$nowLocal] ... QUEUE ($waitCount waiting): $waitSig" -ForegroundColor Yellow
        } elseif ($MonState.LastWaitingSig -ne '') {
            Write-Host "[$nowLocal] ... QUEUE: empty" -ForegroundColor DarkGray
        }
    }

    if ($null -ne $active -and $jobId -eq $MonState.LastJobId -and ($nowUtc - $MonState.LastHeartbeatUtc).TotalSeconds -ge 30) {
        $elStr = Format-RigDuration $active.elapsed_seconds
        $remStr = Format-RigDuration $active.remaining_seconds
        if ($isPaused) {
            Write-Host "[$nowLocal] ... PAUSED: '$($active.agent)' ('$($active.description)') | Waiting for AC charger | Queue: $waitCount" -ForegroundColor Red
        } else {
            Write-Host "[$nowLocal] ... WORKING: '$($active.agent)' ('$($active.description)') | Elapsed: $elStr | Est. Left: $remStr | Waiting: $waitCount | Power: $pwrShort" -ForegroundColor DarkCyan
        }
        $MonState.LastHeartbeatUtc = $nowUtc
    }

    $MonState.LastSignature = $sig
    $MonState.LastJobId = $jobId
    $MonState.LastWaitingSig = $waitSig
    $MonState.LastPaused = $isPaused
}
