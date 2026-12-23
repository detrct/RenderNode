param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('add', 'list', 'grant', 'revoke', 'remove', 'suspend', 'resume', 'status', 'sync')]
    [string]$Action,

    [string]$AgentName,
    [string]$PublicKey,
    [string]$FromAgent,
    [string]$ToAgent,

    [ValidateSet('ro', 'rw')]
    [string]$Mode = 'ro',

    [switch]$DeleteFiles
)

$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'RigPaths.ps1')

$RegistryPath = Join-Path $RigRoot 'agents.json'
$KeysDir = Join-Path $RigRoot 'keys\agents'
$SharedRoot = $RigSharedRoot
$QueueRoot = Join-Path $RigRoot 'install-queue'
$WslDistro = 'render-host'
$ContainerName = 'render-worker'
$NameRegex = '^[a-z][a-z0-9_-]{1,23}$'
$ReservedNames = @('root','daemon','bin','sys','sync','games','man','lp','mail','news','uucp','proxy','www-data','backup','list','irc','nobody','sshd','ubuntu','renderuser','render_agents','admin','all')

foreach ($d in @($KeysDir, $SharedRoot, $QueueRoot)) {
    if (-not (Test-Path $d)) {
        New-Item -ItemType Directory -Path $d -Force | Out-Null
    }
}

function Load-Registry {
    if (-not (Test-Path $RegistryPath)) {
        return [pscustomobject]@{ agents = @(); grants = @() }
    }
    $raw = Get-Content -Path $RegistryPath -Raw -Encoding UTF8
    if ([string]::IsNullOrWhiteSpace($raw)) {
        return [pscustomobject]@{ agents = @(); grants = @() }
    }
    $obj = $raw | ConvertFrom-Json
    $agents = @()
    if ($null -ne $obj.agents) { $agents = @($obj.agents) }
    $grants = @()
    if ($null -ne $obj.grants) { $grants = @($obj.grants) }
    return [pscustomobject]@{ agents = $agents; grants = $grants }
}

function Save-Registry {
    param($Reg)
    $out = [ordered]@{
        agents = @($Reg.agents)
        grants = @($Reg.grants)
    }
    $json = $out | ConvertTo-Json -Depth 6
    [System.IO.File]::WriteAllText($RegistryPath, $json.Replace("`r`n", "`n"), [System.Text.UTF8Encoding]::new($false))
}

function Test-ValidAgentName {
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name) -or ($Name -notmatch $NameRegex) -or ($ReservedNames -contains $Name)) {
        throw "Invalid agent name '$Name'. Use 2-24 chars: lowercase letters, digits, '-' or '_', starting with a letter."
    }
}

function Sync-ToWsl {
    $reg = Load-Registry
    # Ensure /etc/render-node/keys exists and copy registry + active .pub keys with root:root 0644
    & wsl.exe -d $WslDistro -u root -- sh -c 'mkdir -p /etc/render-node/keys && chmod 0755 /etc/render-node /etc/render-node/keys'
    if ($LASTEXITCODE -ne 0) { throw 'Failed to prepare /etc/render-node inside WSL.' }

    & wsl.exe -d $WslDistro -u root -- cp "$RigRootWsl/agents.json" /etc/render-node/agents.json
    & wsl.exe -d $WslDistro -u root -- chmod 0644 /etc/render-node/agents.json
    & wsl.exe -d $WslDistro -u root -- chown root:root /etc/render-node/agents.json

    # Remove stale public keys not in registry
    $existingPubs = & wsl.exe -d $WslDistro -u root -- sh -c 'ls -1 /etc/render-node/keys/*.pub 2>/dev/null || true'
    $activeNames = @($reg.agents | ForEach-Object { [string]$_.name })
    foreach ($p in ($existingPubs -split "`n")) {
        $p = $p.Trim()
        if (-not $p) { continue }
        $base = [System.IO.Path]::GetFileNameWithoutExtension($p)
        if ($activeNames -notcontains $base) {
            & wsl.exe -d $WslDistro -u root -- rm -f "/etc/render-node/keys/$base.pub"
        }
    }

    foreach ($a in $reg.agents) {
        $n = [string]$a.name
        $isSuspended = ($null -ne $a.suspended -and [bool]$a.suspended)
        if ($isSuspended) {
            & wsl.exe -d $WslDistro -u root -- rm -f "/etc/render-node/keys/$n.pub"
            continue
        }
        $winPub = Join-Path $KeysDir "${n}_ed25519.pub"
        if (Test-Path $winPub) {
            $wslPub = "$RigRootWsl/keys/agents/${n}_ed25519.pub"
            & wsl.exe -d $WslDistro -u root -- cp $wslPub "/etc/render-node/keys/$n.pub"
            & wsl.exe -d $WslDistro -u root -- chown root:root "/etc/render-node/keys/$n.pub"
            & wsl.exe -d $WslDistro -u root -- chmod 0644 "/etc/render-node/keys/$n.pub"
        }
    }

    # If container is running, invoke sync-agents live
    $running = (& wsl.exe -d $WslDistro -u root -- docker ps --filter "name=^${ContainerName}$" --format '{{.Names}}' 2>$null | Out-String).Trim()
    if ($running -eq $ContainerName) {
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        $out = & wsl.exe -d $WslDistro -u root -- docker exec -u 0 $ContainerName /usr/local/sbin/sync-agents 2>&1
        $rc = $LASTEXITCODE
        $ErrorActionPreference = $prevEap
        if ($rc -ne 0) { throw "sync-agents failed inside ${ContainerName}: $($out | Out-String)" }
        Write-Output ($out | Out-String).Trim()
    } else {
        Write-Output "Synced to /etc/render-node (container '$ContainerName' not currently running; will apply on start)."
    }
}

function Stop-AgentWork {
    param([string]$Name)
    # Removing native render requests makes the rig console stop an active native render.
    Get-ChildItem -Path (Join-Path $QueueRoot $Name) -Filter '*.winrender.json' -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue

    $running = (& wsl.exe -d $WslDistro -u root -- docker ps --filter "name=^${ContainerName}$" --format '{{.Names}}' 2>$null | Out-String).Trim()
    if ($running -ne $ContainerName) { return $true }
    # pkill exit codes: 0 = stopped, 1 = nothing was running, anything else = failure
    & wsl.exe -d $WslDistro -u root -- docker exec -u 0 $ContainerName pkill -KILL -u $Name | Out-Null
    return ($LASTEXITCODE -in 0, 1)
}

function Get-NextId {
    param([int[]]$Used, [int]$Start)
    $id = $Start
    while ($Used -contains $id) { $id++ }
    return $id
}

$reg = Load-Registry

switch ($Action) {
    'list' {
        Write-Output '=== Registered Agents ==='
        if ($reg.agents.Count -eq 0) {
            Write-Output '(none)'
        } else {
            $reg.agents | Select-Object name, uid, share_gid, suspended, created_at | Format-Table -AutoSize
        }
        Write-Output '=== Cross-Agent Folder Grants ==='
        if ($reg.grants.Count -eq 0) {
            Write-Output '(none - all agent folders strictly isolated)'
        } else {
            $reg.grants | Select-Object from, to, mode, granted_at | Format-Table -AutoSize
        }
    }

    'status' {
        & wsl.exe -d $WslDistro -u root -- docker exec $ContainerName /usr/local/bin/render-status
    }

    'sync' {
        Save-Registry $reg
        Sync-ToWsl
    }

    'add' {
        Test-ValidAgentName $AgentName
        $existing = $reg.agents | Where-Object { $_.name -eq $AgentName }
        if ($existing) {
            throw "Agent '$AgentName' already exists."
        }

        $usedUids = @($reg.agents | ForEach-Object { [int]$_.uid })
        $usedShareGids = @($reg.agents | ForEach-Object { [int]$_.share_gid })
        $uid = Get-NextId -Used $usedUids -Start 2001
        $shareGid = Get-NextId -Used $usedShareGids -Start 3001

        $privKey = Join-Path $KeysDir "${AgentName}_ed25519"
        $pubKeyPath = Join-Path $KeysDir "${AgentName}_ed25519.pub"
        if (-not [string]::IsNullOrWhiteSpace($PublicKey)) {
            $pk = $PublicKey.Trim()
            if ($pk -notmatch '^ssh-ed25519 [A-Za-z0-9+/=]{40,120}( [A-Za-z0-9._@-]{1,64})?$') {
                throw 'Invalid SSH ed25519 public key format.'
            }
            [System.IO.File]::WriteAllText($pubKeyPath, "$pk`n", [System.Text.UTF8Encoding]::new($false))
        } elseif (-not (Test-Path $privKey)) {
            & ssh-keygen.exe -t ed25519 -N '""' -C "render-agent-$AgentName" -f $privKey
            if ($LASTEXITCODE -ne 0) { throw "ssh-keygen failed for $AgentName" }
        }

        foreach ($sub in @('', 'skills', 'skills\bin', 'renders', 'projects')) {
            $p = if ($sub) { Join-Path $SharedRoot "$AgentName\$sub" } else { Join-Path $SharedRoot $AgentName }
            New-Item -ItemType Directory -Path $p -Force | Out-Null
        }
        New-Item -ItemType Directory -Path (Join-Path $QueueRoot $AgentName) -Force | Out-Null

        $newAgent = [ordered]@{
            name       = $AgentName
            uid        = $uid
            gid        = $uid
            share_gid  = $shareGid
            created_at = (Get-Date).ToUniversalTime().ToString('o')
        }
        $reg.agents = @($reg.agents) + [pscustomobject]$newAgent
        Save-Registry $reg
        Sync-ToWsl

        Write-Output ''
        Write-Output "=== Agent '$AgentName' Created ==="
        Write-Output "Private Folder:   $SharedRoot\$AgentName  <->  /render/$AgentName"
        Write-Output "SSH Private Key:  $privKey"
        Write-Output ''
        Write-Output 'Add to ~/.ssh/config on the agent PC:'
        Write-Output @"
Host render-$AgentName
    HostName <RIG_IP_OR_HOSTNAME>
    Port 22222
    User $AgentName
    IdentityFile ~/.ssh/${AgentName}_ed25519
    IdentitiesOnly yes
"@
    }

    'grant' {
        Test-ValidAgentName $FromAgent
        Test-ValidAgentName $ToAgent
        if ($FromAgent -eq $ToAgent) { throw 'FromAgent and ToAgent cannot be the same.' }
        if (-not ($reg.agents | Where-Object { $_.name -eq $FromAgent })) { throw "Agent '$FromAgent' is not registered." }
        if (-not ($reg.agents | Where-Object { $_.name -eq $ToAgent })) { throw "Agent '$ToAgent' is not registered." }

        $filtered = @($reg.grants | Where-Object { -not ($_.from -eq $FromAgent -and $_.to -eq $ToAgent) })
        $grant = [pscustomobject][ordered]@{
            from       = $FromAgent
            to         = $ToAgent
            mode       = $Mode
            granted_at = (Get-Date).ToUniversalTime().ToString('o')
        }
        $reg.grants = $filtered + $grant
        Save-Registry $reg
        Sync-ToWsl
        Write-Output "Granted '$FromAgent' -> '/render/$ToAgent' ($Mode)."
    }

    'revoke' {
        Test-ValidAgentName $FromAgent
        Test-ValidAgentName $ToAgent
        $before = @($reg.grants).Count
        $reg.grants = @($reg.grants | Where-Object { -not ($_.from -eq $FromAgent -and $_.to -eq $ToAgent) })
        Save-Registry $reg
        Sync-ToWsl
        if (@($reg.grants).Count -lt $before) {
            Write-Output "Revoked '$FromAgent' access to '/render/$ToAgent'."
        } else {
            Write-Output "No active grant existed for '$FromAgent' -> '/render/$ToAgent'."
        }
    }

    'remove' {
        Test-ValidAgentName $AgentName
        $reg.agents = @($reg.agents | Where-Object { $_.name -ne $AgentName })
        $reg.grants = @($reg.grants | Where-Object { $_.from -ne $AgentName -and $_.to -ne $AgentName })
        Save-Registry $reg
        if (-not (Stop-AgentWork -Name $AgentName)) { Write-Warning "Could not stop running jobs of '$AgentName'." }

        $dropDir = Join-Path $QueueRoot $AgentName
        if (Test-Path $dropDir) { Remove-Item -Path $dropDir -Recurse -Force -ErrorAction SilentlyContinue }

        $privKey = Join-Path $KeysDir "${AgentName}_ed25519"
        $pubKey = Join-Path $KeysDir "${AgentName}_ed25519.pub"
        Remove-Item -Path $privKey, $pubKey -Force -ErrorAction SilentlyContinue

        if ($DeleteFiles) {
            $ws = Join-Path $SharedRoot $AgentName
            if (Test-Path $ws) { Remove-Item -Path $ws -Recurse -Force }
            Write-Output "Deleted workspace $ws."
        } else {
            Write-Output "Preserved workspace $SharedRoot\$AgentName (pass -DeleteFiles to delete)."
        }

        Sync-ToWsl
        Write-Output "Removed agent '$AgentName'."
    }

    'suspend' {
        Test-ValidAgentName $AgentName
        $found = $false
        $updated = @()
        foreach ($a in $reg.agents) {
            if ($a.name -eq $AgentName) {
                $found = $true
                $updated += [pscustomobject][ordered]@{
                    name       = [string]$a.name
                    uid        = [int]$a.uid
                    gid        = [int]$a.gid
                    share_gid  = [int]$a.share_gid
                    suspended  = $true
                    created_at = [string]$a.created_at
                }
            } else {
                $updated += $a
            }
        }
        if (-not $found) { throw "Agent '$AgentName' is not registered." }
        $reg.agents = $updated
        Save-Registry $reg
        Sync-ToWsl
        # Terminate only the offending agent's processes; other agents' active renders continue!
        if (-not (Stop-AgentWork -Name $AgentName)) {
            throw "Key for '$AgentName' was revoked, but its running jobs could NOT be stopped. Run scripts\Stop-RenderNode.ps1 to stop the rig."
        }
        Write-Output "Suspended agent '$AgentName' (key revoked & sessions terminated; other agents unaffected)."
    }

    'resume' {
        Test-ValidAgentName $AgentName
        $found = $false
        $updated = @()
        foreach ($a in $reg.agents) {
            if ($a.name -eq $AgentName) {
                $found = $true
                $updated += [pscustomobject][ordered]@{
                    name       = [string]$a.name
                    uid        = [int]$a.uid
                    gid        = [int]$a.gid
                    share_gid  = [int]$a.share_gid
                    suspended  = $false
                    created_at = [string]$a.created_at
                }
            } else {
                $updated += $a
            }
        }
        if (-not $found) { throw "Agent '$AgentName' is not registered." }
        $reg.agents = $updated
        Save-Registry $reg
        Sync-ToWsl
        Write-Output "Resumed agent '$AgentName' (SSH key restored)."
    }
}
