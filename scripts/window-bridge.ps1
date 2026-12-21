param(
  [string]$Marker,
  [int]$HostPid,
  [Parameter(Mandatory = $true)][string]$StatePath,
  [string]$BindingsPath,
  [switch]$Recover
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)

Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -TypeDefinition @'
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public static class CodexWindowBridge {
  public delegate bool EnumCallback(IntPtr hwnd, IntPtr data);
  public sealed class InputReader {
    private readonly ConcurrentQueue<string> lines = new ConcurrentQueue<string>();
    private volatile bool closed;
    public bool Closed { get { return closed; } }
    public InputReader() {
      var thread = new Thread(() => {
        try {
          string line;
          while ((line = Console.In.ReadLine()) != null) lines.Enqueue(line);
        } finally { closed = true; }
      });
      thread.IsBackground = true;
      thread.Start();
    }
    public bool TryRead(out string line) { return lines.TryDequeue(out line); }
  }
  [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X, Y; }
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
  [StructLayout(LayoutKind.Sequential)] public struct PLACEMENT {
    public int Length, Flags, ShowCmd;
    public POINT MinPosition, MaxPosition;
    public RECT NormalPosition;
  }
  [DllImport("user32.dll")] private static extern bool EnumWindows(EnumCallback callback, IntPtr data);
  [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr hwnd);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hwnd);
  [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hwnd);
  [DllImport("user32.dll")] public static extern bool IsZoomed(IntPtr hwnd);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern IntPtr GetWindow(IntPtr hwnd, uint command);
  [DllImport("user32.dll", EntryPoint="GetWindowLongPtrW", SetLastError=true)] public static extern IntPtr GetWindowLongPtr(IntPtr hwnd, int index);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint processId);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] private static extern int GetClassName(IntPtr hwnd, StringBuilder name, int count);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hwnd, out RECT rect);
  [DllImport("user32.dll", SetLastError=true)] public static extern bool GetWindowPlacement(IntPtr hwnd, ref PLACEMENT placement);
  [DllImport("user32.dll", SetLastError=true)] public static extern bool SetWindowPlacement(IntPtr hwnd, ref PLACEMENT placement);
  [DllImport("user32.dll", SetLastError=true)] public static extern bool SetWindowPos(IntPtr hwnd, IntPtr after, int x, int y, int width, int height, uint flags);
  [DllImport("user32.dll")] public static extern bool ShowWindowAsync(IntPtr hwnd, int command);
  [DllImport("user32.dll", SetLastError=true)] public static extern bool SetProcessDpiAwarenessContext(IntPtr context);

  public static IntPtr[] Windows() {
    var windows = new List<IntPtr>();
    EnumWindows((hwnd, data) => { if (IsWindowVisible(hwnd)) windows.Add(hwnd); return true; }, IntPtr.Zero);
    return windows.ToArray();
  }
  public static uint ProcessId(IntPtr hwnd) { uint id; GetWindowThreadProcessId(hwnd, out id); return id; }
  public static string ClassName(IntPtr hwnd) { var name = new StringBuilder(256); GetClassName(hwnd, name, name.Capacity); return name.ToString(); }
  public static bool IsOwnedBy(IntPtr window, IntPtr target) {
    for (int i = 0; window != IntPtr.Zero && i < 16; i++) {
      if (window == target) return true;
      window = GetWindow(window, 4);
    }
    return false;
  }
  public static bool IsAbove(IntPtr window, IntPtr other) {
    for (IntPtr current = GetWindow(other, 3); current != IntPtr.Zero; current = GetWindow(current, 3)) {
      if (current == window) return true;
    }
    return false;
  }
}
'@

try { [void][CodexWindowBridge]::SetProcessDpiAwarenessContext([IntPtr](-4)) } catch {}

function Write-BridgeEvent([string]$Type, [string]$Message) {
  [Console]::Out.WriteLine((@{ type = $Type; message = $Message } | ConvertTo-Json -Compress))
  [Console]::Out.Flush()
}

function Read-SavedWindow([string]$RecordPath) {
  if (-not (Test-Path -LiteralPath $RecordPath)) { return $null }
  return (Get-Content -Raw -LiteralPath $RecordPath | ConvertFrom-Json)
}

function Write-SavedWindow([string]$RecordPath, $Saved) {
  [void][System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($RecordPath))
  $temporaryPath = "$RecordPath.$PID.tmp"
  try {
    $json = $Saved | ConvertTo-Json -Depth 5 -Compress
    [System.IO.File]::WriteAllText($temporaryPath, $json, (New-Object System.Text.UTF8Encoding($false)))
    [System.IO.File]::Move($temporaryPath, $RecordPath)
  } finally {
    if (Test-Path -LiteralPath $temporaryPath) { Remove-Item -LiteralPath $temporaryPath -Force }
  }
}

function Test-SavedOwnerAlive($Saved) {
  if (-not $Saved -or -not $Saved.ownerProcessId -or -not $Saved.ownerStartTicks) { return $false }
  $process = Get-Process -Id ([int]$Saved.ownerProcessId) -ErrorAction SilentlyContinue
  if (-not $process) { return $false }
  try {
    return $process.StartTime.ToUniversalTime().Ticks -eq [long]$Saved.ownerStartTicks
  } catch { return $true }
}

function Restore-SavedWindow([string]$RecordPath, $Saved) {
  if (-not $Saved) { return }
  $window = [IntPtr][long]$saved.handle
  $valid = [CodexWindowBridge]::IsWindow($window) -and
    ([CodexWindowBridge]::ProcessId($window) -eq [uint32]$saved.processId)
  if ($valid) {
    try {
      $process = Get-Process -Id $saved.processId -ErrorAction Stop
      $valid = $process.StartTime.ToUniversalTime().Ticks -eq [long]$saved.startTicks
    } catch { $valid = $false }
  }
  if ($valid) {
    $placement = New-Object CodexWindowBridge+PLACEMENT
    $placement.Length = [System.Runtime.InteropServices.Marshal]::SizeOf([type][CodexWindowBridge+PLACEMENT])
    $placement.Flags = [int]$saved.placement.Flags
    $placement.ShowCmd = [int]$saved.placement.ShowCmd
    $minPosition = New-Object CodexWindowBridge+POINT
    $minPosition.X = [int]$saved.placement.MinPosition.X
    $minPosition.Y = [int]$saved.placement.MinPosition.Y
    $placement.MinPosition = $minPosition
    $maxPosition = New-Object CodexWindowBridge+POINT
    $maxPosition.X = [int]$saved.placement.MaxPosition.X
    $maxPosition.Y = [int]$saved.placement.MaxPosition.Y
    $placement.MaxPosition = $maxPosition
    $normalPosition = New-Object CodexWindowBridge+RECT
    $normalPosition.Left = [int]$saved.placement.NormalPosition.Left
    $normalPosition.Top = [int]$saved.placement.NormalPosition.Top
    $normalPosition.Right = [int]$saved.placement.NormalPosition.Right
    $normalPosition.Bottom = [int]$saved.placement.NormalPosition.Bottom
    $placement.NormalPosition = $normalPosition
    if (-not [CodexWindowBridge]::SetWindowPlacement($window, [ref]$placement)) {
      throw "无法恢复 Codex 窗口（Windows 错误 $([System.Runtime.InteropServices.Marshal]::GetLastWin32Error())）。"
    }
    if ($placement.ShowCmd -notin @(2, 6, 7, 11) -and
        (-not [CodexWindowBridge]::IsWindowVisible($window) -or [CodexWindowBridge]::IsIconic($window))) {
      [void][CodexWindowBridge]::ShowWindowAsync($window, 9)
      for ($attempt = 0; $attempt -lt 10 -and (-not [CodexWindowBridge]::IsWindowVisible($window) -or [CodexWindowBridge]::IsIconic($window)); $attempt++) {
        Start-Sleep -Milliseconds 100
      }
      if (-not [CodexWindowBridge]::IsWindowVisible($window) -or [CodexWindowBridge]::IsIconic($window)) {
        throw 'Codex 窗口暂时无法显示，已保留恢复信息。'
      }
      if (-not [CodexWindowBridge]::SetWindowPlacement($window, [ref]$placement)) {
        throw '无法恢复 Codex 窗口的原始位置，已保留恢复信息。'
      }
    }
    $zOrder = if ($saved.wasTopmost) { [IntPtr](-1) } else { [IntPtr](-2) }
    if (-not [CodexWindowBridge]::SetWindowPos($window, $zOrder, 0, 0, 0, 0, 0x0013)) {
      throw '无法恢复 Codex 窗口的原始层级，已保留恢复信息。'
    }
  }
  Remove-Item -LiteralPath $RecordPath -Force
}

function Find-CodexWindows {
  $processes = @{}
  foreach ($window in [CodexWindowBridge]::Windows()) {
    if ([CodexWindowBridge]::ClassName($window) -ne 'Chrome_WidgetWin_1') { continue }
    if ([CodexWindowBridge]::GetWindow($window, 4) -ne [IntPtr]::Zero) { continue }
    $processId = [int][CodexWindowBridge]::ProcessId($window)
    if (-not $processes.ContainsKey($processId)) {
      try {
        $process = Get-Process -Id $processId -ErrorAction Stop
        $info = $process.MainModule.FileVersionInfo
        $processes[$processId] = if ($info.ProductName -eq 'Codex' -and $info.CompanyName -like 'OpenAI*') { $process } else { $false }
      } catch { $processes[$processId] = $false }
    }
    if (-not $processes[$processId]) { continue }
    $rect = New-Object CodexWindowBridge+RECT
    if ([CodexWindowBridge]::GetWindowRect($window, [ref]$rect) -and (($rect.Right - $rect.Left) -ge 200) -and (($rect.Bottom - $rect.Top) -ge 150)) {
      @{ window = $window; process = $processes[$processId] }
    }
  }
}

function Restore-LegacyWindow {
  $saved = Read-SavedWindow $StatePath
  if (Test-SavedOwnerAlive $saved) {
    throw '旧版窗口助手仍在运行，请重新加载已打开的 VS Code 窗口。'
  }
  Restore-SavedWindow $StatePath $saved
}

function Restore-AbandonedWindows([string]$OwnerMarker) {
  if (-not (Test-Path -LiteralPath $BindingsPath)) { return }
  foreach ($file in Get-ChildItem -LiteralPath $BindingsPath -Filter 'window-*.json' -File) {
    $saved = Read-SavedWindow $file.FullName
    if ($saved -and (-not $OwnerMarker -or $saved.ownerMarker -eq $OwnerMarker) -and
        -not (Test-SavedOwnerAlive $saved)) {
      Restore-SavedWindow $file.FullName $saved
    }
  }
}

function Reserve-CodexWindow {
  Restore-LegacyWindow
  foreach ($target in Find-CodexWindows) {
    $window = $target.window
    $recordPath = Join-Path $BindingsPath "window-$($window.ToInt64()).json"
    $saved = Read-SavedWindow $recordPath
    if (Test-SavedOwnerAlive $saved) { continue }
    Restore-SavedWindow $recordPath $saved

    $placement = New-Object CodexWindowBridge+PLACEMENT
    $placement.Length = [System.Runtime.InteropServices.Marshal]::SizeOf([type][CodexWindowBridge+PLACEMENT])
    try { $targetStartTicks = $target.process.StartTime.ToUniversalTime().Ticks } catch { continue }
    if ([CodexWindowBridge]::ProcessId($window) -ne $target.process.Id -or
        -not [CodexWindowBridge]::GetWindowPlacement($window, [ref]$placement)) { continue }
    $saved = @{
      handle = $window.ToInt64()
      processId = $target.process.Id
      startTicks = $targetStartTicks
      wasTopmost = (([CodexWindowBridge]::GetWindowLongPtr($window, -20).ToInt64() -band 0x8) -ne 0)
      placement = $placement
      ownerMarker = $Marker
      ownerProcessId = $PID
      ownerStartTicks = $bridgeStartTicks
    }
    Write-SavedWindow $recordPath $saved
    return @{ window = $window; process = $target.process; recordPath = $recordPath; saved = $saved }
  }
}

function Find-HostDocument([string]$Name) {
  $condition = [System.Windows.Automation.PropertyCondition]::new(
    [System.Windows.Automation.AutomationElement]::NameProperty, $Name
  )
  foreach ($window in [CodexWindowBridge]::Windows()) {
    $processId = [int][CodexWindowBridge]::ProcessId($window)
    try {
      $process = Get-Process -Id $processId -ErrorAction Stop
      if ($process.ProcessName -notin @('Code', 'Code - Insiders')) { continue }
      $root = [System.Windows.Automation.AutomationElement]::FromHandle($window)
      $element = $root.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $condition)
      while ($element) {
        $current = $element.Current
        if ($current.ControlType -eq [System.Windows.Automation.ControlType]::Document -and $current.Name -eq 'Codex 桌面') {
          return @{ window = $window; document = $element }
        }
        $element = [System.Windows.Automation.TreeWalker]::ControlViewWalker.GetParent($element)
      }
    } catch {}
  }
  return $null
}

$mutex = New-Object System.Threading.Mutex($false, 'Local\CodexDesktopInVSCode')
$hasLock = $false
$exitCode = 0
$binding = $null
try {
  $bridgeProcess = Get-Process -Id $PID
  $bridgeStartTicks = $bridgeProcess.StartTime.ToUniversalTime().Ticks
  if (-not $BindingsPath) {
    $BindingsPath = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) "CodexDesktopInVSCode\bindings\$($bridgeProcess.SessionId)"
  }
  if ($Recover) {
    try { $hasLock = $mutex.WaitOne(3000) } catch [System.Threading.AbandonedMutexException] { $hasLock = $true }
    if (-not $hasLock) { throw 'Codex 窗口正在连接，请稍后重试恢复。' }
    Restore-AbandonedWindows $Marker
    if (-not $Marker) { Restore-LegacyWindow }
    return
  }
  if (-not $Marker -or $HostPid -le 0) { throw '窗口助手缺少必要参数。' }
  $hostProcess = Get-Process -Id $HostPid -ErrorAction Stop
  $hostDocument = $null
  $visible = $false
  $behindHost = $false
  $reportedWaiting = $false
  $nextWindowSearch = [DateTime]::MinValue
  $waitingSince = [DateTime]::UtcNow
  $reader = New-Object CodexWindowBridge+InputReader
  $running = $true
  Write-BridgeEvent 'status' '正在定位 VS Code 编辑区……'

  while ($running -and -not $hostProcess.HasExited) {
    $line = $null
    while ($reader.TryRead([ref]$line)) {
      $message = $line | ConvertFrom-Json
      if ($message.type -eq 'stop') { $running = $false; break }
      if ($message.type -eq 'visibility') {
        if (-not $visible -and [bool]$message.visible) { $waitingSince = [DateTime]::UtcNow }
        $visible = [bool]$message.visible
      }
    }
    if (-not $running -or $reader.Closed) { break }
    if ($binding -and ($binding.process.HasExited -or
        [CodexWindowBridge]::ProcessId($binding.window) -ne $binding.process.Id)) {
      throw '此 VS Code 窗口绑定的 Codex 已关闭。请打开 Codex 后重新连接。'
    }
    if (-not $hostDocument -and $visible) {
      $hostDocument = Find-HostDocument $Marker
      if (-not $hostDocument -and ([DateTime]::UtcNow - $waitingSince).TotalSeconds -gt 20) {
        throw '无法定位 VS Code 编辑区，请关闭面板后重新打开。'
      }
    }
    if ($hostDocument) {
      $hostWindow = $hostDocument.window
      if (-not [CodexWindowBridge]::IsWindow($hostWindow)) { break }
      $foreground = [CodexWindowBridge]::GetForegroundWindow()
      $hostActive = $visible -and -not [CodexWindowBridge]::IsIconic($hostWindow) -and
        [CodexWindowBridge]::IsOwnedBy($foreground, $hostWindow)
      $targetActive = $binding -and $visible -and -not [CodexWindowBridge]::IsIconic($hostWindow) -and
        [CodexWindowBridge]::IsOwnedBy($foreground, $binding.window)
      $bounds = $null
      if ($hostActive -or $targetActive) {
        try { $bounds = $hostDocument.document.Current.BoundingRectangle } catch {
          $hostDocument = Find-HostDocument $Marker
          if (-not $hostDocument) {
            $waitingSince = [DateTime]::UtcNow
          }
        }
      }

      if ($bounds -and $bounds.Width -ge 100 -and $bounds.Height -ge 100) {
        if (-not $binding -and [DateTime]::UtcNow -ge $nextWindowSearch) {
          try { $hasLock = $mutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $hasLock = $true }
          if ($hasLock) {
            try { $binding = Reserve-CodexWindow } finally {
              $mutex.ReleaseMutex()
              $hasLock = $false
            }
            $nextWindowSearch = [DateTime]::UtcNow.AddSeconds(1)
            if ($binding) {
              Write-BridgeEvent 'status' '已连接此 VS Code 窗口的 Codex。'
            } elseif (-not $reportedWaiting) {
              Write-BridgeEvent 'status' '正在等待可用的 Codex 窗口。请在 Codex 中打开另一个窗口，然后切回此标签。'
              $reportedWaiting = $true
            }
          }
        }
        if ($binding) {
          $targetWindow = $binding.window
          if ([CodexWindowBridge]::IsIconic($targetWindow) -or [CodexWindowBridge]::IsZoomed($targetWindow)) {
            [void][CodexWindowBridge]::ShowWindowAsync($targetWindow, 9)
            Start-Sleep -Milliseconds 200
          }
          $needsRaise = $behindHost -or -not [CodexWindowBridge]::IsAbove($targetWindow, $hostWindow)
          $order = if ($needsRaise) { [IntPtr](-1) } else { [IntPtr]::Zero }
          $flags = if ($needsRaise) { 0x0050 } else { 0x0054 }
          if (-not [CodexWindowBridge]::SetWindowPos($targetWindow, $order, [int]$bounds.Left, [int]$bounds.Top, [int]$bounds.Width, [int]$bounds.Height, $flags)) {
            throw "无法定位 Codex 窗口（Windows 错误 $([System.Runtime.InteropServices.Marshal]::GetLastWin32Error())）。"
          }
          if ($needsRaise -and -not [CodexWindowBridge]::SetWindowPos($targetWindow, [IntPtr](-2), 0, 0, 0, 0, 0x0013)) {
            throw '无法还原 Codex 窗口的临时置顶状态。'
          }
          $behindHost = $false
        }
      } elseif ($binding -and -not $behindHost) {
        if (-not [CodexWindowBridge]::SetWindowPos($binding.window, $hostWindow, 0, 0, 0, 0, 0x0013)) {
          throw "无法调整 Codex 窗口层级（Windows 错误 $([System.Runtime.InteropServices.Marshal]::GetLastWin32Error())）。"
        }
        $behindHost = $true
      }
    }
    Start-Sleep -Milliseconds 200
  }
} catch {
  $exitCode = 1
  Write-BridgeEvent 'error' $_.Exception.Message
} finally {
  if ($binding -and -not $hasLock) {
    try { $hasLock = $mutex.WaitOne(3000) } catch [System.Threading.AbandonedMutexException] { $hasLock = $true }
    if (-not $hasLock) {
      $exitCode = 1
      try { Write-BridgeEvent 'error' '无法取得窗口恢复锁，请稍后运行恢复命令。' } catch {}
    }
  }
  if ($hasLock) {
    try {
      if ($binding) { Restore-SavedWindow $binding.recordPath $binding.saved }
    } catch { $exitCode = 1; Write-BridgeEvent 'error' $_.Exception.Message }
    $mutex.ReleaseMutex()
  }
  $mutex.Dispose()
}
if ($exitCode -ne 0) { exit $exitCode }
