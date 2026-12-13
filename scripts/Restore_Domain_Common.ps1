# =============================================================
#  [New PC] PCデータ復元スクリプト（改修版 v2）
#
#  ・設定値は同じフォルダの Backup_Config.json（吸い出しと共通）から読み込む
#  ・Windows PowerShell 2.0 以降で動作するよう記述している
#  ・SSD上のフォルダ構成（Backup_Data\<ユーザー>\Profile\... / CDrive_Custom\...）は吸い出しスクリプトと共通
#  ・共通関数は吸い出しスクリプト（Backup_Domain_Common.ps1）と同じ内容。片方を直したらもう片方も同じに直す
#
#  終了コード: 0 = 正常完了 / 1 = 事前チェックで中断 / 2 = エラーありで完了
#
#  ※このファイルは原則として変更しない。設定値の変更は Backup_Config.json で行う
#    （変更手順はメンテナンスマニュアルを参照）
# =============================================================

# ツールのバージョン（吸い出しスクリプトと同じ値にする）
$ScriptVersion = 'v3.1';

# コンソール出力を日本語Windows標準（CP932/Shift-JIS）に設定して文字脱落を防止
[Console]::OutputEncoding = [System.Text.Encoding]::GetEncoding(932);

# =============================================================
#  共通関数
# =============================================================

# 空文字・空白・$null の判定（PS2 の .NET 2.0 には IsNullOrWhiteSpace が無いため自前で実装）
function Test-Blank([string]$Value) {
    return ($Value.Trim().Length -eq 0);
}

# メッセージを表示し、Enter 待ちのあと指定コードで終了
function Exit-WithPause([int]$Code, [string[]]$Messages) {
    foreach ($m in $Messages) { Write-Host $m -ForegroundColor Red; }
    Write-Host "`nEnterキーを押して終了してください。" -ForegroundColor Red;
    [void][System.Console]::ReadLine();
    exit $Code;
}

# JSON から読み込んだオブジェクトを Hashtable / 配列 / 値 に正規化
# （PS3以降の ConvertFrom-Json と PS2 の JavaScriptSerializer の差を吸収）
function ConvertTo-PlainObject($Node) {
    if ($null -eq $Node) { return $null; }
    if ($Node -is [string]) { return $Node; }
    if ($Node -is [System.Collections.IDictionary]) {
        $h = @{};
        foreach ($k in $Node.Keys) { $h[[string]$k] = ConvertTo-PlainObject $Node[$k]; }
        return $h;
    }
    if ($Node.GetType().FullName -eq 'System.Management.Automation.PSCustomObject') {
        $h = @{};
        foreach ($p in $Node.PSObject.Properties) { $h[$p.Name] = ConvertTo-PlainObject $p.Value; }
        return $h;
    }
    if ($Node -is [System.Collections.IEnumerable]) {
        $list = @();
        foreach ($item in $Node) { $list += ,(ConvertTo-PlainObject $item); }
        return ,$list;
    }
    return $Node;
}

# 設定ファイル（UTF-8 JSON）の読み込み
function Read-BackupConfig([string]$Path) {
    $text = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8);
    if (Get-Command ConvertFrom-Json -ErrorAction SilentlyContinue) {
        $raw = ConvertFrom-Json -InputObject $text;
    } else {
        # PowerShell 2.0 向け（.NET 3.5 の System.Web.Extensions を使用）
        [void][System.Reflection.Assembly]::LoadWithPartialName('System.Web.Extensions');
        $serializer = New-Object System.Web.Script.Serialization.JavaScriptSerializer;
        $raw = $serializer.DeserializeObject($text);
    }
    return (ConvertTo-PlainObject $raw);
}

# サインイン中ユーザー（ユーザー名・ドメイン・SID）を、自プロセスと同じセッションの explorer.exe から特定
function Get-InteractiveUser {
    $mySession = (Get-Process -Id $PID).SessionId;
    $procs = @(Get-WmiObject -Class Win32_Process -Filter "Name = 'explorer.exe' AND SessionId = $mySession" -ErrorAction SilentlyContinue);
    foreach ($p in $procs) {
        try {
            $owner = $p.GetOwner();
            $ownerSid = $p.GetOwnerSid();
        } catch {
            continue;
        }
        if ($owner.ReturnValue -ne 0 -or (Test-Blank $owner.User)) { continue; }
        if ($ownerSid.ReturnValue -ne 0 -or (Test-Blank $ownerSid.Sid)) { continue; }
        return (New-Object PSObject -Property @{ User = $owner.User.Trim(); Domain = $owner.Domain; Sid = $ownerSid.Sid });
    }
    return $null;
}

# 対象フォルダが標準位置（<プロファイル>\<Name>）以外に設定されていないか確認
# 戻り値: 標準外のフォルダ一覧（配列）。レジストリを読めない場合は $null
function Get-RedirectedFolders([string]$Sid, [string]$ProfilePath, $Folders) {
    $key = $null;
    try {
        $key = [Microsoft.Win32.Registry]::Users.OpenSubKey("$Sid\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders");
    } catch {
        $key = $null;
    }
    if ($key -eq $null) { return $null; }

    $result = @();
    try {
        foreach ($f in $Folders) {
            $valueName = [string]$f['ShellFolderValue'];
            if (Test-Blank $valueName) { continue; }
            # %USERPROFILE% を実行ユーザー（管理者）側で展開させないため、未展開のまま取得して置換
            $raw = $key.GetValue($valueName, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames);
            if (Test-Blank ([string]$raw)) { continue; }
            $actual = ([string]$raw) -ireplace '%USERPROFILE%', ($ProfilePath -replace '\$', '$$$$');
            $expected = Join-Path -Path $ProfilePath -ChildPath $f['Name'];
            if ($actual.TrimEnd('\') -ne $expected.TrimEnd('\')) {
                $result += ("{0} → {1}" -f $f['Name'], $actual);
            }
        }
    } finally {
        $key.Close();
    }
    return ,$result;
}

# 自セッションで起動中の「ロックの原因になりやすいアプリ」を取得
function Get-BlockingProcesses($Definitions, [int]$SessionId) {
    $found = @();
    foreach ($d in $Definitions) {
        $running = @(Get-Process -Name $d['ProcessName'] -ErrorAction SilentlyContinue | Where-Object { $_.SessionId -eq $SessionId });
        if ($running.Count -gt 0) { $found += [string]$d['DisplayName']; }
    }
    return ,$found;
}

# サイズの表示用文字列
function Format-Size([int64]$Bytes) {
    if ($Bytes -ge 1GB) { return ('{0:N2} GB' -f ($Bytes / 1GB)); }
    return ('{0:N1} MB' -f ($Bytes / 1MB));
}

# 経過時間の表示用文字列（hh:mm:ss）
function Format-Elapsed([TimeSpan]$Span) {
    return ('{0:00}:{1:00}:{2:00}' -f [math]::Floor($Span.TotalHours), $Span.Minutes, $Span.Seconds);
}

# コマンドライン引数の引用（空白を含む場合は "" で囲み、末尾の \ は二重化して \" 扱いを防ぐ）
function Format-Argument([string]$Arg) {
    if ($Arg.Length -eq 0 -or $Arg -match '[\s"]') {
        return ('"' + ($Arg -replace '(\\+)$', '$1$1') + '"');
    }
    return $Arg;
}

# robocopy /L によるコピー予定の走査（実際のコピー先を指定するため、再実行時は差分のみが対象になる）
# ファイルごとのサイズから、クラスタ単位の実消費量・長いパス・FAT32上限超過ファイルも同時に集計する
function Get-RoboEstimate([string]$Source, [string]$Dest, [string[]]$SelectArgs, [int64]$ClusterSize, [int]$LongPathLimit, [bool]$CheckFat32) {
    $scanLog = Join-Path -Path $env:TEMP -ChildPath ("robo_scan_{0}.log" -f [guid]::NewGuid().ToString('N'));
    # /XX: コピー先にだけ存在するファイル（*EXTRA）を一覧に含めない
    $scanArgs = @($Source, $Dest, '/L') + $SelectArgs + @('/XX', '/R:0', '/W:0', '/BYTES', '/FP', '/NC', '/NDL', '/NJH', '/NJS', "/UNILOG:$scanLog");
    & robocopy.exe @scanArgs | Out-Null;
    $rc = $LASTEXITCODE;

    $files = [int64]0; $bytes = [int64]0; $alloc = [int64]0;
    $longPaths = @(); $largeFiles = @(); $errorCount = 0;

    if (Test-Path -LiteralPath $scanLog) {
        $reader = New-Object System.IO.StreamReader($scanLog, [System.Text.Encoding]::Unicode, $true);
        try {
            while (($line = $reader.ReadLine()) -ne $null) {
                # ファイル行: "<TAB>  <TAB><TAB>   <サイズ><TAB><フルパス>"
                if ($line -match '^\s*(\d+)\t(.+)$') {
                    $size = [int64]$matches[1];
                    $path = $matches[2];
                    $files++;
                    $bytes += $size;
                    if ($size -gt 0 -and $ClusterSize -gt 0) {
                        $alloc += [int64]([math]::Ceiling($size / $ClusterSize)) * $ClusterSize;
                    }
                    if ($path.StartsWith($Source, [System.StringComparison]::OrdinalIgnoreCase)) {
                        $destPath = $Dest + $path.Substring($Source.Length);
                    } else {
                        $destPath = $path;
                    }
                    if ($destPath.Length -gt $LongPathLimit) { $longPaths += ("{0}`t{1}" -f $destPath.Length, $path); }
                    if ($CheckFat32 -and $size -gt 4294967295) { $largeFiles += ("{0}`t{1}" -f (Format-Size $size), $path); }
                } elseif ($line -match '(ERROR|エラー)\s+\d+\s*\(0x[0-9a-fA-F]+\)') {
                    $errorCount++;
                }
            }
        } finally {
            $reader.Close();
            Remove-Item -LiteralPath $scanLog -Force -ErrorAction SilentlyContinue;
        }
    }

    return (New-Object PSObject -Property @{
        ExitCode   = $rc;
        Files      = $files;
        Bytes      = $bytes;
        AllocBytes = $alloc;
        LongPaths  = $longPaths;
        LargeFiles = $largeFiles;
        ScanErrors = $errorCount;
    });
}

# robocopy を実行し、終了まで経過時間を1秒ごとに表示する。戻り値は robocopy の終了コード
# ・標準出力は一時ファイルへ退避（進捗表示の行が崩れないようにするため）
# ・同じコンソールで実行するため、ウィンドウを閉じれば robocopy も終了する
function Invoke-RoboCopyWithProgress([string]$Source, [string]$Dest, [string[]]$RoboArgs, [string]$Label) {
    $allArgs = @($Source, $Dest) + $RoboArgs;
    $argLine = (($allArgs | ForEach-Object { Format-Argument $_ }) -join ' ');
    $outFile = Join-Path -Path $env:TEMP -ChildPath ("robo_out_{0}.txt" -f [guid]::NewGuid().ToString('N'));
    $errFile = Join-Path -Path $env:TEMP -ChildPath ("robo_err_{0}.txt" -f [guid]::NewGuid().ToString('N'));
    $prefix = "  ・処理中: $Label ...";
    $sw = [System.Diagnostics.Stopwatch]::StartNew();
    $rc = 16;
    try {
        $proc = Start-Process -FilePath 'robocopy.exe' -ArgumentList $argLine -NoNewWindow -PassThru -RedirectStandardOutput $outFile -RedirectStandardError $errFile;
        $null = $proc.Handle;   # ExitCode を確実に取得するためハンドルを保持
        Write-Host ("`r{0} 経過 {1}" -f $prefix, (Format-Elapsed $sw.Elapsed)) -NoNewline -ForegroundColor Yellow;
        while (-not $proc.WaitForExit(1000)) {
            Write-Host ("`r{0} 経過 {1}" -f $prefix, (Format-Elapsed $sw.Elapsed)) -NoNewline -ForegroundColor Yellow;
        }
        $proc.WaitForExit();
        $rc = $proc.ExitCode;
    } catch {
        Write-Host ("`r{0} 起動失敗: {1}" -f $prefix, $_.Exception.Message) -NoNewline -ForegroundColor Red;
        $rc = 16;
    } finally {
        $sw.Stop();
        Remove-Item -LiteralPath $outFile, $errFile -Force -ErrorAction SilentlyContinue;
    }
    return (New-Object PSObject -Property @{ ExitCode = $rc; Elapsed = $sw.Elapsed; Prefix = $prefix });
}

# robocopy 終了コード（ビットマスク）を表示用の状態に変換
function Get-RoboState([int]$Code) {
    if ($Code -band 16) { return @('致命的エラー（未コピー）', 'Red'); }
    if ($Code -band 8)  { return @('一部失敗', 'Red'); }
    if ($Code -band 4)  { return @('完了（不一致あり）', 'Yellow'); }
    return @('完了', 'Green');
}

# =============================================================
#  メイン処理
# =============================================================

# 実行中のSSD（ツール配置場所）のパスを取得（PS2 では $PSScriptRoot が使えないため代替）
$UsbBaseDir = $PSScriptRoot;
if (Test-Blank $UsbBaseDir) { $UsbBaseDir = Split-Path -Parent $MyInvocation.MyCommand.Definition; }

# -------------------------------------------------------------
# コンソールの簡易編集モード（QuickEdit）を無効化
# （ウィンドウをクリックすると処理が一時停止し「固まった」ように見えるのを防ぐ）
# -------------------------------------------------------------
try {
    if (-not ('BackupTool.NativeConsole' -as [type])) {
        Add-Type -Namespace BackupTool -Name NativeConsole -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern IntPtr GetStdHandle(int nStdHandle);
[DllImport("kernel32.dll")] public static extern bool GetConsoleMode(IntPtr hConsoleHandle, out uint lpMode);
[DllImport("kernel32.dll")] public static extern bool SetConsoleMode(IntPtr hConsoleHandle, uint dwMode);
[DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint esFlags);
'@ -ErrorAction Stop;
    }
    $NativeReady = $true;
} catch {
    $NativeReady = $false;
}
if ($NativeReady) {
    $hIn = [BackupTool.NativeConsole]::GetStdHandle(-10);
    [uint32]$mode = 0;
    if ([BackupTool.NativeConsole]::GetConsoleMode($hIn, [ref]$mode)) {
        [void][BackupTool.NativeConsole]::SetConsoleMode($hIn, [uint32](($mode -band (-bnot 0x40)) -bor 0x80));
    }
}

# -------------------------------------------------------------
# 設定ファイルの読み込み（吸い出しと共通の Backup_Config.json）
# -------------------------------------------------------------
$ConfigPath = Join-Path -Path $UsbBaseDir -ChildPath 'Backup_Config.json';
if (-not (Test-Path -LiteralPath $ConfigPath)) {
    Exit-WithPause 1 @("【エラー】設定ファイルが見つかりません: $ConfigPath");
}
try {
    $Config = Read-BackupConfig $ConfigPath;
} catch {
    Exit-WithPause 1 @("【エラー】設定ファイルを読み込めません: $ConfigPath", "  $($_.Exception.Message)");
}
$requiredKeys = @('ProfileFolders', 'RetryCount', 'RetryWaitSeconds', 'LogRetentionDays', 'LongPathWarnLength', 'BlockingProcesses', 'ErrorDefinitions');
$missingKeys = @($requiredKeys | Where-Object { -not $Config.ContainsKey($_) });
if ($missingKeys.Count -gt 0) {
    Exit-WithPause 1 @("【エラー】設定ファイルに必要な項目がありません: $($missingKeys -join ', ')");
}
$ProfileFolders = @($Config['ProfileFolders']);
$BlockingDefs   = @($Config['BlockingProcesses']);
$ErrorDefs      = $Config['ErrorDefinitions'];
# 任意項目（設定ファイルに無い場合は既定値）
$MtCount = 8;
if ($Config.ContainsKey('MultiThreadCount')) { $MtCount = [int]$Config['MultiThreadCount']; }
if ($MtCount -lt 1 -or $MtCount -gt 128) {
    Exit-WithPause 1 @("【エラー】設定ファイルの MultiThreadCount は 1〜128 の数値にしてください（現在: $MtCount）。");
}
$BeepOnError = $false;
if ($Config.ContainsKey('BeepOnError')) { $BeepOnError = [bool]$Config['BeepOnError']; }
$RestoreReserveGB = 2;
if ($Config.ContainsKey('RestoreReserveGB')) { $RestoreReserveGB = [int64]$Config['RestoreReserveGB']; }

# robocopy の存在確認
if (-not (Get-Command robocopy.exe -ErrorAction SilentlyContinue)) {
    Exit-WithPause 1 @("【エラー】robocopy.exe が見つかりません。このPCでは実行できません。");
}

# -------------------------------------------------------------
# 展開先ユーザーとプロファイルの特定（SIDで一意に特定。特定できなければ中断）
# -------------------------------------------------------------
$MySessionId = (Get-Process -Id $PID).SessionId;
$UserInfo = Get-InteractiveUser;
if ($null -eq $UserInfo) {
    Exit-WithPause 1 @("【エラー】サインイン中のユーザーを特定できません（explorer.exe が見つかりません）。", "PCを使う本人のアカウントでサインインした状態で再実行してください。");
}
$CurrentUserName = $UserInfo.User;
$UserSid = $UserInfo.Sid;

$UserProfilePath = $null;
try {
    $UserProfilePath = (Get-ItemProperty -LiteralPath "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$UserSid" -ErrorAction Stop).ProfileImagePath;
} catch {
    $UserProfilePath = $null;
}
if ((Test-Blank $UserProfilePath) -or -not (Test-Path -LiteralPath $UserProfilePath)) {
    Exit-WithPause 1 @("【エラー】ユーザー $CurrentUserName のプロファイルフォルダが見つかりません。", "  SID: $UserSid", "  パス: $UserProfilePath");
}

# -------------------------------------------------------------
# 新PC側のフォルダリダイレクトの検出（標準位置以外なら中断）
# -------------------------------------------------------------
$Redirected = Get-RedirectedFolders $UserSid $UserProfilePath $ProfileFolders;
$RedirectCheckSkipped = ($null -eq $Redirected);
if (-not $RedirectCheckSkipped -and $Redirected.Count -gt 0) {
    $msgs = @("【中断】新PCのフォルダが標準以外の場所に設定されています（フォルダリダイレクト等の可能性）");
    foreach ($r in $Redirected) { $msgs += "  $r"; }
    $msgs += "このまま復元すると意図しない場所にデータが戻るため、管理者に確認してください。";
    Exit-WithPause 1 $msgs;
}

# -------------------------------------------------------------
# 実行場所（SSD）の確認
# -------------------------------------------------------------
$UsbRoot = [System.IO.Path]::GetPathRoot($UsbBaseDir);
if ($UsbRoot -notmatch '^[A-Za-z]:\\$') {
    Exit-WithPause 1 @("【エラー】ドライブ文字のある外付けSSD等から実行してください（現在: $UsbBaseDir）。");
}
$UsbDrive = $UsbRoot.Substring(0, 2).ToUpper();
if ($UsbDrive -eq $env:SystemDrive.ToUpper()) {
    Exit-WithPause 1 @("【エラー】システムドライブ（$UsbDrive）上から実行されています。", "外付けSSD上の 03_Restore_NewPC.bat から実行してください。");
}
$UsbDisk = Get-WmiObject -Class Win32_LogicalDisk -Filter "DeviceID = '$UsbDrive'";
$UsbFileSystem = [string]$UsbDisk.FileSystem;

# 復元先（Cドライブ）の空き容量とクラスタサイズ
$SysDrive = $env:SystemDrive.ToUpper();
$CDisk = Get-WmiObject -Class Win32_LogicalDisk -Filter "DeviceID = '$SysDrive'";
$CFreeBytes = [int64]$CDisk.FreeSpace;
$CVolume = Get-WmiObject -Class Win32_Volume -Filter "DriveLetter = '$SysDrive'" -ErrorAction SilentlyContinue;
$ClusterSize = [int64]4096;
if ($CVolume -and $CVolume.BlockSize) { $ClusterSize = [int64]$CVolume.BlockSize; }

# -------------------------------------------------------------
# 復元元（SSD内のバックアップデータ）の特定
# ユーザー名が一致するフォルダが無く、バックアップが1つだけなら自動でそれを使う（従来どおり）
# -------------------------------------------------------------
$BackupBase = Join-Path -Path $UsbBaseDir -ChildPath "Backup_Data";
$BackupSourceDir = Join-Path -Path $BackupBase -ChildPath $CurrentUserName;
$AutoSelected = $false;
if (-not (Test-Path -LiteralPath $BackupSourceDir)) {
    $availableUsers = @(Get-ChildItem -LiteralPath $BackupBase -ErrorAction SilentlyContinue | Where-Object { $_.PSIsContainer });
    if ($availableUsers.Count -eq 1) {
        $BackupSourceDir = $availableUsers[0].FullName;
        $AutoSelected = $true;
    } elseif ($availableUsers.Count -eq 0) {
        Exit-WithPause 1 @("【エラー】バックアップデータが見つかりません: $BackupBase", "旧PCで吸い出し（01_Backup_OldPC.bat）が完了しているか確認してください。");
    } else {
        $msgs = @("【エラー】ユーザー $CurrentUserName のバックアップデータが見つかりません: $BackupSourceDir", "SSD内に複数のバックアップがあるため、自動では選べません:");
        foreach ($u in $availableUsers) { $msgs += "  ・$($u.Name)"; }
        $msgs += "復元するユーザー以外のバックアップを別の場所へ移してから再実行してください。";
        Exit-WithPause 1 $msgs;
    }
}

# ログ保存先の設定
$LogDir = Join-Path -Path $UsbBaseDir -ChildPath "Logs";
if (-not (Test-Path -LiteralPath $LogDir)) {
    New-Item -ItemType Directory -Path $LogDir -Force | Out-Null;
}

# -------------------------------------------------------------
# ログファイルの自動ローテーション（保持期間を超えたログ・結果ファイルを削除）
# -------------------------------------------------------------
$cutoffDate = (Get-Date).AddDays(-[int]$Config['LogRetentionDays']);
Get-ChildItem -LiteralPath $LogDir -ErrorAction SilentlyContinue | Where-Object {
    (-not $_.PSIsContainer) -and (@('.log', '.csv', '.txt') -contains $_.Extension.ToLower()) -and ($_.LastWriteTime -lt $cutoffDate)
} | Remove-Item -Force -ErrorAction SilentlyContinue;

$SafeUserName = $CurrentUserName -replace '[\\/:*?"<>|]', '_';
$Timestamp = Get-Date -Format "yyyyMMdd_HHmmss";
$LogBaseName = "Restore_" + $SafeUserName + "_" + $Timestamp;
$LogFile = Join-Path -Path $LogDir -ChildPath ($LogBaseName + ".log");
$ResultCsv = Join-Path -Path $LogDir -ChildPath ($LogBaseName + "_result.csv");
$LongPathFile = Join-Path -Path $LogDir -ChildPath ($LogBaseName + "_longpath.txt");

$IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator);

Write-Host "===================================================" -ForegroundColor Cyan;
Write-Host " [New PC] PCデータ復元処理を開始します（ツール $ScriptVersion）" -ForegroundColor Cyan;
Write-Host " 復元元データ    : $BackupSourceDir" -ForegroundColor Yellow;
Write-Host " 展開先ユーザー  : $($UserInfo.Domain)\$CurrentUserName" -ForegroundColor Yellow;
Write-Host " 展開先パス      : $UserProfilePath" -ForegroundColor Yellow;
Write-Host " ログ保存先      : $LogFile" -ForegroundColor Yellow;
if ($IsAdmin) {
    Write-Host " 実行権限        : 管理者（バックアップモード有効）" -ForegroundColor Yellow;
} else {
    Write-Host " 実行権限        : 一般（アクセス拒否 ERROR 5 が出る場合は『管理者として実行』してください）" -ForegroundColor Magenta;
}
Write-Host "===================================================" -ForegroundColor Cyan;
if ($AutoSelected) {
    Write-Host "※ユーザー名が一致するバックアップが無いため、SSD内の唯一のバックアップを使用します: $(Split-Path -Leaf $BackupSourceDir)" -ForegroundColor Magenta;
}
if ($RedirectCheckSkipped) {
    Write-Host "※フォルダリダイレクトの確認ができませんでした（ユーザーのレジストリを読めません）。" -ForegroundColor Magenta;
}

# -------------------------------------------------------------
# 起動中アプリの確認（ロックによる ERROR 32 の予防）
# -------------------------------------------------------------
while ($true) {
    $blocking = Get-BlockingProcesses $BlockingDefs $MySessionId;
    if ($blocking.Count -eq 0) { break; }
    Write-Host "`n【確認】次のアプリが起動しています。ファイルを復元できない原因になります。" -ForegroundColor Magenta;
    foreach ($b in $blocking) { Write-Host "  ・$b" -ForegroundColor Yellow; }
    Write-Host "アプリを保存して終了してから Enter を押してください。" -ForegroundColor White;
    Write-Host "（バックグラウンドで残り終了できない場合は S を入力して Enter で続行）" -ForegroundColor Gray;
    $answer = Read-Host;
    if ($answer -match '^\s*[sS]\s*$') {
        Write-Host "※起動中のアプリがある状態で続行します。" -ForegroundColor Magenta;
        break;
    }
}

# -------------------------------------------------------------
# robocopy オプションの組み立て
# -------------------------------------------------------------
$SelectArgs = @('/E', '/XJ');
if ($IsAdmin) { $SelectArgs += '/B'; }
if ($UsbFileSystem -ne 'NTFS') { $SelectArgs += '/FFT'; }   # SSD が FAT32/exFAT の場合、時刻精度差で再実行時に全件再コピーされるのを防ぐ
$CopyArgs = @("/R:$([int]$Config['RetryCount'])", "/W:$([int]$Config['RetryWaitSeconds'])", '/NP', '/DCOPY:T', "/MT:$MtCount");

# -------------------------------------------------------------
# 復元対象の一覧作成（SSD内の Profile\* と CDrive_Custom\* をすべて復元する。従来どおり）
# -------------------------------------------------------------
$Targets = @();
$ProfileSource = Join-Path -Path $BackupSourceDir -ChildPath "Profile";
if (Test-Path -LiteralPath $ProfileSource) {
    foreach ($d in @(Get-ChildItem -LiteralPath $ProfileSource -ErrorAction SilentlyContinue | Where-Object { $_.PSIsContainer })) {
        $Targets += New-Object PSObject -Property @{
            Kind = 'Profile'; Label = $d.Name; Source = $d.FullName; Dest = (Join-Path -Path $UserProfilePath -ChildPath $d.Name);
            PlannedFiles = [int64]0; PlannedBytes = [int64]0; ExitCode = -1; State = '未実行'; Elapsed = '';
        };
    }
}
$CustomCSource = Join-Path -Path $BackupSourceDir -ChildPath "CDrive_Custom";
if (Test-Path -LiteralPath $CustomCSource) {
    foreach ($d in @(Get-ChildItem -LiteralPath $CustomCSource -ErrorAction SilentlyContinue | Where-Object { $_.PSIsContainer })) {
        $Targets += New-Object PSObject -Property @{
            Kind = 'CDrive'; Label = $d.Name; Source = $d.FullName; Dest = (Join-Path -Path ($SysDrive + '\') -ChildPath $d.Name);
            PlannedFiles = [int64]0; PlannedBytes = [int64]0; ExitCode = -1; State = '未実行'; Elapsed = '';
        };
    }
}
if ($Targets.Count -eq 0) {
    Exit-WithPause 1 @("【エラー】復元するデータがありません（Profile / CDrive_Custom フォルダが空です）。", "  復元元: $BackupSourceDir");
}

# -------------------------------------------------------------
# ① 復元予定データの走査と新PC Cドライブの空き容量チェック（robocopy /L）
# -------------------------------------------------------------
Write-Host "`n>>> [準備] 復元対象を走査中（復元済みの分は除外して計算）..." -ForegroundColor Cyan;

$totalFiles = [int64]0; $totalBytes = [int64]0; $totalAlloc = [int64]0;
$allLongPaths = @(); $totalScanErrors = 0;
foreach ($t in $Targets) {
    Write-Host ("  ・走査中: {0} ..." -f $t.Label) -NoNewline -ForegroundColor Yellow;
    $est = Get-RoboEstimate $t.Source $t.Dest $SelectArgs $ClusterSize ([int]$Config['LongPathWarnLength']) $false;
    $t.PlannedFiles = $est.Files;
    $t.PlannedBytes = $est.Bytes;
    $totalFiles += $est.Files;
    $totalBytes += $est.Bytes;
    $totalAlloc += $est.AllocBytes;
    $allLongPaths += $est.LongPaths;
    $totalScanErrors += $est.ScanErrors;
    if ($est.ExitCode -band 16) {
        Write-Host " [走査失敗]" -ForegroundColor Red;
    } else {
        Write-Host (" {0:N0} ファイル / {1}" -f $est.Files, (Format-Size $est.Bytes)) -ForegroundColor Green;
    }
}

$requiredBytes = $totalAlloc + ($RestoreReserveGB * 1GB);
Write-Host (" 復元予定合計          : {0:N0} ファイル / 約 {1}（Cドライブ上の実消費 約 {2}）" -f $totalFiles, (Format-Size $totalBytes), (Format-Size $totalAlloc)) -ForegroundColor Green;
Write-Host (" 新PC Cドライブ空き容量: 約 {0}" -f (Format-Size $CFreeBytes)) -ForegroundColor Green;

if ($requiredBytes -gt $CFreeBytes) {
    Exit-WithPause 1 @(
        "`n【エラー】新PCのCドライブの空き容量が不足しています！",
        ("必要容量: 約 {0}（余裕 {1} GB を含む） / 空き容量: 約 {2}" -f (Format-Size $requiredBytes), $RestoreReserveGB, (Format-Size $CFreeBytes)),
        "復元処理を中断します。"
    );
}
if ($totalFiles -eq 0) {
    Write-Host " ※新しく復元するファイルはありません（復元済み）。" -ForegroundColor Gray;
}
if ($totalScanErrors -gt 0) {
    Write-Host (" ※走査時にアクセスできない項目が {0} 件ありました（復元時もエラーになる可能性があります）。" -f $totalScanErrors) -ForegroundColor Magenta;
}
if ($allLongPaths.Count -gt 0) {
    $lpLines = @("# 復元先パスが $($Config['LongPathWarnLength']) 文字を超えるファイル（文字数<TAB>コピー元パス）") + $allLongPaths;
    [System.IO.File]::WriteAllLines($LongPathFile, [string[]]$lpLines, (New-Object System.Text.UTF8Encoding $true));
    Write-Host (" ※パスが長いファイルが {0} 件あります（復元は続行します）。エクスプローラーで開けない場合があります。" -f $allLongPaths.Count) -ForegroundColor Magenta;
    Write-Host "   一覧: $LongPathFile" -ForegroundColor Gray;
}

# -------------------------------------------------------------
# ② データ復元実行（スリープ抑止＋経過時間表示）
# -------------------------------------------------------------
$OverallRc = 0;
$TotalSw = [System.Diagnostics.Stopwatch]::StartNew();
if ($NativeReady) { [void][BackupTool.NativeConsole]::SetThreadExecutionState([uint32]2147483649); }
try {
    $groups = @(
        @('[1/2] ユーザーデータの復元中...', @($Targets | Where-Object { $_.Kind -eq 'Profile' })),
        @('[2/2] Cドライブ直下フォルダの復元中...', @($Targets | Where-Object { $_.Kind -eq 'CDrive' }))
    );
    foreach ($g in $groups) {
        $items = @($g[1]);
        if ($items.Count -eq 0) { continue; }
        Write-Host "`n>>> $($g[0])" -ForegroundColor Cyan;
        foreach ($t in $items) {
            $roboArgs = $SelectArgs + $CopyArgs + @("/UNILOG+:$LogFile");
            $res = Invoke-RoboCopyWithProgress $t.Source $t.Dest $roboArgs $t.Label;
            $OverallRc = $OverallRc -bor $res.ExitCode;
            $state = Get-RoboState $res.ExitCode;
            $t.ExitCode = $res.ExitCode;
            $t.State = $state[0];
            $t.Elapsed = Format-Elapsed $res.Elapsed;
            Write-Host ("`r{0} [{1}] 経過 {2} (code={3})    " -f $res.Prefix, $state[0], $t.Elapsed, $res.ExitCode) -ForegroundColor $state[1];
        }
    }
} finally {
    $TotalSw.Stop();
    if ($NativeReady) { [void][BackupTool.NativeConsole]::SetThreadExecutionState([uint32]2147483648); }
}

try {
    $Targets | Select-Object Kind, Label, Source, Dest, PlannedFiles, PlannedBytes, ExitCode, State, Elapsed |
        Export-Csv -LiteralPath $ResultCsv -NoTypeInformation -Encoding UTF8;
} catch {
    Write-Host "※結果ファイルを保存できませんでした: $($_.Exception.Message)" -ForegroundColor Magenta;
}

# -------------------------------------------------------------
# ③ ログ解析・エラー判定および結果表示
# -------------------------------------------------------------
Write-Host "`n===================================================" -ForegroundColor Cyan;
Write-Host (" 復元処理が完了しました（所要 {0}）。ログを検証中..." -f (Format-Elapsed $TotalSw.Elapsed)) -ForegroundColor Cyan;
Write-Host "===================================================" -ForegroundColor Cyan;

$targetLog = $LogFile;
$logContent = @();
if (Test-Path -LiteralPath $targetLog) {
    try {
        $bytes = [System.IO.File]::ReadAllBytes($targetLog);
        $encoding = [System.Text.Encoding]::GetEncoding(932);
        if ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) {
            $encoding = [System.Text.Encoding]::Unicode;
        } elseif ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
            $encoding = [System.Text.Encoding]::UTF8;
        } else {
            $nullCount = 0;
            $sampleLen = [math]::Min($bytes.Length, 1000);
            for ($i = 0; $i -lt $sampleLen; $i++) { if ($bytes[$i] -eq 0) { $nullCount++; } }
            if ($nullCount -gt 50) { $encoding = [System.Text.Encoding]::Unicode; }
        }
        $logContent = $encoding.GetString($bytes) -split "\r?\n";
        [System.IO.File]::WriteAllLines($targetLog, [string[]]$logContent, (New-Object System.Text.UTF8Encoding $true));
    } catch {
        $logContent = Get-Content -LiteralPath $targetLog -ErrorAction SilentlyContinue;
    }
}

$failedCount = 0;
foreach ($line in $logContent) {
    if ($line -match '^\s*(Dirs|Files|ディレクトリ|ファイル)\s*:\s*\d+\s+\d+\s+\d+\s+\d+\s+(\d+)') {
        $failedCount += [int]$matches[2];
    }
}
$detectedCodes = @();
$seenCodes = @{};
foreach ($line in $logContent) {
    if ($line -match '(ERROR|エラー)\s+(\d+)\s*\((0x[0-9a-fA-F]+)\)') {
        $code = $matches[2];
        if (-not $seenCodes.ContainsKey($code)) { $seenCodes[$code] = $true; $detectedCodes += $code; }
    }
}

$fatalTargets = @($Targets | Where-Object { $_.ExitCode -ge 0 -and ($_.ExitCode -band 16) });
$hasErrors = (($OverallRc -band 24) -ne 0) -or ($failedCount -gt 0) -or ($detectedCodes.Count -gt 0);

if (-not $hasErrors) {
    Write-Host "`n【判定結果】正常完了（エラー: 0 件）" -ForegroundColor Green;
    Write-Host "すべての対象データが正常に新PCへ復元されました。" -ForegroundColor Green;
    if ($OverallRc -band 4) {
        Write-Host "※コピー元とコピー先で不一致の項目が検出されています（詳細はログを参照）。" -ForegroundColor Yellow;
    }
    $ExitCode = 0;
} else {
    if ($BeepOnError) { try { [Console]::Beep(1000, 400); } catch { } }
    Write-Host "`n【警告】復元処理中にエラーが発生しました！" -ForegroundColor Red;
    Write-Host ("  失敗したファイル/フォルダ: {0} 件 / エラーの種類: {1} 種" -f $failedCount, $detectedCodes.Count) -ForegroundColor Red;
    Write-Host "一部のファイルが復元できていません。" -ForegroundColor Yellow;
    if ($fatalTargets.Count -gt 0) {
        Write-Host "`n  ◆ 次のフォルダは致命的エラーのため復元されていません:" -ForegroundColor Red;
        foreach ($ft in $fatalTargets) { Write-Host ("     ・{0}（{1}）" -f $ft.Label, $ft.Dest) -ForegroundColor Red; }
        Write-Host "     → SSDの接続・Cドライブの空き容量を確認し、再実行してください。" -ForegroundColor White;
    }
    Write-Host "`n===================================================" -ForegroundColor Yellow;
    Write-Host "【原因別の対処アクション（次にとるべき行動）】" -ForegroundColor White;
    foreach ($c in $detectedCodes) {
        Write-Host "  ◆ エラーコード $c :" -ForegroundColor Yellow;
        if ($ErrorDefs.ContainsKey($c)) {
            Write-Host "     $($ErrorDefs[$c])" -ForegroundColor White;
        } else {
            Write-Host "     未定義のエラーです。下記ログを確認して手順書を参照してください。" -ForegroundColor White;
        }
    }
    Write-Host "---------------------------------------------------" -ForegroundColor Yellow;
    Write-Host "※復元済みのデータは保持されているため、再実行時は差分のみ高速に処理されます。" -ForegroundColor Gray;
    Write-Host "詳細ログ : $targetLog" -ForegroundColor Cyan;
    Write-Host "結果一覧 : $ResultCsv" -ForegroundColor Cyan;
    Write-Host "対応手順 : 手順書の「エラー発生時の確認手順」を参照" -ForegroundColor White;
    Write-Host "===================================================" -ForegroundColor Yellow;
    if (Test-Path -LiteralPath $targetLog) {
        Start-Process notepad.exe -ArgumentList (Format-Argument $targetLog);
    }
    $ExitCode = 2;
}

# デスクトップアイコン配置の復元（ネイティブ実装）
$restoreLayoutScript = Join-Path -Path $UsbBaseDir -ChildPath "Restore-DesktopLayout.ps1";
$layoutInPath = Join-Path -Path $BackupSourceDir -ChildPath "DesktopLayout.json";
if ((Test-Path -LiteralPath $restoreLayoutScript) -and (Test-Path -LiteralPath $layoutInPath)) {
    Write-Host "`nデスクトップアイコン配置を復元しています..." -ForegroundColor Cyan;
    try {
        & $restoreLayoutScript -InputPath $layoutInPath -Force;
    } catch {
        Write-Warning "デスクトップアイコン配置の復元中に警告が発生しました（データ復元自体は完了しています）: $($_.Exception.Message)";
    }
}

# -------------------------------------------------------------
# ④ 安全弁付き：SSD内バックアップデータの削除確認（従来どおり）
# -------------------------------------------------------------
Write-Host "`n---------------------------------------------------" -ForegroundColor Yellow;
Write-Host "【データクリーンアップ確認】" -ForegroundColor Yellow;
if ($hasErrors) {
    Write-Host "※エラーが発生しているため、バックアップの削除は推奨されません！" -ForegroundColor Red;
}
Write-Host "外付けSSD/USB内のバックアップデータを削除しますか？" -ForegroundColor White;
Write-Host "※新PC上で正常にファイルが存在することを確認してから削除してください。" -ForegroundColor Gray;
Write-Host "  削除対象: $BackupSourceDir" -ForegroundColor Gray;
Write-Host "---------------------------------------------------" -ForegroundColor Yellow;

$UserInput = Read-Host "削除を実行しますか？ [Y: 削除する / N: 保持する] (既定: N)";
$logNote = $null;
if ($UserInput -match '^\s*[yY]\s*$') {
    Write-Host "`nバックアップデータを削除しています..." -ForegroundColor Cyan;
    try {
        Remove-Item -LiteralPath $BackupSourceDir -Recurse -Force -ErrorAction Stop;
        Write-Host "バックアップデータを安全に消去しました。" -ForegroundColor Green;
        $logNote = "[Cleanup] Backup data ($BackupSourceDir) was successfully deleted by user confirmation.";
    } catch {
        Write-Host "【警告】削除中にエラーが発生しました: $($_.Exception.Message)" -ForegroundColor Red;
        $logNote = "[Cleanup Failed] Could not delete backup data: $($_.Exception.Message)";
    }
} else {
    Write-Host "`nバックアップデータは削除せず保持しました。" -ForegroundColor Yellow;
    Write-Host "※別のPCで作業する前に手動で削除するか、上書きにご注意ください。" -ForegroundColor Gray;
    $logNote = "[Cleanup Skipped] Backup data ($BackupSourceDir) was retained.";
}
try {
    [System.IO.File]::AppendAllText($targetLog, "`r`n$logNote`r`n", (New-Object System.Text.UTF8Encoding $false));
} catch { }

Write-Host "`nすべての作業が完了しました。Enterキーを押して終了してください。" -ForegroundColor Green;
[void][System.Console]::ReadLine();
exit $ExitCode;
