param(
  [Parameter(Mandatory = $true)][string]$StatusPath,
  [Parameter(Mandatory = $true)][string]$MoveSecondHostPath
)

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Windows.Forms;

public sealed class TestWindow : Form {
  protected override bool ShowWithoutActivation { get { return true; } }
  protected override CreateParams CreateParams {
    get { var value = base.CreateParams; value.ExStyle |= 0x08000080; return value; }
  }
}
public static class TestWindowNative {
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
  [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int width, int height, uint flags);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT rect);
  [DllImport("user32.dll", EntryPoint="GetWindowLongPtrW")] public static extern IntPtr GetWindowLongPtr(IntPtr h, int index);
  [DllImport("user32.dll")] private static extern IntPtr GetWindow(IntPtr h, uint command);

  public static bool IsAbove(IntPtr window, IntPtr other) {
    for (var current = GetWindow(other, 3); current != IntPtr.Zero; current = GetWindow(current, 3)) {
      if (current == window) return true;
    }
    return false;
  }
}
'@ -ReferencedAssemblies System.Windows.Forms,System.Drawing

function New-TestWindow([int]$X, [int]$Y, [int]$Width, [int]$Height) {
  $window = New-Object TestWindow
  $window.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
  $window.ShowInTaskbar = $false
  $window.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
  $window.Show()
  [void][TestWindowNative]::SetWindowPos($window.Handle, [IntPtr]::Zero, $X, $Y, $Width, $Height, 0x0050)
  return $window
}

function Get-TestRectangle($Window) {
  $rect = New-Object TestWindowNative+RECT
  [void][TestWindowNative]::GetWindowRect($Window.Handle, [ref]$rect)
  return @{ left = $rect.Left; top = $rect.Top; right = $rect.Right; bottom = $rect.Bottom }
}

function Get-TestTarget($Window, $HostWindow) {
  return @{
    handle = $Window.Handle.ToInt64()
    rect = (Get-TestRectangle $Window)
    topmost = (([TestWindowNative]::GetWindowLongPtr($Window.Handle, -20).ToInt64() -band 8) -ne 0)
    aboveHost = [TestWindowNative]::IsAbove($Window.Handle, $HostWindow.Handle)
  }
}

$firstTarget = New-TestWindow -2400 -900 500 350
$secondTarget = New-TestWindow -2400 -400 510 360
$firstWindow = New-TestWindow -1800 -900 640 420
$secondWindow = New-TestWindow -1000 -900 560 380
$secondHostMoved = $false
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 100
$timer.Add_Tick({
  if (-not $script:secondHostMoved -and (Test-Path -LiteralPath $MoveSecondHostPath)) {
    [void][TestWindowNative]::SetWindowPos($secondWindow.Handle, [IntPtr]::Zero, -1000, -400, 560, 380, 0x0014)
    $script:secondHostMoved = $true
  }
  $status = @{
    processId = $PID
    firstTarget = (Get-TestTarget $firstTarget $firstWindow)
    secondTarget = (Get-TestTarget $secondTarget $secondWindow)
    first = @{ handle = $firstWindow.Handle.ToInt64(); rect = (Get-TestRectangle $firstWindow) }
    second = @{ handle = $secondWindow.Handle.ToInt64(); rect = (Get-TestRectangle $secondWindow) }
  }
  [System.IO.File]::WriteAllText($StatusPath, ($status | ConvertTo-Json -Depth 5 -Compress))
})
$timer.Start()
[System.Windows.Forms.Application]::Run((New-Object System.Windows.Forms.ApplicationContext))
