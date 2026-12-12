@echo off
rem Windows launcher: double-click, or run from PowerShell / cmd:  .\run-all.cmd [--check]
rem Runs run-all.sh inside WSL (Ubuntu). Works on its own: if run-all.sh is
rem not next to this file, it is downloaded from GitHub.
setlocal
chcp 65001 >nul
set "SCRIPT_URL=https://raw.githubusercontent.com/Kyrsadak/iot-dashboard/main/run-all.sh"
set "DISTRO=Ubuntu"

where wsl.exe >nul 2>&1
if errorlevel 1 goto :install_wsl

rem Prefer the distribution called "Ubuntu"; otherwise use the default one
rem if it is Ubuntu/Debian (not e.g. docker-desktop).
wsl.exe -d %DISTRO% -e true >nul 2>&1
if not errorlevel 1 goto :have_distro
wsl.exe -e sh -c "grep -qiE 'ubuntu|debian' /etc/os-release" >nul 2>&1
if errorlevel 1 goto :install_wsl
set "DISTRO="

:have_distro
set "HERE=%~dp0."
if exist "%~dp0run-all.sh" goto :run

echo run-all.sh not found next to this file - downloading it from GitHub...
set "HERE=%TEMP%\iot-run"
if not exist "%HERE%" mkdir "%HERE%"
curl.exe -fsSL -o "%HERE%\run-all.sh" "%SCRIPT_URL%"
if errorlevel 1 (
    echo Download failed. Check the internet connection and try again.
    goto :end_error
)

:run
if defined DISTRO (
    wsl.exe -d %DISTRO% --cd "%HERE%" -- bash ./run-all.sh %*
) else (
    wsl.exe --cd "%HERE%" -- bash ./run-all.sh %*
)
set RC=%ERRORLEVEL%
echo.
pause
exit /b %RC%

:install_wsl
echo.
echo Ubuntu (WSL) is not installed on this computer.
echo It is needed for Docker, Jenkins and the AI agent.
echo.
choice /C YN /M "Install Ubuntu now (asks for administrator rights, about 1 GB)"
if errorlevel 2 goto :end_error
wsl.exe --install -d Ubuntu
echo.
echo When the installation finishes:
echo   1. Restart the computer if Windows asks for it.
echo   2. Open "Ubuntu" from the Start menu once and create a user name and password.
echo   3. Run this file again.
goto :end_error

:end_error
echo.
pause
exit /b 1
