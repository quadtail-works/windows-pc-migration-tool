@echo off
setlocal
title デスクトップアイコン配置の復元

echo ============================================================
echo   デスクトップアイコンの配置を復元します
echo ============================================================
echo.

if not exist "%~dp0data\DesktopLayout.json" (
    echo [エラー] 配置データファイルが見つかりません:
    echo   %~dp0data\DesktopLayout.json
    echo.
    echo 先に旧PCで 03_Save_DesktopLayout.bat を実行し、
    echo 生成された DesktopLayout.json をdata フォルダに配置してください。
    echo.
    pause
    exit /b 1
)

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\Restore-DesktopLayout.ps1" -InputPath "%~dp0data\DesktopLayout.json"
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
