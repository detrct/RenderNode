@echo off
title Render Rig Console
cd /d "%~dp0"

if not exist "%~dp0config.json" (
    echo First-time setup: configuring Windows Firewall and port forwarding...
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\Configure-Network.ps1"
)

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\Start-RenderNode.ps1"
echo.
pause
