@echo off
rem Windows launcher: double-click, or run from PowerShell / cmd:  .\run-all.cmd [--check]
rem Runs run-all.sh inside WSL (Ubuntu), where the whole project lives.
chcp 65001 >nul
where wsl.exe >nul 2>&1
if errorlevel 1 (
    echo WSL is not installed. In PowerShell as Administrator run:  wsl --install -d Ubuntu
    echo Then restart the computer and run this file again.
    pause
    exit /b 1
)
wsl.exe -e true >nul 2>&1
if errorlevel 1 (
    echo No Linux distribution in WSL. In PowerShell run:  wsl --install -d Ubuntu
    pause
    exit /b 1
)
wsl.exe --cd "%~dp0." -- bash ./run-all.sh %*
set RC=%ERRORLEVEL%
echo.
pause
exit /b %RC%
