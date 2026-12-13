#Requires -Version 5.1
<#
.SYNOPSIS
    デスクトップアイコン配置の取得・復元用 Win32 API 共通ヘルパー
.DESCRIPTION
    PowerShell 5.1 / 7 (64bit) 標準機能のみを使用し、外部ツールに依存せず
    デスクトップの SysListView32 からアイコン名・座標を取得・設定します。
#>

$Win32DesktopCode = @"
using System;
using System.Runtime.InteropServices;
using System.Text;

public static class DesktopLayoutWin32
{
    public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern IntPtr FindWindow(string lpClassName, string lpWindowName);

    [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern IntPtr FindWindowEx(IntPtr hwndParent, IntPtr hwndChildAfter, string lpszClass, string lpszWindow);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern IntPtr SendMessage(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam);

    [DllImport("user32.dll")]
    public static extern int GetSystemMetrics(int nIndex);

    [DllImport("user32.dll")]
    public static extern IntPtr GetDC(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern int ReleaseDC(IntPtr hWnd, IntPtr hDC);

    [DllImport("gdi32.dll")]
    public static extern int GetDeviceCaps(IntPtr hdc, int nIndex);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern int GetWindowLong(IntPtr hWnd, int nIndex);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern int SetWindowLong(IntPtr hWnd, int nIndex, int dwNewLong);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern IntPtr OpenProcess(uint dwDesiredAccess, bool bInheritHandle, uint dwProcessId);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool CloseHandle(IntPtr hObject);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern IntPtr VirtualAllocEx(IntPtr hProcess, IntPtr lpAddress, UIntPtr dwSize, uint flAllocationType, uint flProtect);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool VirtualFreeEx(IntPtr hProcess, IntPtr lpAddress, UIntPtr dwSize, uint dwFreeType);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool WriteProcessMemory(IntPtr hProcess, IntPtr lpBaseAddress, byte[] lpBuffer, UIntPtr nSize, out UIntPtr lpNumberOfBytesWritten);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool ReadProcessMemory(IntPtr hProcess, IntPtr lpBaseAddress, [Out] byte[] lpBuffer, UIntPtr nSize, out UIntPtr lpNumberOfBytesRead);

    [StructLayout(LayoutKind.Sequential)]
    public struct POINT
    {
        public int X;
        public int Y;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct LVITEMW
    {
        public uint mask;
        public int iItem;
        public int iSubItem;
        public uint state;
        public uint stateMask;
        public IntPtr pszText;
        public int cchTextMax;
        public int iImage;
        public IntPtr lParam;
        public int iIndent;
        public int iGroupId;
        public uint cColumns;
        public IntPtr puColumns;
        public IntPtr piColFmt;
        public int iGroup;
    }

    public const uint PROCESS_VM_OPERATION = 0x0008;
    public const uint PROCESS_VM_READ      = 0x0010;
    public const uint PROCESS_VM_WRITE     = 0x0020;

    public const uint MEM_COMMIT     = 0x1000;
    public const uint MEM_RESERVE    = 0x2000;
    public const uint MEM_RELEASE    = 0x8000;
    public const uint PAGE_READWRITE = 0x04;

    public const uint LVM_GETITEMCOUNT    = 0x1004;
    public const uint LVM_SETITEMPOSITION = 0x100F;
    public const uint LVM_GETITEMPOSITION = 0x1010;
    public const uint LVM_GETITEMTEXTW    = 0x1073;
    public const uint LVIF_TEXT           = 0x0001;

    public const int SM_CXSCREEN = 0;
    public const int SM_CYSCREEN = 1;
    public const int LOGPIXELSX  = 88;
    public const int GWL_STYLE   = -16;
    public const int LVS_AUTOARRANGE = 0x0100;

    public static IntPtr GetDesktopListViewHandle()
    {
        // 1. Progman 配下を探索
        IntPtr progman = FindWindow("Progman", null);
        if (progman != IntPtr.Zero)
        {
            IntPtr defView = FindWindowEx(progman, IntPtr.Zero, "SHELLDLL_DefView", null);
            if (defView != IntPtr.Zero)
            {
                IntPtr listView = FindWindowEx(defView, IntPtr.Zero, "SysListView32", "FolderView");
                if (listView == IntPtr.Zero)
                {
                    listView = FindWindowEx(defView, IntPtr.Zero, "SysListView32", null);
                }
                if (listView != IntPtr.Zero) return listView;
            }
        }

        // 2. WorkerW 配下を探索（壁紙スライドショーや一部Windows環境向け）
        IntPtr foundListView = IntPtr.Zero;
        EnumWindows(delegate(IntPtr hWnd, IntPtr lParam)
        {
            IntPtr defView = FindWindowEx(hWnd, IntPtr.Zero, "SHELLDLL_DefView", null);
            if (defView != IntPtr.Zero)
            {
                IntPtr listView = FindWindowEx(defView, IntPtr.Zero, "SysListView32", "FolderView");
                if (listView == IntPtr.Zero)
                {
                    listView = FindWindowEx(defView, IntPtr.Zero, "SysListView32", null);
                }
                if (listView != IntPtr.Zero)
                {
                    foundListView = listView;
                    return false; // 探索終了
                }
            }
            return true;
        }, IntPtr.Zero);

        return foundListView;
    }

    public static IntPtr MakeLParam(int low, int high)
    {
        return (IntPtr)(((high & 0xFFFF) << 16) | (low & 0xFFFF));
    }
}
"@

if (-not ("DesktopLayoutWin32" -as [type])) {
    Add-Type -TypeDefinition $Win32DesktopCode -Language CSharp
}

function Get-DesktopScreenResolution {
    [PSCustomObject]@{
        Width  = [DesktopLayoutWin32]::GetSystemMetrics([DesktopLayoutWin32]::SM_CXSCREEN)
        Height = [DesktopLayoutWin32]::GetSystemMetrics([DesktopLayoutWin32]::SM_CYSCREEN)
    }
}

function Get-DesktopIconPositions {
    <#
    .SYNOPSIS
        現在のデスクトップアイコン名と座標一覧を取得する
    #>
    $listView = [DesktopLayoutWin32]::GetDesktopListViewHandle()
    if ($listView -eq [IntPtr]::Zero) {
        throw "デスクトップの SysListView32 ハンドルを取得できませんでした。"
    }

    $processId = [uint32]0
    [void][DesktopLayoutWin32]::GetWindowThreadProcessId($listView, [ref]$processId)
    if ($processId -eq 0) {
        throw "デスクトッププロセスIDの取得に失敗しました。"
    }

    $count = [DesktopLayoutWin32]::SendMessage($listView, [DesktopLayoutWin32]::LVM_GETITEMCOUNT, [IntPtr]::Zero, [IntPtr]::Zero).ToInt32()
    if ($count -le 0) {
        return @()
    }

    $access = [DesktopLayoutWin32]::PROCESS_VM_OPERATION -bor [DesktopLayoutWin32]::PROCESS_VM_READ -bor [DesktopLayoutWin32]::PROCESS_VM_WRITE
    $hProcess = [DesktopLayoutWin32]::OpenProcess($access, $false, $processId)
    if ($hProcess -eq [IntPtr]::Zero) {
        throw "explorer.exe プロセスのオープンに失敗しました。"
    }

    $lvItemSize = [System.Runtime.InteropServices.Marshal]::SizeOf([type][DesktopLayoutWin32+LVITEMW])
    $pointSize  = [System.Runtime.InteropServices.Marshal]::SizeOf([type][DesktopLayoutWin32+POINT])
    $maxChars   = 260
    $textBytes  = $maxChars * 2

    $remoteLvItem = [IntPtr]::Zero
    $remoteText   = [IntPtr]::Zero
    $remotePoint  = [IntPtr]::Zero

    $icons = New-Object System.Collections.Generic.List[object]

    try {
        $allocType = [DesktopLayoutWin32]::MEM_COMMIT -bor [DesktopLayoutWin32]::MEM_RESERVE
        $protect   = [DesktopLayoutWin32]::PAGE_READWRITE

        $remoteLvItem = [DesktopLayoutWin32]::VirtualAllocEx($hProcess, [IntPtr]::Zero, [UIntPtr]::new([uint32]$lvItemSize), $allocType, $protect)
        $remoteText   = [DesktopLayoutWin32]::VirtualAllocEx($hProcess, [IntPtr]::Zero, [UIntPtr]::new([uint32]$textBytes), $allocType, $protect)
        $remotePoint  = [DesktopLayoutWin32]::VirtualAllocEx($hProcess, [IntPtr]::Zero, [UIntPtr]::new([uint32]$pointSize), $allocType, $protect)

        if ($remoteLvItem -eq [IntPtr]::Zero -or $remoteText -eq [IntPtr]::Zero -or $remotePoint -eq [IntPtr]::Zero) {
            throw "VirtualAllocEx によるリモートメモリ確保に失敗しました。"
        }

        $localLvItemPtr = [System.Runtime.InteropServices.Marshal]::AllocHGlobal($lvItemSize)
        try {
            $lvItemBuf = New-Object byte[] $lvItemSize
            $textBuf   = New-Object byte[] $textBytes
            $pointBuf  = New-Object byte[] $pointSize
            $bytesWritten = [UIntPtr]::Zero
            $bytesRead    = [UIntPtr]::Zero

            for ($i = 0; $i -lt $count; $i++) {
                # 1. アイコン名取得 (LVM_GETITEMTEXTW)
                $lvItem = New-Object DesktopLayoutWin32+LVITEMW
                $lvItem.mask       = [DesktopLayoutWin32]::LVIF_TEXT
                $lvItem.iItem      = $i
                $lvItem.iSubItem   = 0
                $lvItem.pszText    = $remoteText
                $lvItem.cchTextMax = $maxChars

                [System.Runtime.InteropServices.Marshal]::StructureToPtr($lvItem, $localLvItemPtr, $false)
                [System.Runtime.InteropServices.Marshal]::Copy($localLvItemPtr, $lvItemBuf, 0, $lvItemSize)

                [void][DesktopLayoutWin32]::WriteProcessMemory($hProcess, $remoteLvItem, $lvItemBuf, [UIntPtr]::new([uint32]$lvItemSize), [ref]$bytesWritten)
                $charsRead = [DesktopLayoutWin32]::SendMessage($listView, [DesktopLayoutWin32]::LVM_GETITEMTEXTW, [IntPtr]::new($i), $remoteLvItem).ToInt32()

                $name = ""
                if ($charsRead -gt 0) {
                    [void][DesktopLayoutWin32]::ReadProcessMemory($hProcess, $remoteText, $textBuf, [UIntPtr]::new([uint32]($charsRead * 2)), [ref]$bytesRead)
                    $name = [System.Text.Encoding]::Unicode.GetString($textBuf, 0, $charsRead * 2).TrimEnd("`0")
                }

                # 2. アイコン座標取得 (LVM_GETITEMPOSITION)
                [void][DesktopLayoutWin32]::SendMessage($listView, [DesktopLayoutWin32]::LVM_GETITEMPOSITION, [IntPtr]::new($i), $remotePoint)
                [void][DesktopLayoutWin32]::ReadProcessMemory($hProcess, $remotePoint, $pointBuf, [UIntPtr]::new([uint32]$pointSize), [ref]$bytesRead)

                $x = [BitConverter]::ToInt32($pointBuf, 0)
                $y = [BitConverter]::ToInt32($pointBuf, 4)

                $icons.Add([PSCustomObject]@{
                    Index = $i
                    Name  = $name
                    X     = $x
                    Y     = $y
                })
            }
        }
        finally {
            [System.Runtime.InteropServices.Marshal]::FreeHGlobal($localLvItemPtr)
        }
    }
    finally {
        if ($remoteLvItem -ne [IntPtr]::Zero) {
            [void][DesktopLayoutWin32]::VirtualFreeEx($hProcess, $remoteLvItem, [UIntPtr]::Zero, [DesktopLayoutWin32]::MEM_RELEASE)
        }
        if ($remoteText -ne [IntPtr]::Zero) {
            [void][DesktopLayoutWin32]::VirtualFreeEx($hProcess, $remoteText, [UIntPtr]::Zero, [DesktopLayoutWin32]::MEM_RELEASE)
        }
        if ($remotePoint -ne [IntPtr]::Zero) {
            [void][DesktopLayoutWin32]::VirtualFreeEx($hProcess, $remotePoint, [UIntPtr]::Zero, [DesktopLayoutWin32]::MEM_RELEASE)
        }
        if ($hProcess -ne [IntPtr]::Zero) {
            [void][DesktopLayoutWin32]::CloseHandle($hProcess)
        }
    }

    return $icons
}

function Set-DesktopIconPosition {
    <#
    .SYNOPSIS
        指定インデックスのデスクトップアイコンを指定座標へ移動する
    #>
    param(
        [Parameter(Mandatory = $true)]
        [IntPtr]$ListViewHandle,
        [Parameter(Mandatory = $true)]
        [int]$Index,
        [Parameter(Mandatory = $true)]
        [int]$X,
        [Parameter(Mandatory = $true)]
        [int]$Y
    )

    $lParam = [DesktopLayoutWin32]::MakeLParam($X, $Y)
    $result = [DesktopLayoutWin32]::SendMessage($ListViewHandle, [DesktopLayoutWin32]::LVM_SETITEMPOSITION, [IntPtr]::new($Index), $lParam)
    return ($result -ne [IntPtr]::Zero)
}

function Get-DesktopDisplayInfo {
    <#
    .SYNOPSIS
        プライマリモニタの解像度とDPI/スケーリング情報を取得する
    #>
    $res = Get-DesktopScreenResolution
    $dpi = 96
    try {
        $hdc = [DesktopLayoutWin32]::GetDC([IntPtr]::Zero)
        if ($hdc -ne [IntPtr]::Zero) {
            try {
                $val = [DesktopLayoutWin32]::GetDeviceCaps($hdc, [DesktopLayoutWin32]::LOGPIXELSX)
                if ($val -gt 0) { $dpi = $val }
            }
            finally {
                [void][DesktopLayoutWin32]::ReleaseDC([IntPtr]::Zero, $hdc)
            }
        }
    }
    catch {
        # 取得失敗時は既定値 96 DPI (100%) を使用
    }

    $scalePercent = [int][Math]::Round(($dpi / 96.0) * 100)
    return [PSCustomObject]@{
        Width        = $res.Width
        Height       = $res.Height
        Dpi          = $dpi
        ScalePercent = $scalePercent
    }
}

function Disable-DesktopAutoArrange {
    <#
    .SYNOPSIS
        デスクトップの「アイコンの自動整列 (Auto Arrange)」がONの場合にOFFへ切り替える
    .DESCRIPTION
        制御できない環境でも例外で終了せず、状態オブジェクトを返す。
    #>
    param(
        [Parameter(Mandatory = $true)]
        [IntPtr]$ListViewHandle
    )

    try {
        $style = [DesktopLayoutWin32]::GetWindowLong($ListViewHandle, [DesktopLayoutWin32]::GWL_STYLE)
        $isAutoArrange = (($style -band [DesktopLayoutWin32]::LVS_AUTOARRANGE) -ne 0)

        if (-not $isAutoArrange) {
            return [PSCustomObject]@{
                Changed = $false
                Success = $true
                Message = "アイコンの自動整列は既に OFF です。"
            }
        }

        $newStyle = $style -band (-bnot [DesktopLayoutWin32]::LVS_AUTOARRANGE)
        [void][DesktopLayoutWin32]::SetWindowLong($ListViewHandle, [DesktopLayoutWin32]::GWL_STYLE, $newStyle)

        # レジストリ側の FFlags (FWF_AUTOARRANGE = 0x1) も可能であれば更新
        try {
            $regPath = "HKCU:\Software\Microsoft\Windows\Shell\Bags\1\Desktop"
            if (Test-Path -LiteralPath $regPath) {
                $fflags = (Get-ItemProperty -LiteralPath $regPath -Name "FFlags" -ErrorAction SilentlyContinue).FFlags
                if ($null -ne $fflags) {
                    $newFlags = ([int]$fflags) -band (-bnot 1)
                    Set-ItemProperty -LiteralPath $regPath -Name "FFlags" -Value $newFlags -ErrorAction SilentlyContinue
                }
            }
        }
        catch {
            # レジストリ更新失敗は無視（スタイル変更が主目的）
        }

        $verifyStyle = [DesktopLayoutWin32]::GetWindowLong($ListViewHandle, [DesktopLayoutWin32]::GWL_STYLE)
        $stillOn = (($verifyStyle -band [DesktopLayoutWin32]::LVS_AUTOARRANGE) -ne 0)
        if ($stillOn) {
            return [PSCustomObject]@{
                Changed = $false
                Success = $false
                Message = "自動整列の自動OFFに失敗しました。デスクトップ右クリック → [表示] → [アイコンの自動整列] を手動でOFFにしてください。"
            }
        }

        return [PSCustomObject]@{
            Changed = $true
            Success = $true
            Message = "デスクトップの「アイコンの自動整列」を自動で OFF に切り替えました。"
        }
    }
    catch {
        return [PSCustomObject]@{
            Changed = $false
            Success = $false
            Message = "自動整列の確認/変更中に例外が発生しました: $($_.Exception.Message)。手動で [アイコンの自動整列] が OFF であることを確認してください。"
        }
    }
}
