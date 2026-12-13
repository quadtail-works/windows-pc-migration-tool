@echo off
setlocal
title PCƒf[ƒ^•œŒ³ˆ—

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\Restore_Domain_Common.ps1"

exit /b %ERRORLEVEL%