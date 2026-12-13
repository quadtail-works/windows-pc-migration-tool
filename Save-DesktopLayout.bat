@echo off
chcp 65001 > nul
setlocal
title デスクトップアイコン配置の保存

echo ============================================================
echo   デスクトップアイコンの配置を保存します
echo ============================================================
echo.

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Save-DesktopLayout.ps1" -OutputPath "%~dp0DesktopLayout.json"
set "EXIT_CODE=%ERRORLEVEL%"

echo.
if "%EXIT_CODE%"=="0" (
    echo [完了] デスクトップアイコン配置の保存が正常に終了しました。
    echo 保存先: %~dp0DesktopLayout.json
) else (
    echo [エラー] 保存処理中にエラーが発生しました（終了コード: %EXIT_CODE%）。
)
echo.
pause
exit /b %EXIT_CODE%
