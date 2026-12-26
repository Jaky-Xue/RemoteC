@echo off
chcp 65001 >nul
cd /d "%~dp0"
if not exist ".venv\Scripts\pyinstaller.exe" (
  echo Installing PyInstaller...
  ".venv\Scripts\pip.exe" install pyinstaller
)
".venv\Scripts\pyinstaller.exe" --clean --noconfirm RemoteC.spec
echo.
echo Output: dist\RemoteC.exe
pause
