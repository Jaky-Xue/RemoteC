@echo off
chcp 65001 >nul
set PYTHONUTF8=1
cd /d "%~dp0"
if not exist ".venv\Scripts\python.exe" goto :no_venv
".venv\Scripts\python.exe" -m server.main --https %*
pause
exit /b %ERRORLEVEL%

:no_venv
echo [ERROR] Python virtualenv .venv not found.
echo Please run: python -m venv .venv ^&^& .venv\Scripts\pip install -r requirements.txt
pause
exit /b 1
