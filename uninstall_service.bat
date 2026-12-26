@echo off
set "PS_SCRIPT=%~dp0server\install_service.ps1"
net session >nul 2>&1
if %errorLevel% NEQ 0 (
  echo Requesting Administrator privilege to uninstall RemoteC System Service...
  powershell -NoProfile -Command "Start-Process powershell -Verb RunAs -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File','%PS_SCRIPT%','-Uninstall'"
  exit /b
)
powershell -NoProfile -ExecutionPolicy Bypass -File "%PS_SCRIPT%" -Uninstall
