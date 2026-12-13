#Requires -Version 5.1
<#
.SYNOPSIS
    デスクトップアイコンの配置を UTF-8 JSON ファイルに保存します。
.PARAMETER OutputPath
    出力先 JSON ファイルパス（既定: スクリプトと同じフォルダの DesktopLayout.json）
.EXAMPLE
    .\Save-DesktopLayout.ps1 -OutputPath .\DesktopLayout.json
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$OutputPath = (Join-Path (Split-Path $PSScriptRoot -Parent) "data\DesktopLayout.json")
)

$ErrorActionPreference = "Stop"

. (Join-Path $PSScriptRoot "DesktopLayout_Common.ps1")

$displayInfo = Get-DesktopDisplayInfo
$icons = Get-DesktopIconPositions | ForEach-Object {
    [PSCustomObject]@{
        Name = $_.Name
        X    = $_.X
        Y    = $_.Y
    }
}

$payload = [PSCustomObject]@{
    SavedAt    = (Get-Date).ToString("o")
    Resolution = [PSCustomObject]@{
        Width        = $displayInfo.Width
        Height       = $displayInfo.Height
        Dpi          = $displayInfo.Dpi
        ScalePercent = $displayInfo.ScalePercent
    }
    IconCount  = @($icons).Count
    Icons      = @($icons)
}

$parentDir = Split-Path -Path $OutputPath -Parent
if ($parentDir -and -not (Test-Path -LiteralPath $parentDir)) {
    New-Item -ItemType Directory -Path $parentDir -Force | Out-Null
}

$resolvedOutput = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath)
$json = $payload | ConvertTo-Json -Depth 4
[System.IO.File]::WriteAllText($resolvedOutput, $json, [System.Text.UTF8Encoding]::new($false))

Write-Host ("デスクトップアイコン配置を保存しました: {0} ({1} 件, 解像度 {2}x{3}, スケーリング {4}%)" -f $resolvedOutput, $payload.IconCount, $displayInfo.Width, $displayInfo.Height, $displayInfo.ScalePercent) -ForegroundColor Green
