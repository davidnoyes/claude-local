@echo off
rem Double-click this (as your normal user, not "Run as administrator") to run the setup.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Setup-LocalQwen.ps1" %*
echo.
pause
