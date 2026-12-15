param(
  [string]$Marker,
  [int]$HostPid,
  [Parameter(Mandatory = $true)][string]$StatePath,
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
  public static bool BelongsTo(IntPtr window, IntPtr target) {
    if (window == IntPtr.Zero) return false;
    uint targetPid = ProcessId(target);
    for (int i = 0; window != IntPtr.Zero && i < 16; i++) {
      if (window == target || ProcessId(window) == targetPid) return true;
      window = GetWindow(window, 4); // GW_OWNER
    }
    return false;
  }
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

function Read-SavedWindow {
  if (-not (Test-Path -LiteralPath $StatePath)) { return $null }
  return (Get-Content -Raw -LiteralPath $StatePath | ConvertFrom-Json)
}

function Write-SavedWindow($Saved) {
  $writeId = [guid]::NewGuid().ToString('N')
  $temporaryPath = "$StatePath.$PID.$writeId.tmp"
  $backupPath = "$StatePath.$PID.$writeId.bak"
  try {
    $json = $Saved | ConvertTo-Json -Depth 5 -Compress
    [System.IO.File]::WriteAllText($temporaryPath, $json, (New-Object System.Text.UTF8Encoding($false)))
    if (Test-Path -LiteralPath $StatePath) {
      [System.IO.File]::Replace($temporaryPath, $StatePath, $backupPath)
    } else {
      [System.IO.File]::Move($temporaryPath, $StatePath)
    }
  } finally {
    if (Test-Path -LiteralPath $temporaryPath) { Remove-Item -LiteralPath $temporaryPath -Force }
    if (Test-Path -LiteralPath $backupPath) { Remove-Item -LiteralPath $backupPath -Force }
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

function Restore-SavedWindow {
  $saved = Read-SavedWindow
  if (-not $saved) { return }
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
  Remove-Item -LiteralPath $StatePath -Force
}

function Find-CodexWindow {
  $candidateWindows = @()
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
      $candidateWindows += @{ window = $window; process = $processes[$processId] }
    }
  }
  if ($candidateWindows.Count -eq 0) { throw '没有找到运行中的 Codex 桌面窗口。请先打开 Codex，然后点击“重新连接”。' }
  if ($candidateWindows.Count -gt 1) { throw '检测到多个 Codex 主窗口；当前版本只能连接一个主窗口。' }
  return $candidateWindows[0]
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
try {
  if ($Recover) {
    try { $hasLock = $mutex.WaitOne(3000) } catch [System.Threading.AbandonedMutexException] { $hasLock = $true }
    if (-not $hasLock) { throw 'Codex 窗口正在切换，请稍后重试恢复。' }
    $saved = Read-SavedWindow
    if (Test-SavedOwnerAlive $saved) { throw 'Codex 仍由另一个 VS Code 窗口管理，请先关闭其 Codex 标签。' }
    Restore-SavedWindow
    return
  }
  if (-not $Marker -or $HostPid -le 0) { throw '窗口助手缺少必要参数。' }
  $hostProcess = Get-Process -Id $HostPid -ErrorAction Stop
  $bridgeStartTicks = (Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks
  $target = Find-CodexWindow
  $targetWindow = $target.window
  $targetProcess = $target.process
  $targetStartTicks = $targetProcess.StartTime.ToUniversalTime().Ticks
  $hostDocument = $null
  $visible = $true
  $connected = $false
  $behindHost = $false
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
    if (-not [CodexWindowBridge]::IsWindow($targetWindow)) { throw 'Codex 窗口已关闭。' }
    if (-not $hostDocument -and $visible) {
      $hostDocument = Find-HostDocument $Marker
      if (-not $hostDocument -and ([DateTime]::UtcNow - $waitingSince).TotalSeconds -gt 20) {
        throw '无法定位 VS Code 编辑区，请关闭面板后重新打开。'
      }
    }
    if ($hostDocument -and -not $connected) {
      $connected = $true
      Write-BridgeEvent 'status' '已连接 Codex。切换 VS Code 窗口时会自动转移。'
    }
    if ($connected -and $hostDocument) {
      $hostWindow = $hostDocument.window
      if (-not [CodexWindowBridge]::IsWindow($hostWindow)) { break }
      $foreground = [CodexWindowBridge]::GetForegroundWindow()
      $candidateActive = $visible -and -not [CodexWindowBridge]::IsIconic($hostWindow) -and
        ([CodexWindowBridge]::IsOwnedBy($foreground, $hostWindow) -or [CodexWindowBridge]::BelongsTo($foreground, $targetWindow))
      $bounds = $null
      if ($candidateActive) {
        try { $bounds = $hostDocument.document.Current.BoundingRectangle } catch {
          $hostDocument = Find-HostDocument $Marker
          if (-not $hostDocument) {
            $waitingSince = [DateTime]::UtcNow
          }
        }
      }

      try { $hasLock = $mutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $hasLock = $true }
      if ($hasLock) {
        try {
          $saved = Read-SavedWindow
          if ($saved -and ([long]$saved.handle -ne $targetWindow.ToInt64() -or
              [int]$saved.processId -ne $targetProcess.Id -or [long]$saved.startTicks -ne $targetStartTicks)) {
            if (Test-SavedOwnerAlive $saved) { throw '另一个 VS Code 窗口正在管理不同的 Codex 窗口。' }
            Restore-SavedWindow
            $saved = $null
          }
          $foreground = [CodexWindowBridge]::GetForegroundWindow()
          $hostActive = $visible -and -not [CodexWindowBridge]::IsIconic($hostWindow) -and
            [CodexWindowBridge]::IsOwnedBy($foreground, $hostWindow)
          $ownsWindow = $saved -and $saved.ownerMarker -eq $Marker -and [int]$saved.ownerProcessId -eq $PID
          $targetActive = $visible -and $ownsWindow -and [CodexWindowBridge]::BelongsTo($foreground, $targetWindow)

          if (($hostActive -or $targetActive) -and $bounds -and $bounds.Width -ge 100 -and $bounds.Height -ge 100) {
            if (-not $saved) {
              $placement = New-Object CodexWindowBridge+PLACEMENT
              $placement.Length = [System.Runtime.InteropServices.Marshal]::SizeOf([type][CodexWindowBridge+PLACEMENT])
              if (-not [CodexWindowBridge]::GetWindowPlacement($targetWindow, [ref]$placement)) { throw '无法读取 Codex 窗口位置。' }
              $saved = [PSCustomObject]@{
                handle = $targetWindow.ToInt64()
                processId = $targetProcess.Id
                startTicks = $targetStartTicks
                wasTopmost = (([CodexWindowBridge]::GetWindowLongPtr($targetWindow, -20).ToInt64() -band 0x8) -ne 0)
                placement = $placement
                ownerMarker = $Marker
                ownerProcessId = $PID
                ownerStartTicks = $bridgeStartTicks
              }
              Write-SavedWindow $saved
            } elseif (-not $ownsWindow -and $hostActive) {
              $saved | Add-Member -MemberType NoteProperty -Name ownerMarker -Value $Marker -Force
              $saved | Add-Member -MemberType NoteProperty -Name ownerProcessId -Value $PID -Force
              $saved | Add-Member -MemberType NoteProperty -Name ownerStartTicks -Value $bridgeStartTicks -Force
              Write-SavedWindow $saved
              $behindHost = $false
            }
            if ([CodexWindowBridge]::IsIconic($targetWindow) -or [CodexWindowBridge]::IsZoomed($targetWindow)) {
              [void][CodexWindowBridge]::ShowWindowAsync($targetWindow, 9)
              Start-Sleep -Milliseconds 200
            }
            $needsRaise = -not [CodexWindowBridge]::IsAbove($targetWindow, $hostWindow)
            $order = if ($needsRaise) { [IntPtr](-1) } else { [IntPtr]::Zero }
            if (-not [CodexWindowBridge]::SetWindowPos($targetWindow, $order, [int]$bounds.Left, [int]$bounds.Top, [int]$bounds.Width, [int]$bounds.Height, 0x0050)) {
              throw "无法定位 Codex 窗口（Windows 错误 $([System.Runtime.InteropServices.Marshal]::GetLastWin32Error())）。"
            }
            if ($needsRaise -and -not [CodexWindowBridge]::SetWindowPos($targetWindow, [IntPtr](-2), 0, 0, 0, 0, 0x0013)) {
              throw '无法还原 Codex 窗口的临时置顶状态。'
            }
            $behindHost = $false
          } elseif ($ownsWindow -and -not $behindHost) {
            if (-not [CodexWindowBridge]::SetWindowPos($targetWindow, $hostWindow, 0, 0, 0, 0, 0x0013)) {
              throw "无法调整 Codex 窗口层级（Windows 错误 $([System.Runtime.InteropServices.Marshal]::GetLastWin32Error())）。"
            }
            $behindHost = $true
          }
        } finally {
          $mutex.ReleaseMutex()
          $hasLock = $false
        }
      }
    }
    Start-Sleep -Milliseconds 200
  }
} catch {
  $exitCode = 1
  Write-BridgeEvent 'error' $_.Exception.Message
} finally {
  if (-not $Recover -and -not $hasLock) {
    try { $hasLock = $mutex.WaitOne(3000) } catch [System.Threading.AbandonedMutexException] { $hasLock = $true }
    if (-not $hasLock) {
      $exitCode = 1
      try { Write-BridgeEvent 'error' '无法取得窗口恢复锁，请稍后运行恢复命令。' } catch {}
    }
  }
  if ($hasLock) {
    try {
      if (-not $Recover) {
        $saved = Read-SavedWindow
        if ($saved -and (($saved.ownerMarker -eq $Marker -and [int]$saved.ownerProcessId -eq $PID) -or
            -not (Test-SavedOwnerAlive $saved))) {
          Restore-SavedWindow
        }
      }
    } catch { $exitCode = 1; Write-BridgeEvent 'error' $_.Exception.Message }
    $mutex.ReleaseMutex()
  }
  $mutex.Dispose()
}
if ($exitCode -ne 0) { exit $exitCode }
