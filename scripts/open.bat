@echo off
@setlocal DisableDelayedExpansion
@title hongguo-web

@rem ================================================================
@rem  Start hongguo-web with an update check first.
@rem
@rem  Flow:
@rem    1) run hongguo-update.ps1 in -NoStart -BestEffort mode
@rem       - downloads new files while the old service is still alive
@rem       - stops the service only when all files are ready
@rem       - swaps files and exits WITHOUT starting anything
@rem       - network problems are warnings only, never block startup
@rem    2) launch tray.ps1 in the background: once the service is up it
@rem       hides this console and shows a tray icon; clicking the icon
@rem       toggles the console window back and forth
@rem    3) call the original start.bat, which owns all startup logic
@rem
@rem  Design rule inherited from start.bat: keep this file 100% ASCII
@rem  and free of "chcp". cmd.exe tracks batch position by byte offset,
@rem  so any encoding switch here can desynchronise it and echo garbage.
@rem  All decision making lives in PowerShell / Node, not in cmd.
@rem ================================================================

@cd /d "%~dp0.."

echo.
echo   Checking for updates before start...

if not exist "%~dp0hongguo-update.ps1" goto :no_updater

powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0hongguo-update.ps1" -NoStart -BestEffort
if errorlevel 1 echo   [WARN] Update failed; starting the current version anyway.

:start_app
@rem --- grab the shared console HWND, then arm the tray helper -----------
set "CONSOLE_HWND="
for /f "usebackq delims=" %%H in (`powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0console-hwnd.ps1"`) do set "CONSOLE_HWND=%%H"

if defined CONSOLE_HWND start "" /b powershell -NoProfile -Sta -ExecutionPolicy Bypass -File "%~dp0tray.ps1" -Hwnd %CONSOLE_HWND% -IconPath "%~dp0..\web\hongguo.ico" >nul 2>&1

echo.
echo   The console will collapse into the system tray after the service starts.
echo   Click the tray icon to bring it back or hide it again.
echo.

call "%~dp0start.bat" %*
exit /b %ERRORLEVEL%

:no_updater
echo   [WARN] hongguo-update.ps1 not found; starting without update check.
goto :start_app
