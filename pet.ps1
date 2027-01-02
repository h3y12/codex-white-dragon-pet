param([switch]$PreviewOnly, [switch]$LocalOnly, [string]$RenderPath, [string]$StatePath, [double]$PreviewDpiScale = 1.0, [double]$PreviewPetScale = 0, [double]$PreviewFontSize = 0, [double]$PreviewPanelOpacity = 0, [string]$PreviewPlanExpiry = '')
$ErrorActionPreference = 'Stop'
trap {
 $errorMessage = $_.Exception.Message
 try { if ($script:tray) { $script:tray.Visible = $false; $script:tray.Dispose() } } catch {}
 $errorFolder = Join-Path $PSScriptRoot 'runtime'
 try {
  [IO.Directory]::CreateDirectory($errorFolder) | Out-Null
  [IO.File]::WriteAllText((Join-Path $errorFolder 'startup-error.txt'), $errorMessage, [Text.Encoding]::UTF8)
  if ($script:worker -and -not $script:worker.HasExited -and $stopPath) { [IO.File]::WriteAllText($stopPath, 'stop'); $script:worker.WaitForExit(7000) | Out-Null }
 } catch {}
 try { Add-Type -AssemblyName PresentationFramework; [Windows.MessageBox]::Show(('The desktop pet could not start.' + "`n`n" + $errorMessage + "`n`nSee runtime/startup-error.txt."), 'White Dragon Pet') | Out-Null } catch {}
 exit 1
}
# Opt this UI thread into per-monitor DPI before creating any WPF windows.
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class PetDpi {
 [DllImport("user32.dll")] public static extern int GetWindowLong(IntPtr hwnd, int index);
 [DllImport("user32.dll")] private static extern int SetWindowLong(IntPtr hwnd, int index, int value);
 public static void PassClicks(IntPtr hwnd, bool enabled) {
  const int GWL_EXSTYLE = -20, WS_EX_TRANSPARENT = 0x20;
  int style = GetWindowLong(hwnd, GWL_EXSTYLE);
  int next = enabled ? style | WS_EX_TRANSPARENT : style & ~WS_EX_TRANSPARENT;
  if (style != next) SetWindowLong(hwnd, GWL_EXSTYLE, next);
 }
 [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr value);
 [DllImport("user32.dll")] public static extern IntPtr SetThreadDpiAwarenessContext(IntPtr value);
 [DllImport("user32.dll")] public static extern IntPtr GetThreadDpiAwarenessContext();
 [DllImport("user32.dll")] public static extern bool AreDpiAwarenessContextsEqual(IntPtr a, IntPtr b);
 [DllImport("user32.dll")] public static extern bool DestroyIcon(IntPtr icon);
 [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
 [StructLayout(LayoutKind.Sequential)] public struct MONITORINFO { public int Size; public RECT Monitor; public RECT Work; public uint Flags; }
 [DllImport("user32.dll")] private static extern IntPtr MonitorFromWindow(IntPtr hwnd, uint flags);
 [DllImport("user32.dll", CharSet=CharSet.Auto)] private static extern bool GetMonitorInfo(IntPtr monitor, ref MONITORINFO info);
 [DllImport("user32.dll")] private static extern uint GetDpiForWindow(IntPtr hwnd);
 public static double[] GetWorkArea(IntPtr hwnd) {
  var info = new MONITORINFO(); info.Size = Marshal.SizeOf(typeof(MONITORINFO));
  if (!GetMonitorInfo(MonitorFromWindow(hwnd, 2), ref info)) return null;
  double scale = GetDpiForWindow(hwnd) / 96.0; if (scale <= 0) scale = 1;
  return new double[] { info.Work.Left / scale, info.Work.Top / scale, info.Work.Right / scale, info.Work.Bottom / scale };
 }
}
'@
try {
 [PetDpi]::SetProcessDpiAwarenessContext([IntPtr]::new(-4)) | Out-Null
 [PetDpi]::SetThreadDpiAwarenessContext([IntPtr]::new(-4)) | Out-Null
} catch {}
[AppContext]::SetSwitch('Switch.System.Windows.DoNotScaleForDpiChanges', $false)
[AppContext]::SetSwitch('Switch.System.Windows.DoNotUsePresentationDpiCapabilityTier2OrGreater', $false)
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms, System.Drawing
$petRoot = $PSScriptRoot
$runtime = Join-Path $petRoot 'runtime'
[IO.Directory]::CreateDirectory($runtime) | Out-Null
$mutex = New-Object Threading.Mutex($false, 'Local\CodexWhiteDragonPet')
if (-not $PreviewOnly) {
 try { if (-not $mutex.WaitOne(0)) { $mutex.Dispose(); exit } }
 catch [Threading.AbandonedMutexException] { } # The new process owns the abandoned lock.
}
$stopPath = Join-Path $runtime ('stop-' + [Guid]::NewGuid().ToString('N'))
$refreshPath = $stopPath + '.refresh'
if (-not $StatePath) { $StatePath = Join-Path $runtime 'state.json' }

function Get-PlanClock { return [Diagnostics.Stopwatch]::GetTimestamp() / [double][Diagnostics.Stopwatch]::Frequency }

# Dot-source in the same script scope so WPF callbacks share the window state.
. (Join-Path $petRoot 'settings.ps1')
. (Join-Path $petRoot 'ui.ps1')
. (Join-Path $petRoot 'animation.ps1')
. (Join-Path $petRoot 'tray.ps1')
. (Join-Path $petRoot 'menu.ps1')

$parts.NotificationSweep.Add_SizeChanged({ Update-NotificationOutline })
$window.Add_IsVisibleChanged({ Update-NotificationOutline })
if (-not $PreviewOnly) { Initialize-PetTray }
$stateTimer = New-Object Windows.Threading.DispatcherTimer
$stateTimer.Interval = [TimeSpan]::FromMilliseconds(250)
$stateTimer.Add_Tick({
 $closeRequest = Join-Path $runtime 'close-request'
 if (-not $PreviewOnly -and (Test-Path -LiteralPath $closeRequest)) { Remove-Item -LiteralPath $closeRequest; $window.Close(); return }
 if ($script:worker -and $script:worker.HasExited) {
  $parts.Heading.Text = $labels.collectorStopped
  $parts.MiniStatus.Text = $labels.miniOffline
  $parts.StatusDot.Fill = '#F295AD'
  $parts.Activity.Text = $labels.collectorHelp
  $parts.TaskNote.Text = $labels.collectorHelp
  $parts.Card.ToolTip = $labels.collectorHelp
  $workerError = $script:worker.StandardError.ReadToEnd()
  if ($workerError) { [IO.File]::WriteAllText((Join-Path $runtime 'collector-error.txt'), $workerError, [Text.Encoding]::UTF8) }
  Sync-PetLayout
  return
 }
 Update-State
}); $stateTimer.Start()
$watch = [Diagnostics.Stopwatch]::StartNew()
$motionTimer = New-Object Windows.Threading.DispatcherTimer
$motionTimer.Interval = [TimeSpan]::FromMilliseconds(50)
$motionTimer.Add_Tick({
 Update-PanelInput
 Update-PersonMotion $watch.Elapsed.TotalSeconds
 $parts.MiniDragon.RenderTransform.Y = $parts.Float.Y * 0.4
 Update-SymbolMotion $watch.Elapsed.TotalSeconds
}); $motionTimer.Start()
$script:worker = $null
if (-not $PreviewOnly) {
 $closeRequest = Join-Path $runtime 'close-request'
 if (Test-Path -LiteralPath $closeRequest) { Remove-Item -LiteralPath $closeRequest }
 if (Test-Path -LiteralPath $stopPath) { Remove-Item -LiteralPath $stopPath }
 $python = Join-Path $env:USERPROFILE '.cache/codex-runtimes/codex-primary-runtime/dependencies/python/python.exe'
 if (-not (Test-Path -LiteralPath $python)) { $python = (Get-Command python -ErrorAction Stop).Source }
 $workerInfo = New-Object Diagnostics.ProcessStartInfo
 $workerInfo.FileName = $python
 $workerInfo.Arguments = '"' + (Join-Path $petRoot 'collector.py') + '" --state "' + $StatePath + '" --stop "' + $stopPath + '"'
 $workerInfo.Arguments += ' --refresh "' + $refreshPath + '"'
 if ($LocalOnly) { $workerInfo.Arguments += ' --local-only' }
 $workerInfo.UseShellExecute = $false; $workerInfo.CreateNoWindow = $true; $workerInfo.WorkingDirectory = $petRoot
 $workerInfo.RedirectStandardError = $true
 $script:worker = [Diagnostics.Process]::Start($workerInfo)
}
$window.Add_Closed({
 $stateTimer.Stop(); $motionTimer.Stop()
 $parts.SweepRotation.BeginAnimation([Windows.Media.RotateTransform]::AngleProperty, $null)
 Dispose-PetTray
 if (-not $PreviewOnly) {
  [IO.File]::WriteAllText($stopPath, 'stop')
  if (Test-Path -LiteralPath $refreshPath) { Remove-Item -LiteralPath $refreshPath }
  $defaults.Left = $window.Left; $defaults.Top = $window.Top
  [IO.File]::WriteAllText($settingsPath, ($defaults | ConvertTo-Json), [Text.Encoding]::UTF8)
  # Keep the singleton lock until the collector has closed its app-server child.
  if ($script:worker -and -not $script:worker.HasExited) {
   if (-not $script:worker.WaitForExit(7000)) {
    $killInfo = New-Object Diagnostics.ProcessStartInfo
    $killInfo.FileName = 'taskkill.exe'; $killInfo.Arguments = '/PID ' + $script:worker.Id + ' /T /F'
    $killInfo.UseShellExecute = $false; $killInfo.CreateNoWindow = $true
    [Diagnostics.Process]::Start($killInfo).WaitForExit(3000) | Out-Null
   }
  }
  try { $mutex.ReleaseMutex() } catch {}
 }
 $mutex.Dispose()
 if (-not $RenderPath) { $window.Dispatcher.InvokeShutdown() }
})
Update-State
if ($RenderPath) {
 $window.Show(); $window.UpdateLayout()
 $window.Dispatcher.Invoke([Action]{}, [Windows.Threading.DispatcherPriority]::Render)
 # Let the WPF compositor finish the first transparent-window paint before capture.
 $frame = New-Object Windows.Threading.DispatcherFrame
 $paintTimer = New-Object Windows.Threading.DispatcherTimer
 $paintTimer.Interval = [TimeSpan]::FromMilliseconds(200)
 $paintTimer.Add_Tick({ $paintTimer.Stop(); $frame.Continue = $false })
 $paintTimer.Start(); [Windows.Threading.Dispatcher]::PushFrame($frame)
 $render = New-Object Windows.Media.Imaging.RenderTargetBitmap([int][Math]::Ceiling($window.ActualWidth * $PreviewDpiScale), [int][Math]::Ceiling($window.ActualHeight * $PreviewDpiScale), (96 * $PreviewDpiScale), (96 * $PreviewDpiScale), [Windows.Media.PixelFormats]::Pbgra32)
 $render.Render($parts.Root)
 $encoder = New-Object Windows.Media.Imaging.PngBitmapEncoder
 $encoder.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($render))
 $outStream = [IO.File]::Create($RenderPath); $encoder.Save($outStream); $outStream.Close(); $window.Close()
} else {
 # A modal ShowDialog loop ends on Hide; keep dispatching until an explicit exit.
 if (-not ($defaults.HideOnQuotaExhausted -and $script:quotaExhausted -and -not $defaults.QuotaMini)) { $window.Show() }
 [Windows.Threading.Dispatcher]::Run()
}
