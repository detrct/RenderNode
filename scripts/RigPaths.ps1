# Shared paths and owner settings. Everything is relative to this folder, so the rig can live anywhere.
$RigRoot = Split-Path -Parent $PSScriptRoot

function ConvertTo-RigWslPath {
    param([string]$Path)
    # These paths are passed to a shell inside WSL, so only plain characters are accepted.
    if ($Path -notmatch '^([A-Za-z]):\\([A-Za-z0-9._\\-]+)$') {
        throw "Path '$Path' is not supported. Use a drive path without spaces, such as D:\RenderNode."
    }
    return '/mnt/' + $matches[1].ToLowerInvariant() + '/' + $matches[2].Replace('\', '/').TrimEnd('/')
}

$RigSharedRoot = Join-Path $RigRoot 'shared'
$RigNativeRender = $false
$rigSettingsPath = Join-Path $RigRoot 'settings.json'
if (Test-Path $rigSettingsPath) {
    $rigSettings = Get-Content -Path $rigSettingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($rigSettings.SharedRoot) { $RigSharedRoot = [string]$rigSettings.SharedRoot }
    $RigNativeRender = ($rigSettings.EnableNativeWindowsRender -eq $true)
}

$RigRootWsl = ConvertTo-RigWslPath $RigRoot
$RigSharedRootWsl = ConvertTo-RigWslPath $RigSharedRoot

function Write-RigComposeEnv {
    # docker compose reads this file for the folder mounts in docker-compose.yml
    $text = "RIG_ROOT=$RigRootWsl`nRIG_SHARED=$RigSharedRootWsl`n"
    [System.IO.File]::WriteAllText((Join-Path $RigRoot 'docker\.env'), $text, [System.Text.UTF8Encoding]::new($false))
}
