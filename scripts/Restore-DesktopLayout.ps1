#Requires -Version 5.1
<#
.SYNOPSIS
    UTF-8 JSON ファイルからデスクトップアイコンの配置を復元します。
.PARAMETER InputPath
    入力 JSON ファイルパス（既定: スクリプトと同じフォルダの DesktopLayout.json）
.PARAMETER Force
    解像度不一致などの確認プロンプトをスキップし、ベストエフォートで続行します（一括移行ツールからの自動呼び出し用）
.EXAMPLE
    .\Restore-DesktopLayout.ps1 -InputPath .\DesktopLayout.json
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$InputPath = (Join-Path (Split-Path $PSScriptRoot -Parent) "data\DesktopLayout.json"),
    [Alias("NonInteractive")]
    [switch]$Force
)

$ErrorActionPreference = "Stop"

if (-not (Test-Path -LiteralPath $InputPath)) {
    throw "指定されたファイルが見つかりません: $InputPath"
}

. (Join-Path $PSScriptRoot "DesktopLayout_Common.ps1")

Write-Host "============================================================" -ForegroundColor Cyan
Write-Host "【ご注意】デスクトップアイコンの「自動整列」が ON の場合、" -ForegroundColor Yellow
Write-Host "座標の復元は反映されません。反映されないときはデスクトップを" -ForegroundColor Yellow
Write-Host "右クリック → [表示] → [アイコンの自動整列] のチェックを外して" -ForegroundColor Yellow
Write-Host "から再実行してください。" -ForegroundColor Yellow
Write-Host "============================================================" -ForegroundColor Cyan

$resolvedInput = (Resolve-Path -LiteralPath $InputPath).Path
$rawJson = [System.IO.File]::ReadAllText($resolvedInput, [System.Text.UTF8Encoding]::new($false))
$layoutData = $rawJson | ConvertFrom-Json

if (-not $layoutData.Icons) {
    Write-Warning "JSON 内にアイコン情報 (Icons) が含まれていません。"
    return
}

$currentDisplay = Get-DesktopDisplayInfo
if ($layoutData.Resolution -and ($layoutData.Resolution.Width -ne $currentDisplay.Width -or $layoutData.Resolution.Height -ne $currentDisplay.Height)) {
    Write-Warning ("保存時の解像度 ({0}x{1}) と現在の解像度 ({2}x{3}) が異なります。" -f $layoutData.Resolution.Width, $layoutData.Resolution.Height, $currentDisplay.Width, $currentDisplay.Height)
    Write-Host "============================================================" -ForegroundColor Yellow
    Write-Host "【解像度不一致のご案内】" -ForegroundColor Yellow
    Write-Host "可能であれば保存時と同じ解像度に合わせてから再実行してください。" -ForegroundColor White
    Write-Host "新旧PCの仕様等で解像度を合わせられない場合は、このまま続行すると" -ForegroundColor White
    Write-Host "ある程度の座標は復元されますがズレが生じるため、残りは手動で微調整してください。" -ForegroundColor White
    Write-Host "============================================================" -ForegroundColor Yellow

    if (-not $Force) {
        $answer = Read-Host "このまま復元を続行しますか？ [Y: 続行 / N: 中断] (既定: N)"
        if ($answer -notmatch '^\s*[yY]\s*$') {
            Write-Host "復元を中断しました。解像度を調整した上で再度実行してください。" -ForegroundColor Yellow
            return
        }
    }
    else {
        Write-Warning "非対話モード (-Force) のため、解像度不一致のままベストエフォートで復元を続行します。"
    }
}

$listView = [DesktopLayoutWin32]::GetDesktopListViewHandle()
if ($listView -eq [IntPtr]::Zero) {
    throw "デスクトップの SysListView32 ハンドルを取得できませんでした。"
}

$autoArrangeResult = Disable-DesktopAutoArrange -ListViewHandle $listView
if ($autoArrangeResult.Success) {
    if ($autoArrangeResult.Changed) {
        Write-Host $autoArrangeResult.Message -ForegroundColor Cyan
    }
}
else {
    Write-Warning $autoArrangeResult.Message
}

$currentIcons = Get-DesktopIconPositions
$iconIndexMap = @{}
foreach ($icon in $currentIcons) {
    if (-not $iconIndexMap.ContainsKey($icon.Name)) {
        $iconIndexMap[$icon.Name] = $icon.Index
    }
}

$restoredCount = 0
$skippedCount  = 0

foreach ($savedIcon in $layoutData.Icons) {
    $name = [string]$savedIcon.Name
    if ($iconIndexMap.ContainsKey($name)) {
        $idx = $iconIndexMap[$name]
        $ok = Set-DesktopIconPosition -ListViewHandle $listView -Index $idx -X ([int]$savedIcon.X) -Y ([int]$savedIcon.Y)
        if ($ok) {
            $restoredCount++
        }
        else {
            Write-Warning "アイコン '$name' (Index: $idx) の座標設定に失敗しました。"
            $skippedCount++
        }
    }
    else {
        Write-Warning "デスクトップ上にアイコン '$name' が見つからないためスキップしました。"
        $skippedCount++
    }
}

Write-Host ("デスクトップアイコン配置の復元が完了しました: 復元 {0} 件 / スキップ {1} 件" -f $restoredCount, $skippedCount) -ForegroundColor Green
