@echo off
chcp 65001 > nul
setlocal
title デスクトップアイコン配置の復元

echo ============================================================
echo   デスクトップアイコンの配置を復元します
echo ============================================================
echo.

if not exist "%~dp0DesktopLayout.json" (
    echo [エラー] 配置データファイルが見つかりません:
    echo   %~dp0DesktopLayout.json
    echo.
    echo 先に旧PCで Save-DesktopLayout.bat を実行し、
    echo 生成された DesktopLayout.json を同じフォルダに配置してください。
    echo.
    pause
    exit /b 1
)

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Restore-DesktopLayout.ps1" -InputPath "%~dp0DesktopLayout.json"
set "EXIT_CODE=%ERRORLEVEL%"

echo.
if "%EXIT_CODE%"=="0" (
    echo [完了] デスクトップアイコン配置の復元処理が終了しました。
) else (
    echo [エラー] 復元処理中にエラーが発生しました（終了コード: %EXIT_CODE%）。
)
echo.
pause
exit /b %EXIT_CODE%
