# dsh-screenshot-cam - Windows snipping helper.
#
# One run, one screenshot:
#   1. hide the DSH main window (only when it is currently normal/visible),
#   2. invoke the native Windows snipping overlay (ms-screenclip:),
#   3. wait until the overlay produces a clipboard image, or is cancelled,
#   4. save the image as PNG into -OutDir, clear the system clipboard,
#   5. restore and focus DSH again (also on error / cancel / timeout),
#   6. print exactly one JSON line on stdout.
#
# Kept ASCII-only on purpose: Windows PowerShell 5.1 misreads BOM-less UTF-8
# scripts containing non-ASCII text.
param(
  [Parameter(Mandatory = $true)][string]$OutDir,
  [int]$TimeoutSeconds = 120,
  [int]$ParentPid = 0,
  [int]$SettleMs = 320,
  [string]$ResultFile = ''
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;

public static class DshShotCamNative {
  public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc cb, IntPtr lParam);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr hWnd);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowTextLength(IntPtr hWnd);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowText(IntPtr hWnd, StringBuilder sb, int max);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassName(IntPtr hWnd, StringBuilder sb, int max);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int cmd);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT r);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern uint GetCurrentThreadId();
  [DllImport("user32.dll")] public static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool attach);
  [DllImport("user32.dll")] public static extern IntPtr SetFocus(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
  [DllImport("user32.dll")] public static extern uint GetClipboardSequenceNumber();
  [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);

  public struct RECT { public int Left, Top, Right, Bottom; }

  private static string TitleOf(IntPtr h) {
    int len = GetWindowTextLength(h);
    if (len <= 0) return "";
    StringBuilder sb = new StringBuilder(len + 1);
    GetWindowText(h, sb, sb.Capacity);
    return sb.ToString();
  }

  private static string ClassOf(IntPtr h) {
    StringBuilder sb = new StringBuilder(256);
    GetClassName(h, sb, sb.Capacity);
    return sb.ToString();
  }

  private static bool IsOverlayClass(string cls) {
    return cls == "SnipOverlayRootWindow"
      || cls == "SnipOverlayWindow"
      || cls == "ScreenClippingHostWindow";
  }

  private static int Score(IntPtr h, uint ownerPid, int targetPid, string titleHint) {
    string title = TitleOf(h);
    string cls = ClassOf(h);
    bool mine = targetPid > 0 && (int)ownerPid == targetPid;
    bool hint = title.Length > 0 && title.IndexOf(titleHint, StringComparison.OrdinalIgnoreCase) >= 0;
    if (!mine && !hint) return -1;
    if (cls == "IME" || cls == "MSCTFIME UI" || cls == "OleDdeWndClass"
      || cls == "Base_PowerMessageWindow" || cls == "Electron_NotifyIconHostWindow")
      return -1;
    int score = 0;
    if (hint) score += 20;
    if (mine) score += 8;
    if (cls == "Chrome_WidgetWin_1") score += 10;
    if (IsWindowVisible(h)) score += 3;
    if (IsIconic(h)) score += 1;
    if (title.Length > 0) score += 2;
    RECT r;
    if (GetWindowRect(h, out r)) {
      long w = (long)r.Right - r.Left;
      long hh = (long)r.Bottom - r.Top;
      if (w > 0 && hh > 0) score += 1;
    }
    return score;
  }

  public static IntPtr FindMainWindow(int targetPid, string titleHint) {
    IntPtr best = IntPtr.Zero;
    int bestScore = -1;
    EnumWindows((h, l) => {
      uint pid;
      GetWindowThreadProcessId(h, out pid);
      int s = Score(h, pid, targetPid, titleHint);
      if (s > bestScore) { bestScore = s; best = h; }
      return true;
    }, IntPtr.Zero);
    return bestScore > 0 ? best : IntPtr.Zero;
  }

  public static string StateOf(IntPtr h) {
    if (h == IntPtr.Zero || !IsWindow(h)) return "none";
    if (!IsWindowVisible(h)) return "hidden";
    if (IsIconic(h)) return "minimized";
    return "normal";
  }

  public static void RestoreAndFocus(IntPtr h) {
    if (h == IntPtr.Zero) return;
    ShowWindow(h, 9);   // SW_RESTORE
    ShowWindow(h, 5);   // SW_SHOW
    BringWindowToTop(h);
    SetForegroundWindow(h);
    if (GetForegroundWindow() != h) {
      uint dummy;
      uint fgThread = GetWindowThreadProcessId(GetForegroundWindow(), out dummy);
      uint targetThread = GetWindowThreadProcessId(h, out dummy);
      uint cur = GetCurrentThreadId();
      AttachThreadInput(cur, fgThread, true);
      AttachThreadInput(cur, targetThread, true);
      BringWindowToTop(h);
      SetForegroundWindow(h);
      SetFocus(h);
      AttachThreadInput(cur, targetThread, false);
      AttachThreadInput(cur, fgThread, false);
    }
    if (GetForegroundWindow() != h) {
      // Alt tap releases the foreground lock on most desktop builds.
      keybd_event(0x12, 0, 0, UIntPtr.Zero);
      keybd_event(0x12, 0, 2, UIntPtr.Zero);
      SetForegroundWindow(h);
    }
  }

  // True while the Windows snipping overlay is on screen.
  // Primary signal: the overlay window class (language independent).
  // Fallback for older builds: a visible snipping-tool process not running before the trigger.
  public static bool FindOverlayWindow(string beforePids) {
    bool found = false;
    EnumWindows((h, l) => {
      if (!IsWindowVisible(h)) return true;
      string cls = ClassOf(h);
      if (IsOverlayClass(cls)) { found = true; return false; }
      uint pid;
      GetWindowThreadProcessId(h, out pid);
      if (beforePids.IndexOf("," + pid + ",") >= 0) return true;
      try {
        string pname = System.Diagnostics.Process.GetProcessById((int)pid).ProcessName;
        if (pname == "SnippingTool" || pname == "ScreenClippingHost") {
          RECT r;
          if (GetWindowRect(h, out r) && (r.Right - r.Left) > 100 && (r.Bottom - r.Top) > 100) {
            found = true;
            return false;
          }
        }
      } catch {}
      return true;
    }, IntPtr.Zero);
    return found;
  }

  public static void CloseOverlayWindow() {
    EnumWindows((h, l) => {
      if (!IsWindowVisible(h)) return true;
      string cls = ClassOf(h);
      if (IsOverlayClass(cls)) {
        PostMessage(h, 0x0010, IntPtr.Zero, IntPtr.Zero);
        return false;
      }
      return true;
    }, IntPtr.Zero);
  }

  public static void SendWinShiftS() {
    keybd_event(0x5B, 0, 0, UIntPtr.Zero);
    keybd_event(0x10, 0, 0, UIntPtr.Zero);
    keybd_event(0x53, 0, 0, UIntPtr.Zero);
    keybd_event(0x53, 0, 2, UIntPtr.Zero);
    keybd_event(0x10, 0, 2, UIntPtr.Zero);
    keybd_event(0x5B, 0, 2, UIntPtr.Zero);
  }
}
'@

function Get-ClipboardImage {
  try {
    if ([System.Windows.Forms.Clipboard]::ContainsImage()) {
      return [System.Windows.Forms.Clipboard]::GetImage()
    }
  } catch {
    return $null
  }
  return $null
}

function Clear-ClipboardBestEffort {
  for ($i = 0; $i -lt 6; $i++) {
    try {
      [System.Windows.Forms.Clipboard]::Clear()
      return $true
    } catch {
      Start-Sleep -Milliseconds 90
    }
  }
  return $false
}

$result = $null
$hidByUs = $false
$hwnd = [IntPtr]::Zero
$captured = $false
$beforeSnipPids = ','

try {
  if (-not (Test-Path -LiteralPath $OutDir)) {
    New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
  }

  $existing = @(Get-Process -Name 'SnippingTool', 'ScreenClippingHost' -ErrorAction SilentlyContinue | ForEach-Object { $_.Id })
  $beforeSnipPids = ',' + ($existing -join ',') + ','

  $hwnd = [DshShotCamNative]::FindMainWindow($ParentPid, 'DeepSeek Harness')
  if ($hwnd -eq [IntPtr]::Zero -and $ParentPid -gt 0) {
    $hwnd = [DshShotCamNative]::FindMainWindow(0, 'DeepSeek Harness')
  }

  $stateBefore = [DshShotCamNative]::StateOf($hwnd)
  if ($stateBefore -eq 'normal') {
    [DshShotCamNative]::ShowWindow($hwnd, 0) | Out-Null   # SW_HIDE
    $hidByUs = $true
    Start-Sleep -Milliseconds ([Math]::Max(0, $SettleMs))
  }

  $seq0 = [DshShotCamNative]::GetClipboardSequenceNumber()

  $triggered = $false
  try {
    Start-Process -FilePath 'ms-screenclip:' -ErrorAction Stop | Out-Null
    $triggered = $true
  } catch { }
  if (-not $triggered) {
    try {
      Start-Process -FilePath 'explorer.exe' -ArgumentList 'ms-screenclip:' -ErrorAction Stop | Out-Null
      $triggered = $true
    } catch { }
  }
  if (-not $triggered) {
    [DshShotCamNative]::SendWinShiftS()
    $triggered = $true
  }

  $deadline = (Get-Date).AddSeconds([Math]::Max(2, $TimeoutSeconds))
  $started = Get-Date
  $overlaySeen = $false
  $overlayGoneAt = $null
  $cancelCode = $null

  while ((Get-Date) -lt $deadline) {
    Start-Sleep -Milliseconds 60
    $seq = [DshShotCamNative]::GetClipboardSequenceNumber()

    if ($seq -ne $seq0) {
      $img = Get-ClipboardImage
      if ($img -ne $null) {
        $name = 'shot-' + (Get-Date -Format 'yyyyMMdd-HHmmss-fff') + '-' + (Get-Random -Minimum 1000 -Maximum 9999) + '.png'
        $outPath = Join-Path $OutDir $name
        $img.Save($outPath, [System.Drawing.Imaging.ImageFormat]::Png)
        $width = $img.Width
        $height = $img.Height
        $img.Dispose()
        $captured = $true
        $result = @{ ok = $true; path = $outPath; width = $width; height = $height }
        break
      }
    }

    $overlayOpen = [DshShotCamNative]::FindOverlayWindow($beforeSnipPids)
    if ($overlayOpen) {
      $overlaySeen = $true
      $overlayGoneAt = $null
    } elseif ($overlaySeen) {
      if ($null -eq $overlayGoneAt) {
        $overlayGoneAt = Get-Date
      } elseif (((Get-Date) - $overlayGoneAt).TotalMilliseconds -gt 700) {
        # Grace window passed: one last look at the clipboard.
        if ([DshShotCamNative]::GetClipboardSequenceNumber() -ne $seq0) {
          $img = Get-ClipboardImage
          if ($img -ne $null) {
            $name = 'shot-' + (Get-Date -Format 'yyyyMMdd-HHmmss-fff') + '-' + (Get-Random -Minimum 1000 -Maximum 9999) + '.png'
            $outPath = Join-Path $OutDir $name
            $img.Save($outPath, [System.Drawing.Imaging.ImageFormat]::Png)
            $width = $img.Width
            $height = $img.Height
            $img.Dispose()
            $captured = $true
            $result = @{ ok = $true; path = $outPath; width = $width; height = $height }
            break
          }
        }
        $cancelCode = 'cancelled'
        break
      }
    } elseif (((Get-Date) - $started).TotalSeconds -gt 12) {
      $cancelCode = 'no-overlay'
      break
    }
  }

  if (-not $captured -and $null -eq $cancelCode) {
    $cancelCode = 'timeout'
  }

  if (-not $captured) {
    if ($cancelCode -eq 'cancelled') {
      $result = @{ ok = $false; cancelled = $true; reason = 'cancelled' }
    } elseif ($cancelCode -eq 'timeout') {
      [DshShotCamNative]::CloseOverlayWindow()
      $result = @{ ok = $false; cancelled = $true; reason = 'timeout' }
    } else {
      $result = @{ ok = $false; error = 'overlay-not-found'; message = 'Windows snipping overlay did not appear' }
    }
  }
} catch {
  $result = @{ ok = $false; error = 'script-error'; message = $_.Exception.Message }
} finally {
  if ($captured) {
    [void](Clear-ClipboardBestEffort)
  }
  if ($hidByUs -and $hwnd -ne [IntPtr]::Zero) {
    try { [DshShotCamNative]::RestoreAndFocus($hwnd) } catch { }
  }
}

if ($null -eq $result) { $result = @{ ok = $false; error = 'unknown' } }
$result['windowHidden'] = $hidByUs
$jsonLine = $result | ConvertTo-Json -Compress -Depth 4
if ($ResultFile -ne '') {
  try {
    $tmpFile = $ResultFile + '.tmp'
    [System.IO.File]::WriteAllText($tmpFile, $jsonLine, (New-Object System.Text.UTF8Encoding($false)))
    if (Test-Path -LiteralPath $ResultFile) { Remove-Item -LiteralPath $ResultFile -Force -ErrorAction SilentlyContinue }
    Move-Item -LiteralPath $tmpFile -Destination $ResultFile -Force
  } catch { }
}
[Console]::Out.WriteLine($jsonLine)
exit 0
