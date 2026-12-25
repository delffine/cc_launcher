@echo off
chcp 65001 >nul
setlocal
REM Universal Claude Code launcher wrapper.
REM Copy ONLY this .bat into any project folder and run it there:
REM it calls launcher.ps1 from the central cc_launcher folder, while the
REM current working directory stays the project folder (Claude picks it up).
REM
REM Override location if cc_launcher was moved:  set CC_LAUNCHER_PS1=C:\path\launcher.ps1

set "PS1="
if defined CC_LAUNCHER_PS1 if exist "%CC_LAUNCHER_PS1%" set "PS1=%CC_LAUNCHER_PS1%"
if not defined PS1 if exist "%~dp0launcher.ps1" set "PS1=%~dp0launcher.ps1"
if not defined PS1 if exist "D:\-=ai=-\claude_code\cc_launcher\launcher.ps1" set "PS1=D:\-=ai=-\claude_code\cc_launcher\launcher.ps1"
if not defined PS1 if exist "%USERPROFILE%\.claude-launcher\launcher.ps1" set "PS1=%USERPROFILE%\.claude-launcher\launcher.ps1"
if not defined PS1 (
  echo [cc_launcher] launcher.ps1 not found.
  echo Set CC_LAUNCHER_PS1 to its full path, or restore D:\-=ai=-\claude_code\cc_launcher
  pause
  exit /b 1
)

powershell -NoProfile -ExecutionPolicy Bypass -File "%PS1%" %*
set "rc=%errorlevel%"
if not "%rc%"=="0" (
  echo.
  echo Launcher exited with code %rc%.
  pause
)
endlocal
