@echo off
setlocal
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0uwfmgr-pro.ps1" %*
exit /b %ERRORLEVEL%
