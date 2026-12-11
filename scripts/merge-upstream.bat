@echo off
chcp 65001 >nul 2>&1
setlocal
cd /d "%~dp0.."

echo ============================================================
echo  hongguo-web : merge upstream (keep fork player settings)
echo ============================================================
echo.

where bash >nul 2>&1
if errorlevel 1 (
    echo [ERROR] Git Bash not found in PATH.
    echo   Please install Git for Windows, or run from Git Bash:
    echo     bash scripts/merge-upstream.sh
    echo.
    pause
    exit /b 1
)

bash scripts/merge-upstream.sh %*
set RC=%errorlevel%

echo.
if "%RC%"=="0" (
    echo [OK] merge script finished successfully.
) else (
    echo [ERROR] merge script failed with code %RC%. Check messages above.
)
echo.
pause
exit /b %RC%
