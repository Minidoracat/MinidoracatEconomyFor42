@echo off
rem Listing requests host tool. Double-click: summary. Other uses: see README (listing requests host tool).
rem Example: Listing_Requests.cmd receipt --batch b20261218-1 --root D:\Zomboid\mod_storage\minidoracateconomyfor42\MinidoracatEconomy
chcp 65001 >nul
set "PYTHONUTF8=1"
cd /d "%~dp0"
set "PY=python"
where uv >nul 2>nul && set "PY=uv run --no-project python"
if "%~1"=="" (
  %PY% -B scripts\listing_requests.py summary
) else (
  %PY% -B scripts\listing_requests.py %*
)
set "CODE=%errorlevel%"
echo.
echo exit=%CODE%
pause
exit /b %CODE%
