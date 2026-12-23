# Stops any running Start-RenderNode.ps1 process, render-worker, and WSL keepalive.

. (Join-Path $PSScriptRoot 'RigPaths.ps1')

$selfPid = $PID
$procs = Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" | Where-Object {
    $_.ProcessId -ne $selfPid -and $_.CommandLine -like '*Start-RenderNode.ps1*'
}
foreach ($p in $procs) {
    Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
    Write-Output "Stopped rig console/watcher (PID $($p.ProcessId))"
}

& wsl.exe -d render-host -u root -- sh -c "cd $RigRootWsl/docker && docker compose down"
if ($LASTEXITCODE -eq 0) {
    Write-Output 'Stopped render-worker container.'
} else {
    Write-Warning 'docker compose down returned non-zero status (WSL host may already be stopped).'
}

$keepalives = Get-CimInstance Win32_Process -Filter "Name = 'wsl.exe'" | Where-Object { $_.CommandLine -like '*render-host*sleep infinity*' }
foreach ($k in $keepalives) {
    Stop-Process -Id $k.ProcessId -Force -ErrorAction SilentlyContinue
    Write-Output "Stopped WSL keepalive (PID $($k.ProcessId))"
}
