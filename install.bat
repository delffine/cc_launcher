@echo off
chcp 65001 >nul
setlocal
set "SRC=%~dp0"
set "DST=%USERPROFILE%\.claude-launcher"
if not exist "%DST%" mkdir "%DST%"
copy /Y "%SRC%launcher.ps1" "%DST%\launcher.ps1" >nul
copy /Y "%SRC%launcher.config.json" "%DST%\launcher.config.json" >nul
echo Installed to: %DST%
echo.
echo Now copy "%SRC%claude_start.bat" into any project folder and run it there.
echo (or use "%DST%\launcher.ps1" directly; set CC_LAUNCHER_PS1 to override the path)
pause
endlocal
