@echo off
setlocal
title PCデータ吸い出し処理

:: PowerShellスクリプトを実行（画面描画・メッセージはPS1側に一任）
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\Backup_Domain_Common.ps1"

exit /b %ERRORLEVEL%

