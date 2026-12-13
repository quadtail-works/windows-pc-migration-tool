# =============================================================
#  データ移行ツール（吸い出し・復元）エラー動作テスト用 仕込み・後片付けスクリプト
#  A〜C は主に吸い出し（01_Backup_OldPC.bat）用。A1〜A6・B1 は復元（02_Restore_NewPC.bat）でも使える。R1・R2 は復元専用
#
#  配置: 外付けSSD上のツールと同じフォルダ（01_Backup_OldPC.bat / Backup_Config.json と同じ場所）
#  実行: PowerShell（管理者ではない通常の画面）で
#          powershell -NoProfile -ExecutionPolicy Bypass -File E:\Test-BackupErrorScenario.ps1
#        引数なしで実行するとメニューを表示する。-Scenario C1 のように直接指定も可。
#
#  ・設定ファイルを書き換えるシナリオは、最初に Backup_Config.json.testbak へ退避し、
#    常に退避した元の内容から書き換える（シナリオを続けて実行しても変更が重ならない）
#  ・Restore で元に戻し、Cleanup でテスト用ファイルも削除する
# =============================================================
param(
    [ValidateSet('Prepare', 'A1', 'A2', 'A3', 'A4', 'A5', 'A6', 'B1', 'B2', 'C1', 'C2', 'C3', 'R1', 'R2', 'Restore', 'Cleanup')]
    [string]$Scenario,
    # 通常は変更不要（このスクリプト自体の動作確認用）
    [string]$TestDir = 'C:\TestBK',
    [string]$A4Dir = 'C:\Temp\BackupTest'
)

[Console]::OutputEncoding = [System.Text.Encoding]::GetEncoding(932);

$ToolDir      = $PSScriptRoot;
$ConfigPath   = Join-Path $ToolDir 'Backup_Config.json';
$ConfigBackup = Join-Path $ToolDir 'Backup_Config.json.testbak';
$ConfigA1     = Join-Path $ToolDir 'Backup_Config.json.A1off';
$LockFile     = Join-Path $TestDir 'lock.txt';
$DenyFile     = Join-Path $TestDir 'deny.txt';
$Utf8Bom      = New-Object System.Text.UTF8Encoding $true;

function Write-Info([string]$m)  { Write-Host $m -ForegroundColor Cyan; }
function Write-Ok([string]$m)    { Write-Host $m -ForegroundColor Green; }
function Write-Warn([string]$m)  { Write-Host $m -ForegroundColor Yellow; }
function Write-Err([string]$m)   { Write-Host $m -ForegroundColor Red; }

# サインイン中ユーザーの SID（本体スクリプトと同じく、同一セッションの explorer.exe の所有者）
function Get-InteractiveSid {
    $mySession = (Get-Process -Id $PID).SessionId;
    foreach ($p in @(Get-WmiObject -Class Win32_Process -Filter "Name = 'explorer.exe' AND SessionId = $mySession")) {
        $s = $p.GetOwnerSid();
        if ($s.ReturnValue -eq 0 -and $s.Sid) { return $s.Sid; }
    }
    return ([Security.Principal.WindowsIdentity]::GetCurrent()).User.Value;
}

# 設定ファイルの退避（初回のみ）
function Backup-Config {
    if (Test-Path -LiteralPath $ConfigBackup) { return; }
    if (-not (Test-Path -LiteralPath $ConfigPath)) {
        throw "Backup_Config.json が見つかりません: $ConfigPath（このスクリプトをツールと同じフォルダに置いてください）";
    }
    Copy-Item -LiteralPath $ConfigPath -Destination $ConfigBackup;
    Write-Info "設定ファイルを退避しました: $ConfigBackup";
}

# 退避した元の設定に正規表現の置換をかけて保存
function Set-ConfigEdit([string]$Pattern, [string]$Replacement, [string]$Desc) {
    Backup-Config;
    $text = [System.IO.File]::ReadAllText($ConfigBackup, [System.Text.Encoding]::UTF8);
    $regex = New-Object System.Text.RegularExpressions.Regex($Pattern, [System.Text.RegularExpressions.RegexOptions]::Multiline);
    if (-not $regex.IsMatch($text)) { throw "設定ファイルに書き換え対象が見つかりません（$Desc）。"; }
    $newText = $regex.Replace($text, $Replacement, 1);
    # 追加の置換（Set-ConfigEdit パターン 置換 説明 パターン2 置換2 の形で指定された場合。対象が無ければ無視）
    for ($i = 0; $i + 1 -lt $args.Count; $i += 2) {
        $extra = New-Object System.Text.RegularExpressions.Regex([string]$args[$i], [System.Text.RegularExpressions.RegexOptions]::Multiline);
        $newText = $extra.Replace($newText, [string]$args[$i + 1], 1);
    }
    if (Test-Path -LiteralPath $ConfigA1) { Remove-Item -LiteralPath $ConfigA1 -Force; }
    [System.IO.File]::WriteAllText($ConfigPath, $newText, $Utf8Bom);
    Write-Ok "設定を書き換えました: $Desc";
}

# SSD 上のバックアップデータ（Backup_Data）の場所
$BackupData    = Join-Path $ToolDir 'Backup_Data';
$BackupDataOff = Join-Path $ToolDir 'Backup_Data.testoff';

# 設定ファイルを元に戻す
function Restore-Config {
    if (Test-Path -LiteralPath $ConfigBackup) {
        Copy-Item -LiteralPath $ConfigBackup -Destination $ConfigPath -Force;
        Write-Ok "設定ファイルを元に戻しました。";
    } elseif (Test-Path -LiteralPath $ConfigA1) {
        Move-Item -LiteralPath $ConfigA1 -Destination $ConfigPath -Force;
        Write-Ok "設定ファイルを元の名前に戻しました。";
    }
    if (Test-Path -LiteralPath $ConfigA1) { Remove-Item -LiteralPath $ConfigA1 -Force; }
}

# deny.txt の拒否設定を解除
function Remove-DenyAce {
    if (Test-Path -LiteralPath $DenyFile) {
        $sid = Get-InteractiveSid;
        & icacls.exe $DenyFile /remove:d "*$sid" | Out-Null;
        Write-Ok "deny.txt のアクセス拒否を解除しました。";
    }
}

# テスト用フォルダとダミーファイルの作成
function Initialize-TestDir {
    if (-not (Test-Path -LiteralPath $TestDir)) { New-Item -ItemType Directory -Path $TestDir | Out-Null; }
    $sub = Join-Path $TestDir 'サブフォルダ';
    if (-not (Test-Path -LiteralPath $sub)) { New-Item -ItemType Directory -Path $sub | Out-Null; }
    for ($i = 1; $i -le 3; $i++) {
        [System.IO.File]::WriteAllText((Join-Path $TestDir "dummy_$i.txt"), "テスト用ダミーファイル $i", $Utf8Bom);
    }
    [System.IO.File]::WriteAllText((Join-Path $sub 'dummy_sub.txt'), "テスト用ダミーファイル（サブフォルダ）", $Utf8Bom);
}

function Invoke-Scenario([string]$Name) {
    switch ($Name) {
        'Prepare' {
            Initialize-TestDir;
            Backup-Config;
            Write-Ok "準備が完了しました: $TestDir にダミーファイルを作成しました。";
        }
        'A1' {
            Backup-Config;
            if (Test-Path -LiteralPath $ConfigPath) { Move-Item -LiteralPath $ConfigPath -Destination $ConfigA1 -Force; }
            Write-Ok "Backup_Config.json を一時的に退避しました（設定ファイルなしの状態）。";
        }
        'A2' { Set-ConfigEdit '\}\s*\z' '' 'JSON 末尾の } を削除（書式不正）'; }
        'A3' { Set-ConfigEdit '^\s*"RetryCount"\s*:.*\r?\n' '' 'RetryCount の行を削除（必須項目なし）'; }
        'A4' {
            if (-not (Test-Path -LiteralPath $A4Dir)) { New-Item -ItemType Directory -Path $A4Dir -Force | Out-Null; }
            $copied = @();
            foreach ($pat in @('01_Backup_OldPC.bat', 'Backup_Domain_Common*.ps1', '02_Restore_NewPC.bat', 'Restore_Domain_Common*.ps1', 'Backup_Config.json')) {
                foreach ($f in @(Get-ChildItem -Path (Join-Path $ToolDir $pat) -ErrorAction SilentlyContinue)) {
                    Copy-Item -LiteralPath $f.FullName -Destination $A4Dir -Force;
                    $copied += $f.Name;
                }
            }
            if ($copied.Count -eq 0) { throw "コピーするツールが見つかりません: $ToolDir"; }
            Write-Ok ("ツールを {0} にコピーしました: {1}" -f $A4Dir, ($copied -join ', '));
            Write-Warn "→ $A4Dir\01_Backup_OldPC.bat（復元のテストは 02_Restore_NewPC.bat）を実行してください。";
        }
        'A5' { Set-ConfigEdit '"Name":\s*"Documents"' '"Name": "Docs"' 'ProfileFolders の Documents を Docs に変更（リダイレクト検出）'; }
        'A6' { Set-ConfigEdit '"UsbReserveGB":\s*\d+' '"UsbReserveGB": 99999' 'UsbReserveGB / RestoreReserveGB を 99999 に変更（容量不足）' '"RestoreReserveGB":\s*\d+' '"RestoreReserveGB": 99999'; }
        'B1' {
            try {
                Start-Process -FilePath 'excel.exe' -ErrorAction Stop;
                Write-Ok "Excel を起動しました。起動したままバックアップを実行してください。";
            } catch {
                Write-Warn "Excel を自動で起動できませんでした。手動で Excel（または Word）を起動してください。";
            }
        }
        'B2' { Set-ConfigEdit '"LongPathWarnLength":\s*\d+' '"LongPathWarnLength": 50' 'LongPathWarnLength を 50 に変更（長いパス警告）'; }
        'C1' {
            Initialize-TestDir;
            [System.IO.File]::WriteAllText($LockFile, 'ロックテスト用ファイル', $Utf8Bom);
            $fs = [System.IO.File]::Open($LockFile, 'Open', 'ReadWrite', 'None');
            try {
                Write-Ok "lock.txt を排他ロックしました: $LockFile";
                Write-Warn "→ この画面は開いたまま、別の画面でバックアップを実行してください。";
                Write-Warn "→ バックアップが終わったら、この画面で Enter を押すとロックを解除します。";
                [void][System.Console]::ReadLine();
            } finally {
                $fs.Close();
                Write-Ok "lock.txt のロックを解除しました。";
            }
        }
        'C2' {
            Initialize-TestDir;
            if (Test-Path -LiteralPath $DenyFile) { Remove-DenyAce; }
            [System.IO.File]::WriteAllText($DenyFile, '権限拒否テスト用ファイル', $Utf8Bom);
            $sid = Get-InteractiveSid;
            & icacls.exe $DenyFile /deny "*${sid}:(R)" | Out-Null;
            if ($LASTEXITCODE -ne 0) { throw "icacls によるアクセス拒否の設定に失敗しました（終了コード $LASTEXITCODE）。"; }
            $denied = $false;
            try { [void][System.IO.File]::ReadAllText($DenyFile); } catch { $denied = $true; }
            if ($denied) {
                Write-Ok "deny.txt を読み取り拒否に設定しました（読み取りできないことを確認済み）: $DenyFile";
            } else {
                Write-Warn "deny.txt を読み取り拒否に設定しましたが、このアカウントでは読み取れてしまいました。";
            }
            Write-Warn "→ C2-1: 通常（管理者ではない）で実行 / C2-2: 管理者として実行。解除は Restore。";
        }
        'C3' {
            Set-ConfigEdit '^\s*"32"\s*:.*\r?\n' '' 'ErrorDefinitions から "32" を削除（未定義エラー表示）';
            try {
                Invoke-Scenario 'C1';
            } finally {
                Restore-Config;
            }
        }
        'R1' {
            # 復元時のロック（ERROR 32）。SSD 上のコピーを更新して差分を作り、復元先の C:\TestBK 側をロックする
            $ssdCopies = @(Get-ChildItem -Path (Join-Path $BackupData '*\CDrive_Custom\TestBK') -ErrorAction SilentlyContinue | Where-Object { $_.PSIsContainer });
            if ($ssdCopies.Count -eq 0) { throw "SSD上に TestBK のバックアップがありません。先に Prepare のあと 01_Backup_OldPC.bat で吸い出しを行ってください。"; }
            Initialize-TestDir;
            $target = Join-Path $TestDir 'dummy_1.txt';
            foreach ($d in $ssdCopies) {
                [System.IO.File]::WriteAllText((Join-Path $d.FullName 'dummy_1.txt'), ("復元ロックテスト " + (Get-Date -Format 'yyyyMMddHHmmss')), $Utf8Bom);
            }
            $fs = [System.IO.File]::Open($target, 'Open', 'ReadWrite', 'None');
            try {
                Write-Ok "SSD上の dummy_1.txt を更新し、復元先の $target を排他ロックしました。";
                Write-Warn "→ この画面は開いたまま、別の画面で 02_Restore_NewPC.bat を実行してください（削除確認は N）。";
                Write-Warn "→ 復元が終わったら、この画面で Enter を押すとロックを解除します。";
                [void][System.Console]::ReadLine();
            } finally {
                $fs.Close();
                Write-Ok "$target のロックを解除しました。";
            }
        }
        'R2' {
            # 復元時にバックアップデータが無い状態（Backup_Data を一時的に別名にする）
            if (-not (Test-Path -LiteralPath $BackupData)) { throw "SSD上に Backup_Data フォルダがありません: $BackupData"; }
            if (Test-Path -LiteralPath $BackupDataOff) { throw "既に退避済みです: $BackupDataOff（先に Restore を実行してください）"; }
            Rename-Item -LiteralPath $BackupData -NewName (Split-Path -Leaf $BackupDataOff);
            Write-Ok "Backup_Data を一時的に Backup_Data.testoff に名前変更しました（バックアップなしの状態）。";
            Write-Warn "→ 02_Restore_NewPC.bat を実行してください。終わったら必ず Restore で元に戻してください。";
        }
        'Restore' {
            Restore-Config;
            Remove-DenyAce;
            if (Test-Path -LiteralPath $BackupDataOff) {
                if (Test-Path -LiteralPath $BackupData) {
                    Write-Warn "Backup_Data と Backup_Data.testoff の両方があります。内容を確認して手動で整理してください。";
                } else {
                    Rename-Item -LiteralPath $BackupDataOff -NewName (Split-Path -Leaf $BackupData);
                    Write-Ok "Backup_Data の名前を元に戻しました。";
                }
            }
            if (Test-Path -LiteralPath $A4Dir) {
                Remove-Item -LiteralPath $A4Dir -Recurse -Force;
                Write-Ok "$A4Dir を削除しました。";
                # A4 で新規作成した C:\Temp が空なら削除（既存の C:\Temp に中身があれば残す）
                $tempParent = Split-Path -Parent $A4Dir;
                if ((Test-Path -LiteralPath $tempParent) -and @(Get-ChildItem -LiteralPath $tempParent -Force).Count -eq 0) {
                    Remove-Item -LiteralPath $tempParent -Force;
                }
            }
            Write-Ok "テスト前の状態に戻しました（テスト用ファイルは残しています）。";
        }
        'Cleanup' {
            Invoke-Scenario 'Restore';
            if (Test-Path -LiteralPath $ConfigBackup) {
                Remove-Item -LiteralPath $ConfigBackup -Force;
                Write-Ok "設定ファイルの退避コピーを削除しました。";
            }
            # C:\TestBK 内のテスト用ファイル
            $made = @('dummy_1.txt', 'dummy_2.txt', 'dummy_3.txt', 'lock.txt', 'deny.txt') | ForEach-Object { Join-Path $TestDir $_ };
            foreach ($m in $made) { if (Test-Path -LiteralPath $m) { Remove-Item -LiteralPath $m -Force; } }
            $sub = Join-Path $TestDir 'サブフォルダ';
            if (Test-Path -LiteralPath $sub) { Remove-Item -LiteralPath $sub -Recurse -Force; }
            Write-Ok "$TestDir 内のテスト用ファイルを削除しました。";
            if ((Test-Path -LiteralPath $TestDir) -and (Read-Host "$TestDir フォルダ自体も削除しますか？ [Y/N]") -match '^[yY]$') {
                Remove-Item -LiteralPath $TestDir -Recurse -Force;
                Write-Ok "$TestDir を削除しました。";
            }
            # SSD 上にコピーされたテスト用データ（Backup_Data\<ユーザー>\CDrive_Custom\TestBK のみ）
            $copiedDirs = @(Get-ChildItem -Path (Join-Path $ToolDir 'Backup_Data\*\CDrive_Custom\TestBK') -ErrorAction SilentlyContinue | Where-Object { $_.PSIsContainer });
            if ($copiedDirs.Count -gt 0) {
                Write-Warn "SSD上のテスト用コピー:";
                foreach ($d in $copiedDirs) { Write-Warn "  $($d.FullName)"; }
                if ((Read-Host "上記を削除しますか？ [Y/N]") -match '^[yY]$') {
                    foreach ($d in $copiedDirs) { Remove-Item -LiteralPath $d.FullName -Recurse -Force; }
                    Write-Ok "SSD上のテスト用コピーを削除しました。";
                }
            }
            Write-Ok "後片付けが完了しました。";
        }
    }
}

# -------------------------------------------------------------
# メニュー表示（引数なしの場合）
# -------------------------------------------------------------
if (-not $Scenario) {
    Write-Host "===================================================" -ForegroundColor Cyan;
    Write-Host " バックアップツール エラー動作テスト（仕込み・後片付け）" -ForegroundColor Cyan;
    Write-Host " ツールのフォルダ: $ToolDir" -ForegroundColor Yellow;
    Write-Host "===================================================" -ForegroundColor Cyan;
    Write-Host " Prepare : テスト用ダミーファイル作成・設定ファイル退避";
    Write-Host " A1 : 設定ファイルなし        A2 : 設定ファイルの書式不正";
    Write-Host " A3 : 必須項目なし            A4 : Cドライブから実行（ツールをC:\Tempへコピー）";
    Write-Host " A5 : リダイレクト検出        A6 : 空き容量不足";
    Write-Host " B1 : Excel 起動中            B2 : 長いパスの警告";
    Write-Host " C1 : ファイルロック（ERROR 32）  C2 : アクセス拒否（ERROR 5）";
    Write-Host " C3 : 未定義エラーの表示（C1 ＋ 設定から 32 を削除）";
    Write-Host " R1 : 復元時のファイルロック（ERROR 32）  R2 : 復元時のバックアップなし";
    Write-Host " Restore : テスト前の状態に戻す   Cleanup : 戻したうえでテスト用ファイルを削除";
    # 入力値は別の変数で受ける（ValidateSet 付きの $Scenario に不正な値を代入すると例外になるため）
    $choice = (Read-Host "実行する項目を入力してください").Trim();
} else {
    $choice = $Scenario;
}

$valid = @('Prepare', 'A1', 'A2', 'A3', 'A4', 'A5', 'A6', 'B1', 'B2', 'C1', 'C2', 'C3', 'R1', 'R2', 'Restore', 'Cleanup');
$matched = @($valid | Where-Object { $_ -ieq $choice });
if ($matched.Count -eq 0) {
    Write-Err "不明な項目です: $choice";
    exit 1;
}

try {
    Invoke-Scenario $matched[0];
    exit 0;
} catch {
    Write-Err "【エラー】$($_.Exception.Message)";
    exit 1;
}
