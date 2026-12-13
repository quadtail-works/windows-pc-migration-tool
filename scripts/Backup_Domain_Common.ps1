# =============================================================
#  [Old PC] PCデータ吸い出しスクリプト（改修版 v2）
#
#  ・設定値は同じフォルダの Backup_Config.json から読み込む
#  ・Windows PowerShell 2.0 以降で動作するよう記述している
#    （Get-CimInstance / ::new() / -in / -File / ConvertFrom-Json 必須 等を使わない）
#  ・USB上のフォルダ構成（Backup_Data\<ユーザー>\Profile\... / CDrive_Custom\...）は
#    復元スクリプト（Restore_Domain_Common.ps1）と互換のため変更しない
#
#  終了コード: 0 = 正常完了 / 1 = 事前チェックで中断 / 2 = エラーありで完了
#
#  ※このファイルは原則として変更しない。設定値の変更は Backup_Config.json で行う
#    （変更手順はメンテナンスマニュアルを参照）
# =============================================================

# ツールのバージョン（復元スクリプトと同じ値にする）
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

# 実行中のUSBメモリ（ツール配置場所）のパスを取得（PS2 では $PSScriptRoot が使えないため代替）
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
        # ENABLE_QUICK_EDIT_MODE(0x40) を外し、ENABLE_EXTENDED_FLAGS(0x80) を立てる
        [void][BackupTool.NativeConsole]::SetConsoleMode($hIn, [uint32](($mode -band (-bnot 0x40)) -bor 0x80));
    }
}

# -------------------------------------------------------------
# 設定ファイルの読み込み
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
$requiredKeys = @('ProfileFolders', 'CDriveExcludeFolders', 'RetryCount', 'RetryWaitSeconds', 'LogRetentionDays', 'UsbReserveGB', 'LongPathWarnLength', 'BlockingProcesses', 'ErrorDefinitions');
$missingKeys = @($requiredKeys | Where-Object { -not $Config.ContainsKey($_) });
if ($missingKeys.Count -gt 0) {
    Exit-WithPause 1 @("【エラー】設定ファイルに必要な項目がありません: $($missingKeys -join ', ')");
}
$ProfileFolders = @($Config['ProfileFolders']);
$CDriveExclude  = @($Config['CDriveExcludeFolders']);
$BlockingDefs   = @($Config['BlockingProcesses']);
$ErrorDefs      = $Config['ErrorDefinitions'];
# 任意項目（設定ファイルに無い場合は既定値。旧版の設定ファイルでも動くようにするため）
$MtCount = 8;
if ($Config.ContainsKey('MultiThreadCount')) { $MtCount = [int]$Config['MultiThreadCount']; }
if ($MtCount -lt 1 -or $MtCount -gt 128) {
    Exit-WithPause 1 @("【エラー】設定ファイルの MultiThreadCount は 1〜128 の数値にしてください（現在: $MtCount）。");
}
$BeepOnError = $false;
if ($Config.ContainsKey('BeepOnError')) { $BeepOnError = [bool]$Config['BeepOnError']; }

# robocopy の存在確認
if (-not (Get-Command robocopy.exe -ErrorAction SilentlyContinue)) {
    Exit-WithPause 1 @("【エラー】robocopy.exe が見つかりません。このPCでは実行できません。");
}

# -------------------------------------------------------------
# 対象ユーザーとプロファイルの特定（SIDで一意に特定。特定できなければ中断）
# -------------------------------------------------------------
$MySessionId = (Get-Process -Id $PID).SessionId;
$UserInfo = Get-InteractiveUser;
if ($UserInfo -eq $null) {
    Exit-WithPause 1 @("【エラー】サインイン中のユーザーを特定できません（explorer.exe が見つかりません）。", "対象ユーザーでサインインした状態で再実行してください。");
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
# フォルダリダイレクトの検出（標準位置以外なら中断）
# -------------------------------------------------------------
$Redirected = Get-RedirectedFolders $UserSid $UserProfilePath $ProfileFolders;
$RedirectCheckSkipped = ($null -eq $Redirected);   # 配列との -eq は要素の絞り込みになるため $null を左辺に置く
if (-not $RedirectCheckSkipped -and $Redirected.Count -gt 0) {
    $msgs = @("【中断】フォルダが標準以外の場所に設定されています（フォルダリダイレクト等の可能性）");
    foreach ($r in $Redirected) { $msgs += "  $r"; }
    $msgs += "管理者に確認してください。";
    Exit-WithPause 1 $msgs;
}

# -------------------------------------------------------------
# バックアップ先（USB）の確認
# -------------------------------------------------------------
$UsbRoot = [System.IO.Path]::GetPathRoot($UsbBaseDir);
if ($UsbRoot -notmatch '^[A-Za-z]:\\$') {
    Exit-WithPause 1 @("【エラー】ドライブ文字のあるUSBメモリ等から実行してください（現在: $UsbBaseDir）。");
}
$UsbDrive = $UsbRoot.Substring(0, 2).ToUpper();
if ($UsbDrive -eq $env:SystemDrive.ToUpper()) {
    Exit-WithPause 1 @("【エラー】システムドライブ（$UsbDrive）上から実行されています。", "ツールをUSBメモリにコピーし、USBメモリ上のバッチから実行してください。");
}
$UsbDisk = Get-WmiObject -Class Win32_LogicalDisk -Filter "DeviceID = '$UsbDrive'";
$UsbFreeBytes = [int64]$UsbDisk.FreeSpace;
$UsbFileSystem = [string]$UsbDisk.FileSystem;
$UsbVolume = Get-WmiObject -Class Win32_Volume -Filter "DriveLetter = '$UsbDrive'" -ErrorAction SilentlyContinue;
$ClusterSize = [int64]4096;
if ($UsbVolume -and $UsbVolume.BlockSize) { $ClusterSize = [int64]$UsbVolume.BlockSize; }

# バックアップ先およびログ保存先の設定（復元スクリプトと共通の構成）
$BackupDestBase = Join-Path -Path $UsbBaseDir -ChildPath ("Backup_Data\" + $CurrentUserName);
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
$LogBaseName = "Backup_" + $SafeUserName + "_" + $Timestamp;
$LogFile = Join-Path -Path $LogDir -ChildPath ($LogBaseName + ".log");
$ResultCsv = Join-Path -Path $LogDir -ChildPath ($LogBaseName + "_result.csv");
$LongPathFile = Join-Path -Path $LogDir -ChildPath ($LogBaseName + "_longpath.txt");

# 管理者権限の確認（管理者なら /B バックアップモードで ACL によるアクセス拒否を回避）
$IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator);

Write-Host "===================================================" -ForegroundColor Cyan;
Write-Host " [Old PC] PCデータ吸い出し処理を開始します（ツール $ScriptVersion）" -ForegroundColor Cyan;
Write-Host " 対象ユーザー    : $($UserInfo.Domain)\$CurrentUserName" -ForegroundColor Yellow;
Write-Host " プロファイルパス: $UserProfilePath" -ForegroundColor Yellow;
Write-Host " バックアップ先  : $BackupDestBase" -ForegroundColor Yellow;
Write-Host " USB形式         : $UsbFileSystem（クラスタ $ClusterSize バイト）" -ForegroundColor Yellow;
Write-Host " ログ保存先      : $LogFile" -ForegroundColor Yellow;
if ($IsAdmin) {
    Write-Host " 実行権限        : 管理者（バックアップモード有効）" -ForegroundColor Yellow;
} else {
    Write-Host " 実行権限        : 一般（アクセス拒否 ERROR 5 が出る場合は『管理者として実行』してください）" -ForegroundColor Magenta;
}
Write-Host "===================================================" -ForegroundColor Cyan;
if ($RedirectCheckSkipped) {
    Write-Host "※フォルダリダイレクトの確認ができませんでした（ユーザーのレジストリを読めません）。" -ForegroundColor Magenta;
}

# -------------------------------------------------------------
# 起動中アプリの確認（ロックによる ERROR 32 の予防）
# -------------------------------------------------------------
while ($true) {
    $blocking = Get-BlockingProcesses $BlockingDefs $MySessionId;
    if ($blocking.Count -eq 0) { break; }
    Write-Host "`n【確認】次のアプリが起動しています。ファイルがコピーできない原因になります。" -ForegroundColor Magenta;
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
# 選択条件（事前走査と本番コピーで共通）
$SelectArgs = @('/E', '/XJ');
if ($IsAdmin) { $SelectArgs += '/B'; }
if ($UsbFileSystem -ne 'NTFS') { $SelectArgs += '/FFT'; }   # FAT32/exFAT の時刻精度差で再実行時に全件再コピーされるのを防ぐ
# コピー動作（本番のみ）
$CopyArgs = @("/R:$([int]$Config['RetryCount'])", "/W:$([int]$Config['RetryWaitSeconds'])", '/NP', '/DCOPY:T', "/MT:$MtCount");

# -------------------------------------------------------------
# コピー対象の一覧作成
# -------------------------------------------------------------
$Targets = @();
$ProfileDest = Join-Path -Path $BackupDestBase -ChildPath "Profile";
foreach ($f in $ProfileFolders) {
    $name = [string]$f['Name'];
    $src = Join-Path -Path $UserProfilePath -ChildPath $name;
    if (Test-Path -LiteralPath $src) {
        $Targets += New-Object PSObject -Property @{
            Kind = 'Profile'; Label = $name; Source = $src; Dest = (Join-Path -Path $ProfileDest -ChildPath $name);
            PlannedFiles = [int64]0; PlannedBytes = [int64]0; ExitCode = -1; State = '未実行'; Elapsed = '';
        };
    }
}
if ($Targets.Count -eq 0) {
    Exit-WithPause 1 @("【エラー】プロファイル内に対象フォルダ（$((@($ProfileFolders | ForEach-Object { $_['Name'] })) -join ', ')）が見つかりません。", "  パス: $UserProfilePath");
}

# Cドライブ直下：隠し・システム属性、ジャンクション、$で始まるフォルダ、および除外リストのフォルダを除外
$CustomCDest = Join-Path -Path $BackupDestBase -ChildPath "CDrive_Custom";
$cDirs = @(Get-ChildItem -LiteralPath "C:\" -Force -ErrorAction SilentlyContinue | Where-Object {
    $_.PSIsContainer -and
    -not ($_.Attributes -band [System.IO.FileAttributes]::Hidden) -and
    -not ($_.Attributes -band [System.IO.FileAttributes]::System) -and
    -not ($_.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -and
    -not $_.Name.StartsWith('$') -and
    -not ($CDriveExclude -contains $_.Name)
});
foreach ($cDir in $cDirs) {
    $Targets += New-Object PSObject -Property @{
        Kind = 'CDrive'; Label = $cDir.Name; Source = $cDir.FullName; Dest = (Join-Path -Path $CustomCDest -ChildPath $cDir.Name);
        PlannedFiles = [int64]0; PlannedBytes = [int64]0; ExitCode = -1; State = '未実行'; Elapsed = '';
    };
}

# -------------------------------------------------------------
# ① コピー予定データの走査とUSB空き容量のチェック（robocopy /L）
# -------------------------------------------------------------
Write-Host "`n>>> [準備] コピー対象を走査中（前回コピー済みの分は除外して計算）..." -ForegroundColor Cyan;

$totalFiles = [int64]0; $totalBytes = [int64]0; $totalAlloc = [int64]0;
$allLongPaths = @(); $allLargeFiles = @(); $totalScanErrors = 0;
$isFat32 = ($UsbFileSystem -eq 'FAT32');
$anyDestExists = $false;

foreach ($t in $Targets) {
    Write-Host ("  ・走査中: {0} ..." -f $t.Label) -NoNewline -ForegroundColor Yellow;
    if (Test-Path -LiteralPath $t.Dest) { $anyDestExists = $true; }
    $est = Get-RoboEstimate $t.Source $t.Dest $SelectArgs $ClusterSize ([int]$Config['LongPathWarnLength']) $isFat32;
    $t.PlannedFiles = $est.Files;
    $t.PlannedBytes = $est.Bytes;
    $totalFiles += $est.Files;
    $totalBytes += $est.Bytes;
    $totalAlloc += $est.AllocBytes;
    $allLongPaths += $est.LongPaths;
    $allLargeFiles += $est.LargeFiles;
    $totalScanErrors += $est.ScanErrors;
    if ($est.ExitCode -band 16) {
        Write-Host " [走査失敗]" -ForegroundColor Red;
    } else {
        Write-Host (" {0:N0} ファイル / {1}" -f $est.Files, (Format-Size $est.Bytes)) -ForegroundColor Green;
    }
}

$requiredBytes = $totalAlloc + ([int64]$Config['UsbReserveGB'] * 1GB);
Write-Host (" コピー予定合計      : {0:N0} ファイル / 約 {1}（USB上の実消費 約 {2}）" -f $totalFiles, (Format-Size $totalBytes), (Format-Size $totalAlloc)) -ForegroundColor Green;
Write-Host (" USBメモリ空き容量   : 約 {0}" -f (Format-Size $UsbFreeBytes)) -ForegroundColor Green;

if ($requiredBytes -gt $UsbFreeBytes) {
    Exit-WithPause 1 @(
        "`n【エラー】USBメモリの空き容量が不足しています！",
        ("必要容量: 約 {0}（余裕 {1} GB を含む） / 空き容量: 約 {2}" -f (Format-Size $requiredBytes), $Config['UsbReserveGB'], (Format-Size $UsbFreeBytes)),
        "吸い出し処理を中断します。"
    );
}

if ($totalFiles -eq 0) {
    if ($anyDestExists) {
        Write-Host " ※新しくコピーするファイルはありません（前回までにコピー済み）。" -ForegroundColor Gray;
    } else {
        Write-Host "`n【確認】コピー対象のファイルが 0 件です。対象ユーザーとプロファイルパスを確認してください。" -ForegroundColor Magenta;
        Write-Host "このまま続行する場合は Enter を押してください（中断する場合はウィンドウを閉じる）。" -ForegroundColor White;
        [void][System.Console]::ReadLine();
    }
}

if ($totalScanErrors -gt 0) {
    Write-Host (" ※走査時にアクセスできない項目が {0} 件ありました（コピー時もエラーになる可能性があります）。" -f $totalScanErrors) -ForegroundColor Magenta;
}

# FAT32 で 4GB を超えるファイル（コピー不可）
if ($allLargeFiles.Count -gt 0) {
    Write-Host "`n【確認】USBメモリが FAT32 のため、次の 4GB を超えるファイルはコピーできません（エラー 223）。" -ForegroundColor Magenta;
    foreach ($lf in ($allLargeFiles | Select-Object -First 20)) { Write-Host "  $lf" -ForegroundColor Yellow; }
    if ($allLargeFiles.Count -gt 20) { Write-Host ("  …ほか {0} 件" -f ($allLargeFiles.Count - 20)) -ForegroundColor Yellow; }
    Write-Host "exFAT/NTFS のUSBメモリに替えることを推奨します。" -ForegroundColor White;
    Write-Host "このまま続行する場合は Enter を押してください（中断する場合はウィンドウを閉じる）。" -ForegroundColor White;
    [void][System.Console]::ReadLine();
}

# 長いパス（コピーは継続。一覧をログフォルダに保存）
if ($allLongPaths.Count -gt 0) {
    $lpLines = @("# コピー先パスが $($Config['LongPathWarnLength']) 文字を超えるファイル（文字数<TAB>コピー元パス）") + $allLongPaths;
    [System.IO.File]::WriteAllLines($LongPathFile, [string[]]$lpLines, (New-Object System.Text.UTF8Encoding $true));
    Write-Host (" ※パスが長いファイルが {0} 件あります（コピーは続行します）。復元後にエクスプローラーで開けない場合があります。" -f $allLongPaths.Count) -ForegroundColor Magenta;
    Write-Host "   一覧: $LongPathFile" -ForegroundColor Gray;
}

# -------------------------------------------------------------
# ② データ吸い出し実行（スリープ抑止＋経過時間表示）
# -------------------------------------------------------------
$OverallRc = 0;
$TotalSw = [System.Diagnostics.Stopwatch]::StartNew();
if ($NativeReady) {
    # ES_CONTINUOUS(0x80000000) | ES_SYSTEM_REQUIRED(0x1)
    [void][BackupTool.NativeConsole]::SetThreadExecutionState([uint32]2147483649);
}
try {
    $profileTargets = @($Targets | Where-Object { $_.Kind -eq 'Profile' });
    $cTargets = @($Targets | Where-Object { $_.Kind -eq 'CDrive' });
    $groups = @(
        @('[1/2] ユーザーデータの吸い出し中...', $profileTargets),
        @('[2/2] Cドライブ直下フォルダの吸い出し中...', $cTargets)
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
    if ($NativeReady) {
        # ES_CONTINUOUS のみを設定してスリープ抑止を解除
        [void][BackupTool.NativeConsole]::SetThreadExecutionState([uint32]2147483648);
    }
}

# 対象ごとの結果を CSV に保存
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
Write-Host (" 転送処理が完了しました（所要 {0}）。ログを検証中..." -f (Format-Elapsed $TotalSw.Elapsed)) -ForegroundColor Cyan;
Write-Host "===================================================" -ForegroundColor Cyan;

$targetLog = $LogFile;

# ログ内容の取得（バイナリから確実に文字列展開）
$logContent = @();
if (Test-Path -LiteralPath $targetLog) {
    try {
        $bytes = [System.IO.File]::ReadAllBytes($targetLog);

        # エンコーディング判定（/UNILOG+ の出力は環境により UTF-16 / ANSI になるため判定する）
        $encoding = [System.Text.Encoding]::GetEncoding(932);
        if ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) {
            $encoding = [System.Text.Encoding]::Unicode;
        } elseif ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
            $encoding = [System.Text.Encoding]::UTF8;
        } else {
            $nullCount = 0;
            $sampleLen = [math]::Min($bytes.Length, 1000);
            for ($i = 0; $i -lt $sampleLen; $i++) {
                if ($bytes[$i] -eq 0) { $nullCount++; }
            }
            if ($nullCount -gt 50) {
                $encoding = [System.Text.Encoding]::Unicode;
            }
        }

        $rawText = $encoding.GetString($bytes);
        $logContent = $rawText -split "\r?\n";

        # メモ帳で開いた際の文字化けを防止するため、BOM付きUTF-8で再保存
        [System.IO.File]::WriteAllLines($targetLog, [string[]]$logContent, (New-Object System.Text.UTF8Encoding $true));
    } catch {
        $logContent = Get-Content -LiteralPath $targetLog -ErrorAction SilentlyContinue;
    }
}

# サマリーから「失敗」列の件数を集計（日英両対応）
$failedCount = 0;
foreach ($line in $logContent) {
    if ($line -match '^\s*(Dirs|Files|ディレクトリ|ファイル)\s*:\s*\d+\s+\d+\s+\d+\s+\d+\s+(\d+)') {
        $failedCount += [int]$matches[2];
    }
}

# エラーコードの抽出（重複を除いて出現順に保持）
$detectedCodes = @();
$seenCodes = @{};
foreach ($line in $logContent) {
    if ($line -match '(ERROR|エラー)\s+(\d+)\s*\((0x[0-9a-fA-F]+)\)') {
        $code = $matches[2];
        if (-not $seenCodes.ContainsKey($code)) {
            $seenCodes[$code] = $true;
            $detectedCodes += $code;
        }
    }
}

# 判定（終了コードのビット 8/16 も判定に含める）
$fatalTargets = @($Targets | Where-Object { $_.ExitCode -ge 0 -and ($_.ExitCode -band 16) });
$hasErrors = (($OverallRc -band 24) -ne 0) -or ($failedCount -gt 0) -or ($detectedCodes.Count -gt 0);

$ExitCode = 0;
if (-not $hasErrors) {
    Write-Host "`n【判定結果】正常完了（エラー: 0 件）" -ForegroundColor Green;
    Write-Host "すべての対象データが正常にバックアップされました。" -ForegroundColor Green;
    if ($OverallRc -band 4) {
        Write-Host "※コピー元とコピー先で不一致の項目が検出されています（詳細はログを参照）。" -ForegroundColor Yellow;
    }
    $ExitCode = 0;
} else {
    # エラー時のビープ音（設定ファイルの BeepOnError で切り替え）
    if ($BeepOnError) { try { [Console]::Beep(1000, 400); } catch { } }
    Write-Host "`n【警告】処理中にエラーが発生しました！" -ForegroundColor Red;
    Write-Host ("  失敗したファイル/フォルダ: {0} 件 / エラーの種類: {1} 種" -f $failedCount, $detectedCodes.Count) -ForegroundColor Red;
    Write-Host "一部のファイルがコピーできていません。" -ForegroundColor Yellow;

    if ($fatalTargets.Count -gt 0) {
        Write-Host "`n  ◆ 次のフォルダは致命的エラーのためコピーされていません:" -ForegroundColor Red;
        foreach ($ft in $fatalTargets) { Write-Host ("     ・{0}（{1}）" -f $ft.Label, $ft.Source) -ForegroundColor Red; }
        Write-Host "     → USBメモリの接続・書き込み可否を確認し、再実行してください。" -ForegroundColor White;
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
    Write-Host "※コピー済みのデータは保持されているため、再実行時は差分のみ高速に処理されます。" -ForegroundColor Gray;
    Write-Host "詳細ログ : $targetLog" -ForegroundColor Cyan;
    Write-Host "結果一覧 : $ResultCsv" -ForegroundColor Cyan;
    Write-Host "対応手順 : 手順書の「トラブルシューティング（エラーコード一覧）」を参照" -ForegroundColor White;
    Write-Host "===================================================" -ForegroundColor Yellow;

    # エラー発生時、作業者が探さなくて済むようログをメモ帳で自動オープン
    if (Test-Path -LiteralPath $targetLog) {
        Start-Process notepad.exe -ArgumentList (Format-Argument $targetLog);
    }
    $ExitCode = 2;
}

# デスクトップアイコン配置の保存（ネイティブ実装）
$saveLayoutScript = Join-Path -Path $UsbBaseDir -ChildPath "Save-DesktopLayout.ps1";
if (Test-Path -LiteralPath $saveLayoutScript) {
    $layoutOutPath = Join-Path -Path $BackupDestBase -ChildPath "DesktopLayout.json";
    Write-Host "`nデスクトップアイコン配置を保存しています..." -ForegroundColor Cyan;
    try {
        & $saveLayoutScript -OutputPath $layoutOutPath;
    } catch {
        Write-Warning "デスクトップアイコン配置の保存中に警告が発生しました（データ移行自体は完了しています）: $($_.Exception.Message)";
    }
}

Write-Host "`nEnterキーを押して終了してください。" -ForegroundColor Green;
[void][System.Console]::ReadLine();
exit $ExitCode;
