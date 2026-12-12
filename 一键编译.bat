@echo off
setlocal
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0build.ps1" %*
set "rc=%errorlevel%"
echo.
if not "%rc%"=="0" (
    echo [FAILED] exit code %rc%
) else (
    echo [OK] dist\batteryhub-taskbar.exe
)
pause
exit /b %rc%

