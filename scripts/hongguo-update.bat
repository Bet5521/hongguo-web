@echo off
rem ============================================================
rem  hongguo-web quick incremental updater (launcher)
rem  Place this file and hongguo-update.ps1 in the scripts\ folder
rem  of the install directory (next to start.bat / stop.bat).
rem  Usage: double-click, or:  hongguo-update.bat -Check
rem  This file must stay ASCII-only. Logic is in hongguo-update.ps1
rem ============================================================
title hongguo-web Quick Updater
cd /d "%~dp0"

if not exist "%~dp0hongguo-update.ps1" (
  echo [ERROR] hongguo-update.ps1 not found next to this .bat file.
  echo Please keep hongguo-update.bat and hongguo-update.ps1 together in the scripts\ folder.
  pause
  exit /b 1
)

powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0hongguo-update.ps1" %*
set EXITCODE=%ERRORLEVEL%
echo.
if %EXITCODE% neq 0 (
  echo [FAILED] exit code %EXITCODE% - please screenshot this window for support.
) else (
  echo [DONE]
)
pause
exit /b %EXITCODE%
