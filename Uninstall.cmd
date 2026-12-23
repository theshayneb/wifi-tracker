@echo off
if not exist "%~dp0setup.ps1" (
  echo Please extract the whole zip file first, then run Uninstall again.
  pause
  exit /b 1
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0setup.ps1" -Action Uninstall
echo.
pause
