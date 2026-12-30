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
$settingsPath = Join-Path $runtime 'settings.json'
$defaults = @{ Left = $null; Top = $null; Scale = 0.6; Animation = $true; CardVisible = $true; FontSize = 12; PanelOpacity = 95; PlanExpiry = ''; AutoHide = $true; AutoHideMinutes = 30; HideOnQuotaExhausted = $true }
$defaults.Minimal = $false
$defaults.Animation = [Windows.SystemParameters]::ClientAreaAnimation
$defaults.PassPanel = $true
if (Test-Path -LiteralPath $settingsPath) {
 try {
  $saved = [IO.File]::ReadAllText($settingsPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
  foreach ($key in @($defaults.Keys)) {
   $value = $saved.$key
   if ($null -eq $value) { continue }
   if ($key -in @('Animation','CardVisible','AutoHide','Minimal','HideOnQuotaExhausted','PassPanel')) {
    if ($value -is [bool]) { $defaults[$key] = $value }
   } elseif ($key -eq 'PlanExpiry') {
    if ($value -is [string]) { $defaults[$key] = $value }
   } elseif ($value -is [ValueType] -and $value -isnot [bool]) {
    $numeric = [double]$value
    if (-not [double]::IsNaN($numeric) -and -not [double]::IsInfinity($numeric)) { $defaults[$key] = $numeric }
   }
  }
 } catch {}
}
# Migrate the initial-release unset-position sentinel. Other negative coordinates are valid.
if ($defaults.Left -eq -1 -and $defaults.Top -eq -1) { $defaults.Left = $null; $defaults.Top = $null }
if ($PreviewOnly -and $PreviewPetScale -gt 0) { $defaults.Scale = $PreviewPetScale }
if ($PreviewOnly -and $PreviewFontSize -gt 0) { $defaults.FontSize = $PreviewFontSize }
if ($PreviewOnly -and $PreviewPanelOpacity -gt 0) { $defaults.PanelOpacity = $PreviewPanelOpacity }
if ($PreviewOnly -and $PreviewPlanExpiry) { $defaults.PlanExpiry = $PreviewPlanExpiry }
$defaults.FontSize = [Math]::Max(10, [Math]::Min(18, [Math]::Round([double]$defaults.FontSize)))
$defaults.PanelOpacity = [Math]::Max(20, [Math]::Min(100, [double]$defaults.PanelOpacity))
$defaults.Scale = [Math]::Max(0.4, [Math]::Min(1.0, [double]$defaults.Scale))
$defaults.AutoHideMinutes = [Math]::Max(1, [Math]::Min(240, [Math]::Round([double]$defaults.AutoHideMinutes)))
[xml]$xaml = [IO.File]::ReadAllText((Join-Path $petRoot 'pet.xaml'), [Text.Encoding]::UTF8)
$reader = New-Object Xml.XmlNodeReader $xaml
$window = [Windows.Markup.XamlReader]::Load($reader)
$parts = @{}
foreach ($name in @('Root','Card','NotificationFrame','NotificationSweep','SweepRotation','Heading','StatusDot','IdlePanel','BusyPanel','Quota','QuotaLabel','QuotaBar','WeeklyLabel','WeeklyQuota','WeeklyBar','PrimaryReset','SecondaryReset','Tokens','PlanExpiry','PlanRemaining','ResetCreditLabel','ResetCredits','Footnote','TaskTitle','TaskModel','Activity','TaskNote','PoseStage','PoseSymbol','SymbolScale','SymbolRotation','SymbolFloat','Dragon','Breath','Float')) { $parts[$name] = $window.FindName($name) }
$labels = [IO.File]::ReadAllText((Join-Path $petRoot 'labels.json'), [Text.Encoding]::UTF8) | ConvertFrom-Json
foreach ($name in @('FullPanel','MiniPanel','MiniStatus','MiniDragon','BusyQuota')) { $parts[$name] = $window.FindName($name) }
$parts.BusyQuota.ToolTip = $labels.quotaHint
$parts.MiniDragon.RenderTransform = New-Object Windows.Media.TranslateTransform
function Load-Pose([string]$filename) {
 $bitmap = New-Object Windows.Media.Imaging.BitmapImage
 $imageStream = [IO.File]::OpenRead((Join-Path $petRoot ('assets/' + $filename)))
 try { $bitmap.BeginInit(); $bitmap.CacheOption = 'OnLoad'; $bitmap.StreamSource = $imageStream; $bitmap.EndInit(); $bitmap.Freeze() } finally { $imageStream.Close() }
 return $bitmap
}
$idlePose = Load-Pose 'dragon-idle.png'
$thinkingPose = Load-Pose 'dragon-thinking.png'
$letterPose = Load-Pose 'dragon-letter.png'
$parts.Dragon.Source = $idlePose
$screen = [System.Windows.SystemParameters]::WorkArea
function Sync-PetLayout {
 # Measure the content at the selected width; no reserved space for other states.
 $parts.Root.Measure([Windows.Size]::new($window.Width, [double]::PositiveInfinity))
 if ($window.IsVisible) { $window.UpdateLayout() }
}
function Set-PetSize([double]$size) {
 $defaults.Scale = $size
 $parts.PoseStage.Width = 212 * $size; $parts.PoseStage.Height = 294 * $size
 $parts.MiniDragon.Width = 24 + 20 * $size
 $parts.MiniDragon.Height = $parts.MiniDragon.Width * 5 / 6
 $window.Width = if ($defaults.Minimal) { 42 + $parts.MiniDragon.Width + 7 * $defaults.FontSize } else { 304 + 12 * ($defaults.FontSize - 14) }
 Sync-PetLayout
}
function Set-MinimalMode([bool]$enabled) {
 $defaults.Minimal = $enabled
 if ($script:panelItem) { $panelItem.IsEnabled = -not $enabled }
 $parts.FullPanel.Visibility = $parts.PoseStage.Visibility = if ($enabled) { 'Collapsed' } else { 'Visible' }
 $parts.MiniPanel.Visibility = if ($enabled) { 'Visible' } else { 'Collapsed' }
 $parts.Card.Padding = if ($enabled) { '9,6' } else { '14,12' }
 $parts.Card.Visibility = if ($enabled -or $defaults.CardVisible -or $script:status -in @('notification','needs_input')) { 'Visible' } else { 'Collapsed' }
 Set-PetSize $defaults.Scale
}
Set-MinimalMode $defaults.Minimal
$window.Left = if ($null -ne $defaults.Left) { $defaults.Left } else { $screen.Right - $window.Width - 26 }
$window.Top = if ($null -ne $defaults.Top) { $defaults.Top } else { $screen.Bottom - $parts.Root.DesiredSize.Height - 18 }
function Keep-InWorkArea {
 $handle = [Windows.Interop.WindowInteropHelper]::new($window).Handle
 if ($handle -eq [IntPtr]::Zero) { return }
 $area = [PetDpi]::GetWorkArea($handle)
 if ($area) {
  $window.Left = [Math]::Max($area[0], [Math]::Min($window.Left, $area[2] - $window.Width))
  $window.Top = [Math]::Max($area[1], [Math]::Min($window.Top, $area[3] - $window.ActualHeight))
 }
}
$window.Add_SourceInitialized({ Keep-InWorkArea })
$window.Add_SizeChanged({ if ($window.IsVisible) { Keep-InWorkArea } })

$parts.Card.Background = '#232230'
$parts.Card.Opacity = $defaults.PanelOpacity / 100.0
$window.Add_MouseLeftButtonDown({ if ($_.ChangedButton -eq 'Left') { try { $window.DragMove() } catch {} } })
$window.Add_KeyDown({ if ($_.Key -eq 'Escape') { $window.Close() } })
$menu = New-Object Windows.Controls.ContextMenu
function New-MenuGroup([string]$title) {
 $group = New-Object Windows.Controls.MenuItem
 $group.Header = $title
 return $group
}
$appearanceMenu = New-MenuGroup $labels.appearance
$behaviorMenu = New-MenuGroup $labels.behavior
$planMenu = New-MenuGroup $labels.subscription
$minimalItem = New-Object Windows.Controls.MenuItem
$minimalItem.Header = $labels.minimal
$minimalItem.IsCheckable = $true
$minimalItem.IsChecked = $defaults.Minimal
$minimalItem.Add_Click({
 Set-MinimalMode $minimalItem.IsChecked
 Keep-InWorkArea
 Save-Settings
})
$menu.FontSize = $defaults.FontSize
function Add-MenuItem([string]$text, [scriptblock]$action, $parent = $menu) {
 $item = New-Object Windows.Controls.MenuItem; $item.Header = $text; $item.Add_Click($action); $parent.Items.Add($item) | Out-Null
}
# Labels live in UTF-8 JSON so this script also loads on Windows PowerShell 5.
$menu.MinWidth = 220
$menuStyle = [Windows.Style]::new([Windows.Controls.MenuItem])
$menuStyle.Setters.Add([Windows.Setter]::new([Windows.Controls.Control]::PaddingProperty,[Windows.Thickness]::new(10,5,10,5)))
$menu.Resources.Add([Windows.Controls.MenuItem],$menuStyle)
function Save-Settings {
 if ($PreviewOnly) { return }
 $defaults.Left = $window.Left; $defaults.Top = $window.Top
 [IO.File]::WriteAllText($settingsPath, ($defaults | ConvertTo-Json), [Text.Encoding]::UTF8)
}
function Set-VisualFont($visual, [double]$size) {
 if ($visual -is [Windows.Controls.TextBlock] -and $visual.Name -ne 'PoseSymbol') { $visual.FontSize = $size }
 for ($i = 0; $i -lt [Windows.Media.VisualTreeHelper]::GetChildrenCount($visual); $i++) {
  Set-VisualFont ([Windows.Media.VisualTreeHelper]::GetChild($visual, $i)) $size
 }
}
function Set-PetFont([double]$size) {
 $defaults.FontSize = [Math]::Max(10, [Math]::Min(18, [Math]::Round($size)))
 Set-VisualFont $parts.Root $defaults.FontSize
 $menu.FontSize = $defaults.FontSize
 if ($script:expiryPicker) { $script:expiryPicker.FontSize = $defaults.FontSize }
 if ($parts.Card.ToolTip -is [Windows.Controls.TextBlock]) { $parts.Card.ToolTip.FontSize = $defaults.FontSize }
 if ($script:fontLabel) { $script:fontLabel.Text = $labels.fontFormat -f $defaults.FontSize }
 Set-PetSize $defaults.Scale
 Keep-InWorkArea
}
Set-PetFont $defaults.FontSize
$fontItem = New-Object Windows.Controls.MenuItem
$fontItem.StaysOpenOnClick = $true
$fontPanel = New-Object Windows.Controls.StackPanel
$fontPanel.Margin = [Windows.Thickness]::new(0, 3, 0, 4)
$script:fontLabel = New-Object Windows.Controls.TextBlock
$script:fontLabel.Text = $labels.fontFormat -f $defaults.FontSize
$fontPanel.Children.Add($script:fontLabel) | Out-Null
$fontSlider = New-Object Windows.Controls.Slider
$fontSlider.Width = 180; $fontSlider.Minimum = 10; $fontSlider.Maximum = 18
$fontSlider.TickFrequency = 1; $fontSlider.IsSnapToTickEnabled = $true
$fontSlider.TickPlacement = 'BottomRight'; $fontSlider.Value = $defaults.FontSize
$fontSlider.Margin = [Windows.Thickness]::new(0, 8, 0, 0)
$fontSlider.Add_ValueChanged({ Set-PetFont $fontSlider.Value; Save-Settings })
$fontPanel.Children.Add($fontSlider) | Out-Null
$fontItem.Header = $fontPanel
$appearanceMenu.Items.Add($fontItem) | Out-Null
$opacityItem = New-Object Windows.Controls.MenuItem
$opacityItem.StaysOpenOnClick = $true
$opacityPanel = New-Object Windows.Controls.StackPanel
$opacityPanel.Margin = [Windows.Thickness]::new(0, 3, 0, 4)
$opacityLabel = New-Object Windows.Controls.TextBlock
$opacityLabel.Text = $labels.opacityFormat -f $defaults.PanelOpacity
$opacityPanel.Children.Add($opacityLabel) | Out-Null
$opacitySlider = New-Object Windows.Controls.Slider
$opacitySlider.Width = 180; $opacitySlider.Minimum = 20; $opacitySlider.Maximum = 100
$opacitySlider.TickFrequency = 5; $opacitySlider.IsSnapToTickEnabled = $true
$opacitySlider.TickPlacement = 'BottomRight'; $opacitySlider.Value = $defaults.PanelOpacity
$opacitySlider.Margin = [Windows.Thickness]::new(0, 8, 0, 0)
$opacitySlider.Add_ValueChanged({
 $defaults.PanelOpacity = [Math]::Round($opacitySlider.Value)
 $parts.Card.Opacity = $defaults.PanelOpacity / 100.0
 $opacityLabel.Text = $labels.opacityFormat -f $defaults.PanelOpacity
 Save-Settings
})
$opacityPanel.Children.Add($opacitySlider) | Out-Null
$opacityItem.Header = $opacityPanel
$appearanceMenu.Items.Add($opacityItem) | Out-Null
$sizeItem = New-Object Windows.Controls.MenuItem
$sizeItem.StaysOpenOnClick = $true
$sizePanel = New-Object Windows.Controls.StackPanel
$sizePanel.Margin = [Windows.Thickness]::new(0, 3, 0, 4)
$sizeLabel = New-Object Windows.Controls.TextBlock
$sizeLabel.Text = $labels.sizeFormat -f [Math]::Round($defaults.Scale * 100)
$sizePanel.Children.Add($sizeLabel) | Out-Null
$sizeSlider = New-Object Windows.Controls.Slider
$sizeSlider.Width = 180; $sizeSlider.Minimum = 40; $sizeSlider.Maximum = 100
$sizeSlider.TickFrequency = 5; $sizeSlider.IsSnapToTickEnabled = $true
$sizeSlider.TickPlacement = 'BottomRight'; $sizeSlider.Value = $defaults.Scale * 100
$sizeSlider.Margin = [Windows.Thickness]::new(0, 8, 0, 0)
$sizeSlider.Add_ValueChanged({
 Set-PetSize ($sizeSlider.Value / 100.0)
 $sizeLabel.Text = $labels.sizeFormat -f [Math]::Round($sizeSlider.Value)
 Keep-InWorkArea
 Save-Settings
})
$sizePanel.Children.Add($sizeSlider) | Out-Null
$sizeItem.Header = $sizePanel
$appearanceMenu.Items.Add($sizeItem) | Out-Null
function Get-PlanClock { return [Diagnostics.Stopwatch]::GetTimestamp() / [double][Diagnostics.Stopwatch]::Frequency }
function Update-PlanActions {
 if (-not $script:renewExpiry) { return }
 $valid = $false
 try {
  $date = [DateTime]::ParseExact($defaults.PlanExpiry, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
  $null = $date.AddMonths(1); $valid = $true
 } catch {}
 if ($script:planRenewal) {
  $left = 30 - ((Get-PlanClock) - $script:planRenewal.Started)
  if ($left -le 0 -or $defaults.PlanExpiry -ne $script:planRenewal.After) { $script:planRenewal = $null }
 }
 $script:renewExpiry.IsEnabled = $valid -and -not $script:planRenewal
 $script:undoRenewal.Visibility = if ($script:planRenewal) { 'Visible' } else { 'Collapsed' }
 if ($script:planRenewal) { $script:undoRenewal.Content = $labels.undoRenewal -f [int][Math]::Ceiling($left) }
}
function Set-RenewalDate([string]$value) {
 $script:changingPlanDate = $true
 try { $expiryPicker.SelectedDate = [DateTime]::ParseExact($value, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture) }
 finally { $script:changingPlanDate = $false }
}
function Extend-PlanExpiry {
 Update-PlanActions
 if (-not $script:renewExpiry.IsEnabled) { return $false }
 $before = $defaults.PlanExpiry
 $after = [DateTime]::ParseExact($before, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture).AddMonths(1).ToString('yyyy-MM-dd')
 $script:planRenewal = @{ Before=$before; After=$after; Started=(Get-PlanClock) }
 Set-RenewalDate $after
 Update-PlanActions
 return $true
}
function Undo-PlanRenewal {
 Update-PlanActions
 if (-not $script:planRenewal) { return $false }
 $before = $script:planRenewal.Before
 $script:planRenewal = $null
 Set-RenewalDate $before
 Update-PlanActions
 return $true
}
function Update-PlanLabels {
 $expiry = '--'; $remaining = '--'
 try {
  if ($defaults.PlanExpiry) {
   $date = [DateTime]::ParseExact($defaults.PlanExpiry, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
   $expiry = $date.ToString('yyyy-MM-dd')
   $today = [DateTimeOffset]::UtcNow.ToOffset([TimeSpan]::FromHours(8)).Date
   $days = [int]($date.Date - $today).TotalDays
   $remaining = if ($days -gt 0) { $labels.remainingDays -f $days } elseif ($days -eq 0) { $labels.expiresToday } else { $labels.expired }
  } else { $expiry = $labels.unset }
 } catch { $expiry = $labels.unset }
 $parts.PlanExpiry.Text = $labels.planExpiry -f $expiry
 $parts.PlanRemaining.Text = $labels.planRemaining -f $remaining
 Update-PlanActions
}
Update-PlanLabels
$expiryItem = New-Object Windows.Controls.MenuItem
$expiryItem.StaysOpenOnClick = $true
$expiryPanel = New-Object Windows.Controls.StackPanel
$expiryCaption = New-Object Windows.Controls.TextBlock
$expiryCaption.Text = $labels.planMenu
$expiryPanel.Children.Add($expiryCaption) | Out-Null
$expiryPicker = New-Object Windows.Controls.DatePicker
$expiryPicker.Width = 210; $expiryPicker.FontSize = $defaults.FontSize
$expiryPicker.Margin = [Windows.Thickness]::new(0,6,0,0)
try { if ($defaults.PlanExpiry) { $expiryPicker.SelectedDate = [DateTime]::ParseExact($defaults.PlanExpiry, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture) } } catch {}
$expiryPicker.Add_SelectedDateChanged({
 if (-not $script:changingPlanDate) { $script:planRenewal = $null }
 $defaults.PlanExpiry = if ($expiryPicker.SelectedDate) { $expiryPicker.SelectedDate.ToString('yyyy-MM-dd') } else { '' }
 Update-PlanLabels; Sync-PetLayout; Keep-InWorkArea; Save-Settings
})
$expiryPanel.Children.Add($expiryPicker) | Out-Null
$script:renewExpiry = New-Object Windows.Controls.Button
$script:renewExpiry.Content = $labels.extendExpiry
$script:renewExpiry.ToolTip = $labels.extendExpiryHelp
$script:renewExpiry.Margin = [Windows.Thickness]::new(0,6,0,0)
$script:renewExpiry.Add_Click({ Extend-PlanExpiry | Out-Null })
$expiryPanel.Children.Add($script:renewExpiry) | Out-Null
$script:undoRenewal = New-Object Windows.Controls.Button
$script:undoRenewal.Margin = [Windows.Thickness]::new(0,6,0,0)
$script:undoRenewal.Add_Click({ Undo-PlanRenewal | Out-Null })
$expiryPanel.Children.Add($script:undoRenewal) | Out-Null
Update-PlanActions
$clearExpiry = New-Object Windows.Controls.Button
$clearExpiry.Content = $labels.clearExpiry; $clearExpiry.Margin = [Windows.Thickness]::new(0,6,0,0)
$clearExpiry.Add_Click({ $expiryPicker.SelectedDate = $null; $expiryPicker.Text = '' })
$expiryPanel.Children.Add($clearExpiry) | Out-Null
$expiryItem.Header = $expiryPanel
$planMenu.Items.Add($expiryItem) | Out-Null
Add-MenuItem $labels.refresh { Request-PetRefresh }
$menu.Items.Add((New-Object Windows.Controls.Separator)) | Out-Null
$panelItem = New-MenuGroup $labels.togglePanel
$panelItem.IsCheckable = $true
$panelItem.IsChecked = $defaults.CardVisible
$panelItem.Add_Click({
 $defaults.CardVisible = $panelItem.IsChecked
 Set-MinimalMode $false
 Keep-InWorkArea
 Save-Settings
})
$panelItem.IsEnabled = -not $defaults.Minimal
$menu.Items.Add($minimalItem) | Out-Null
$menu.Items.Add($panelItem) | Out-Null
$passItem = New-Object Windows.Controls.MenuItem
$passItem.Header = $labels.passPanel
$passItem.IsCheckable = $true
$passItem.IsChecked = $defaults.PassPanel
$passItem.Add_Click({ $defaults.PassPanel = $passItem.IsChecked; Update-PanelInput; Save-Settings })
$menu.Items.Add($passItem) | Out-Null
$animationItem = New-MenuGroup $labels.animationOff
$animationItem.IsCheckable = $true
$animationItem.StaysOpenOnClick = $true
$animationItem.IsChecked = $defaults.Animation
function Update-AnimationLabel {
 $animationItem.Header = if ($defaults.Animation) { $labels.animationOn } else { $labels.animationOff }
}
Update-AnimationLabel
$animationItem.Add_Click({
 $defaults.Animation = $animationItem.IsChecked
 Update-AnimationLabel
 Update-NotificationOutline
 Save-Settings
})
$appearanceMenu.Items.Add($animationItem) | Out-Null
function Request-PetRefresh {
 if (-not $PreviewOnly) {
  [IO.File]::WriteAllText($refreshPath, [Guid]::NewGuid().ToString('N'), [Text.Encoding]::UTF8)
  $parts.Heading.Text = $labels.reading
 } else { $script:lastRaw = ''; Update-State }
}
$autoHideItem = New-Object Windows.Controls.MenuItem
$autoHideItem.Header = $labels.autoHide
$autoHideItem.IsCheckable = $true
$autoHideItem.IsChecked = $defaults.AutoHide
$autoHideItem.Add_Click({
 $defaults.AutoHide = [bool]$autoHideItem.IsChecked
 $script:autoHideActivity = Get-PlanClock
 Save-Settings
})
$behaviorMenu.Items.Add($autoHideItem) | Out-Null
$autoHideDelayItem = New-Object Windows.Controls.MenuItem
$autoHideDelayItem.StaysOpenOnClick = $true
$autoHideDelayPanel = New-Object Windows.Controls.StackPanel
$autoHideDelayLabel = New-Object Windows.Controls.TextBlock
$autoHideDelayLabel.Text = $labels.autoHideDelay -f $defaults.AutoHideMinutes
$autoHideDelayPanel.Children.Add($autoHideDelayLabel) | Out-Null
$autoHideDelaySlider = New-Object Windows.Controls.Slider
$autoHideDelaySlider.Width = 210; $autoHideDelaySlider.Minimum = 1; $autoHideDelaySlider.Maximum = 240
$autoHideDelaySlider.TickFrequency = 1; $autoHideDelaySlider.IsSnapToTickEnabled = $true
$autoHideDelaySlider.Value = $defaults.AutoHideMinutes
$autoHideDelaySlider.Add_ValueChanged({
 $defaults.AutoHideMinutes = [int]$autoHideDelaySlider.Value
 $autoHideDelayLabel.Text = $labels.autoHideDelay -f $defaults.AutoHideMinutes
 $script:autoHideActivity = Get-PlanClock
 Save-Settings
})
$autoHideDelayPanel.Children.Add($autoHideDelaySlider) | Out-Null
$autoHideDelayItem.Header = $autoHideDelayPanel
$behaviorMenu.Items.Add($autoHideDelayItem) | Out-Null
$quotaHideItem = New-Object Windows.Controls.MenuItem
$quotaHideItem.Header = $labels.hideOnQuotaExhausted
$quotaHideItem.IsCheckable = $true
$quotaHideItem.IsChecked = $defaults.HideOnQuotaExhausted
$quotaHideItem.Add_Click({
 $defaults.HideOnQuotaExhausted = [bool]$quotaHideItem.IsChecked
 if (-not $defaults.HideOnQuotaExhausted) { $script:quotaExhausted = $false }
 $script:lastRaw = ''; Update-State; Save-Settings
})
$behaviorMenu.Items.Add($quotaHideItem) | Out-Null
$autostartItem = New-Object Windows.Controls.MenuItem
$autostartItem.Header = $labels.autostart
$autostartItem.IsCheckable = $true
Import-Module (Join-Path $petRoot 'autostart.psm1') -Force
$autostartItem.IsChecked = Test-PetAutostart $petRoot
$autostartItem.Add_Click({
 try {
  if ($autostartItem.IsChecked) { & (Join-Path $petRoot 'Set-Autostart.ps1') | Out-Null }
  else { & (Join-Path $petRoot 'Set-Autostart.ps1') -Disable | Out-Null }
 } catch { [Windows.MessageBox]::Show($_.Exception.Message, $labels.autostart) | Out-Null }
 $autostartItem.IsChecked = Test-PetAutostart $petRoot
})
$behaviorMenu.Items.Add((New-Object Windows.Controls.Separator)) | Out-Null
$behaviorMenu.Items.Add($autostartItem) | Out-Null
$menu.Items.Add((New-Object Windows.Controls.Separator)) | Out-Null
foreach ($group in @($appearanceMenu,$behaviorMenu,$planMenu)) {
 $menu.Items.Add($group) | Out-Null
}
$menu.Items.Add((New-Object Windows.Controls.Separator)) | Out-Null
Add-MenuItem $labels.hidePet { Hide-PetWindow }
Add-MenuItem $labels.exit { $window.Close() }
$window.ContextMenu = $menu
function Dispose-PetTray {
 if ($script:tray) { $script:tray.Visible = $false; $script:tray.Dispose(); $script:tray = $null }
 if ($script:trayMenu) { $script:trayMenu.Dispose(); $script:trayMenu = $null }
 if ($script:trayIcon) { $script:trayIcon.Dispose(); $script:trayIcon = $null }
}
function Show-PetWindow([switch]$Automatic) {
 $script:autoHideActivity = Get-PlanClock
 $window.ShowActivated = -not $Automatic
 $window.Show(); Sync-PetLayout; Keep-InWorkArea
 if (-not $Automatic) { $window.Activate() | Out-Null }
}
function Hide-PetWindow {
 Save-Settings
 $window.Hide()
}
function Update-AutoHide($state, [double]$now = (Get-PlanClock)) {
 if ($null -eq $script:autoHideActivity) { $script:autoHideActivity = $now }
 $started = [double]$state.latestTaskStarted
 $newTask = $null -ne $script:autoHideLatestStart -and $started -gt $script:autoHideLatestStart
 # Older samples or catalog changes must not replay an already seen task.
 if ($null -eq $script:autoHideLatestStart -or $started -gt $script:autoHideLatestStart) { $script:autoHideLatestStart = $started }
 if (-not $defaults.AutoHide) { $script:autoHideActivity = $now; return }
 if ($script:quotaExhausted -and $defaults.HideOnQuotaExhausted) { return }
 if ($newTask) {
  $script:autoHideActivity = $now
  if (-not $window.IsVisible) { Show-PetWindow -Automatic; $script:autoHideActivity = $now }
 }
 if ($state.activeCount -gt 0 -or $state.pendingInputCount -gt 0) { $script:autoHideActivity = $now; return }
 # Do not hide on a stale/disconnected sample or while the user is in the menu.
 if ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - [double]$state.updatedAt -gt 15 -or $menu.IsOpen) { return }
 if ($window.IsVisible -and $now - $script:autoHideActivity -ge $defaults.AutoHideMinutes * 60) { Hide-PetWindow }
}
function Update-QuotaHide($state, [long]$now = ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())) {
 if (-not $defaults.HideOnQuotaExhausted) { $script:quotaExhausted = $false; return }
 $age = $now - [double]$state.rateUpdatedAt
 if ($state.rateUpdatedAt -le 0 -or $age -lt 0 -or $age -gt 180 -or $now - [double]$state.updatedAt -gt 15) { return }
 $known = 0; $exhausted = $false
 foreach ($bucket in @($state.rateLimits.primary,$state.rateLimits.secondary)) {
  if (-not $bucket) { continue }
  $used = if ($null -ne $bucket.usedPercent) { $bucket.usedPercent } else { $bucket.used_percent }
  $reset = if ($null -ne $bucket.resetsAt) { $bucket.resetsAt } else { $bucket.resets_at }
  if ($null -ne $reset -and [double]$reset -gt 0 -and [double]$reset -le $now) { continue }
  if ($used -isnot [ValueType] -or $used -is [bool] -or [double]::IsNaN([double]$used) -or [double]::IsInfinity([double]$used) -or [double]$used -lt 0) { continue }
  $known++
  if ([double]$used -ge 100) { $exhausted = $true }
 }
 if ($exhausted) {
  if (-not $script:quotaExhausted -and $window.IsVisible) { Hide-PetWindow }
  $script:quotaExhausted = $true
 } elseif ($known -eq 2) { $script:quotaExhausted = $false }
}
function Initialize-PetTray {
 $script:tray = New-Object System.Windows.Forms.NotifyIcon
 # Create a small native icon from the existing pose without locking the PNG.
 $source = $small = $graphics = $null; $iconHandle = [IntPtr]::Zero
 try {
  $source = [Drawing.Image]::FromFile((Join-Path $petRoot 'assets/dragon-idle.png'))
  $small = [Drawing.Bitmap]::new(32,32)
  $graphics = [Drawing.Graphics]::FromImage($small)
  $graphics.InterpolationMode = [Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
  $iconWidth = [int][Math]::Round(32.0 * $source.Width / $source.Height)
  $graphics.DrawImage($source, [Drawing.Rectangle]::new([int]((32-$iconWidth)/2),0,$iconWidth,32))
  $iconHandle = $small.GetHicon()
  $script:trayIcon = [Drawing.Icon]::FromHandle($iconHandle).Clone()
 } finally {
  if ($iconHandle -ne [IntPtr]::Zero) { [PetDpi]::DestroyIcon($iconHandle) | Out-Null }
  if ($graphics) { $graphics.Dispose() }; if ($small) { $small.Dispose() }; if ($source) { $source.Dispose() }
 }
 $script:tray.Icon = $script:trayIcon
 $script:tray.Text = $labels.trayTitle
 $script:trayMenu = New-Object System.Windows.Forms.ContextMenuStrip
 $script:trayShow = New-Object System.Windows.Forms.ToolStripMenuItem
 $script:trayShow.Text = $labels.showPet
 $script:trayShow.Add_Click({ Show-PetWindow })
 $script:trayHide = New-Object System.Windows.Forms.ToolStripMenuItem
 $script:trayHide.Text = $labels.hidePet
 $script:trayHide.Add_Click({ Hide-PetWindow })
 $script:trayExit = New-Object System.Windows.Forms.ToolStripMenuItem
 $script:trayExit.Text = $labels.exit
 $script:trayExit.Add_Click({ $window.Close() })
 $script:trayMenu.Items.Add($script:trayShow) | Out-Null
 $script:trayMenu.Items.Add($script:trayHide) | Out-Null
 $script:trayMenu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null
 $script:trayMenu.Items.Add($script:trayExit) | Out-Null
 $script:trayMenu.Add_Opening({ $script:trayShow.Enabled = -not $window.IsVisible; $script:trayHide.Enabled = $window.IsVisible })
 $script:tray.ContextMenuStrip = $script:trayMenu
 $script:tray.Add_MouseDoubleClick({ if ($_.Button -eq [System.Windows.Forms.MouseButtons]::Left) { Show-PetWindow } })
 $script:tray.Visible = $true
}
$script:lastRaw = ''
$script:status = 'idle'
$script:lastUpdated = 0
$script:primaryBucket = $null
$script:secondaryBucket = $null
function Update-NotificationOutline {
 $notification = $script:status -in @('notification', 'needs_input')
 $parts.NotificationFrame.Visibility = if ($notification) { 'Visible' } else { 'Collapsed' }
 $moving = $notification -and $window.IsVisible -and $defaults.Animation
 $sweep = $parts.NotificationSweep
 $sweep.Visibility = if ($moving) { 'Visible' } else { 'Collapsed' }
 if ($moving) {
  if (-not $script:glowRunning) {
   $animation = [Windows.Media.Animation.DoubleAnimation]::new(0, 360, [Windows.Duration]::new([TimeSpan]::FromSeconds(6)))
   $animation.RepeatBehavior = [Windows.Media.Animation.RepeatBehavior]::Forever
   $parts.SweepRotation.BeginAnimation([Windows.Media.RotateTransform]::AngleProperty, $animation)
   $script:glowRunning = $true
  }
 } else {
  $parts.SweepRotation.BeginAnimation([Windows.Media.RotateTransform]::AngleProperty, $null)
  $script:glowRunning = $false
 }
}
$parts.NotificationSweep.Add_SizeChanged({ Update-NotificationOutline })
$window.Add_IsVisibleChanged({ Update-NotificationOutline })
function Reset-Label($bucket, [bool]$weekly = $false, [long]$now = ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())) {
 $remainingLabel = if ($weekly) { $labels.weeklyRemaining } else { $labels.primaryRemaining }
 if ($bucket -and [double]$bucket.resetsAt -gt 0) {
  $resetAt = [long]$bucket.resetsAt
  $seconds = [Math]::Max(0, $resetAt - $now)
  $duration = [TimeSpan]::FromSeconds($seconds)
  $remaining = if ($weekly) { $labels.daysHours -f $duration.Days, $duration.Hours } else { $labels.hoursMinutes -f ([Math]::Floor($duration.TotalHours)), $duration.Minutes }
  return $labels.refreshTime + [DateTimeOffset]::FromUnixTimeSeconds($resetAt).ToOffset([TimeSpan]::FromHours(8)).ToString('MM-dd HH:mm') + "`n" + $remainingLabel + $remaining
 }
 return $labels.refreshTime + '--' + "`n" + $remainingLabel + '--'
}
function Update-ResetLabels {
 Update-PlanLabels
 $parts.PrimaryReset.Text = Reset-Label $script:primaryBucket
 $parts.SecondaryReset.Text = Reset-Label $script:secondaryBucket $true
}
function Update-State {
 try {
  if (-not (Test-Path -LiteralPath $StatePath)) { return }
  $raw = [IO.File]::ReadAllText($StatePath, [Text.Encoding]::UTF8)
  if ($raw -eq $script:lastRaw) {
   Update-ResetLabels
   Sync-PetLayout
   if ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $script:lastUpdated -gt 15) { $parts.Heading.Text = $labels.disconnected; $parts.MiniStatus.Text = $labels.miniOffline }
   return
  }; $script:lastRaw = $raw
  $state = $raw | ConvertFrom-Json
  Update-QuotaHide $state
  Update-AutoHide $state
  $script:lastUpdated = [double]$state.updatedAt
  $script:status = $state.status
  $isIdle = $state.status -eq 'idle'
  $isNotification = $state.status -in @('notification', 'needs_input')
  $parts.Dragon.Source = if ($isNotification) { $letterPose } elseif ($isIdle) { $idlePose } else { $thinkingPose }
  $parts.PoseSymbol.Text = if ($isNotification) { [string][char]0x2665 } else { '?' }
  $parts.PoseSymbol.Foreground = if ($isNotification) { '#F44366' } else { '#492C68' }
  $parts.PoseSymbol.Visibility = if ($isNotification -or $state.status -in @('thinking','working')) { 'Visible' } else { 'Collapsed' }
  # A pending message remains visible even when the normal card is collapsed.
  $parts.Card.Visibility = if ($defaults.Minimal -or $isNotification -or $defaults.CardVisible) { 'Visible' } else { 'Collapsed' }
  $parts.MiniStatus.Text = $labels.miniStatus.($state.status)
  $parts.IdlePanel.Visibility = if ($isIdle) { 'Visible' } else { 'Collapsed' }
  $parts.BusyPanel.Visibility = if ($isIdle) { 'Collapsed' } else { 'Visible' }
  $parts.Heading.Text = $labels.($state.status)
  if (-not $parts.Heading.Text) { $parts.Heading.Text = $labels.working }
  $parts.StatusDot.Fill = if ($isNotification) { '#FFD451' } elseif ($state.status -eq 'error') { '#F295AD' } else { '#B8A8E8' }
  $parts.Card.BorderBrush = if ($isNotification) { 'Transparent' } else { '#74688E' }
  $parts.Tokens.Text = ([long]$state.todayTokens).ToString('N0')
  $parts.Footnote.Text = $labels.localDate + ' ' + $state.date
  if ($state.readErrors -gt 0) { $parts.Footnote.Text += ' ' + $labels.partial }
  $parts.TaskTitle.Text = $state.taskTitle
  $modelText = if ($state.taskModel) { $state.taskModel } else { $labels.modelUnknown }
  $effortText = if ($state.taskEffort) { $state.taskEffort } else { $labels.modelUnknown }
  $parts.TaskModel.Text = $labels.modelFormat -f $modelText, $effortText
  $parts.TaskModel.Visibility = if ($state.status -in @('working','thinking','needs_input')) { 'Visible' } else { 'Collapsed' }
  $parts.Activity.Text = if ($isNotification) { $labels.notificationCount -f [Math]::Max(1, [int]$state.notificationCount) } elseif ($state.activeCount -gt 1) { $labels.multi -f $state.activeCount } else { $labels.activity }
  $parts.TaskNote.Text = if ($isNotification) { $labels.messageAction } elseif ($state.statusStale) { $labels.staleStatus } else { $labels.finish }
  $limit = $state.rateLimits
  $p = $limit.primary; $s = $limit.secondary
  $parts.ResetCredits.Text = if ($null -eq $state.resetCreditCount) { '--' } else { $labels.cardCount -f $state.resetCreditCount }
  $rateAge = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - [double]$state.rateUpdatedAt
  $parts.ResetCreditLabel.Text = if ($rateAge -gt 180) { $labels.oldResetCredits } else { $labels.resetCredits }
  $expiredP = $null -ne $p -and [double]$p.resetsAt -gt 0 -and [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() -ge [double]$p.resetsAt
  $expiredS = $null -ne $s -and [double]$s.resetsAt -gt 0 -and [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() -ge [double]$s.resetsAt
  # Rollout fallback uses snake_case; live account endpoint uses camelCase.
  if ($p -and $null -ne $p.used_percent) { $p | Add-Member NoteProperty usedPercent $p.used_percent -Force }
  if ($s -and $null -ne $s.used_percent) { $s | Add-Member NoteProperty usedPercent $s.used_percent -Force }
  if ($p -and $null -ne $p.resets_at) { $p | Add-Member NoteProperty resetsAt $p.resets_at -Force }
  if ($s -and $null -ne $s.resets_at) { $s | Add-Member NoteProperty resetsAt $s.resets_at -Force }
  $expiredP = $p -and [double]$p.resetsAt -gt 0 -and [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() -ge [double]$p.resetsAt
  $expiredS = $s -and [double]$s.resetsAt -gt 0 -and [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() -ge [double]$s.resetsAt
  $pr = if ($p -and $null -ne $p.usedPercent -and -not $expiredP) { [Math]::Max(0, [Math]::Min(100, 100 - [double]$p.usedPercent)) } else { $null }
  $sr = if ($s -and $null -ne $s.usedPercent -and -not $expiredS) { [Math]::Max(0, [Math]::Min(100, 100 - [double]$s.usedPercent)) } else { $null }
  $pt = if ($null -eq $pr) { '--' } else { '{0:0}%' -f $pr }
  $st = if ($null -eq $sr) { '--' } else { '{0:0}%' -f $sr }
  $parts.Quota.Text = $pt
  $parts.WeeklyQuota.Text = $st
  $parts.BusyQuota.Text = "$pt    $st"
  $parts.TaskNote.Visibility = if ($isNotification -or $state.statusStale) { 'Visible' } else { 'Collapsed' }
  $parts.QuotaBar.Value = if ($null -eq $pr) { 0 } else { $pr }
  $parts.WeeklyBar.Value = if ($null -eq $sr) { 0 } else { $sr }
  $parts.QuotaLabel.Text = if ($rateAge -gt 180) { $labels.oldPrimary } else { $labels.primary }
  $parts.WeeklyLabel.Text = if ($rateAge -gt 180) { $labels.oldWeekly } else { $labels.weekly }
  $script:primaryBucket = $p; $script:secondaryBucket = $s
  Update-ResetLabels
  $tip = $labels.coverage -f $state.localCoverage, $state.cachedTokens, $state.outputTokens
  if ($state.localOnly) { $tip += "`n" + $labels.localOnly }
  elseif ($state.accountPaused) { $tip += "`n" + $labels.accountPaused }
  elseif (-not $state.accountConnected -and $state.lastAccountError) { $tip += "`n" + $labels.accountRetry }
  if ($null -ne $state.officialDayTokens) { $tip += "`n" + ($labels.official -f ([long]$state.officialDayTokens).ToString('N0')) }
  if ($isNotification) { $tip = $labels.messageAction + "`n" + $tip }
  if ($state.notificationReadErrors -gt 0) { $tip += "`n" + $labels.notificationPartial }
  if ($state.rateUpdatedAt -gt 0) { $tip += "`n" + $labels.updated + [DateTimeOffset]::FromUnixTimeSeconds([long]$state.rateUpdatedAt).ToOffset([TimeSpan]::FromHours(8)).ToString('MM-dd HH:mm:ss') }
  if ($p.resetsAt) { $tip += "`n" + $labels.reset + [DateTimeOffset]::FromUnixTimeSeconds([long]$p.resetsAt).ToOffset([TimeSpan]::FromHours(8)).ToString('MM-dd HH:mm') }
  if ($s.resetsAt) { $tip += "`n" + $labels.weekReset + [DateTimeOffset]::FromUnixTimeSeconds([long]$s.resetsAt).ToOffset([TimeSpan]::FromHours(8)).ToString('MM-dd HH:mm') }
  $tooltipText = New-Object Windows.Controls.TextBlock
  $tooltipText.Text = $labels.quotaHint + "`n" + $tip; $tooltipText.FontSize = $defaults.FontSize; $tooltipText.MaxWidth = 440; $tooltipText.TextWrapping = 'Wrap'
  $parts.Card.ToolTip = $tooltipText
  if ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - [double]$state.updatedAt -gt 15) { $parts.Heading.Text = $labels.disconnected; $parts.MiniStatus.Text = $labels.miniOffline }
  Sync-PetLayout
  Update-NotificationOutline
  if (-not $PreviewOnly) {
   $dpi = [Windows.Media.VisualTreeHelper]::GetDpi($window)
   $uiState = @{ processId = $PID; scale = $defaults.Scale; status = $script:status; pose = $(if ($isNotification) { 'letter' } elseif ($isIdle) { 'idle' } else { 'thinking' }); notificationCount = $state.notificationCount; visible = $window.IsVisible; updatedAt = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds(); dpiScale = $dpi.DpiScaleX; perMonitorV2 = [PetDpi]::AreDpiAwarenessContextsEqual([PetDpi]::GetThreadDpiAwarenessContext(), [IntPtr]::new(-4)); fontSize = $defaults.FontSize; fontMin = 10; fontMax = 18; panelOpacity = $defaults.PanelOpacity; primaryReset = $parts.PrimaryReset.Text; secondaryReset = $parts.SecondaryReset.Text }
   $uiState.animation = $defaults.Animation
   $uiState.floatY = $parts.Float.Y
   [IO.File]::WriteAllText((Join-Path $runtime 'ui.json'), ($uiState | ConvertTo-Json), [Text.Encoding]::UTF8)
  }
 } catch { $parts.Heading.Text = $labels.reading }
}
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
function Get-MotionSample([string]$kind, [double]$seconds) {
 if ($kind -eq 'person') {
  $wave = [Math]::Sin(2 * [Math]::PI * ($seconds % 1))
  # Keep the motion visible even at the minimum 40% character size.
  return @{ Y = -4 - 4 * $wave; Scale = 1 }
 }
 if ($kind -eq 'heart') {
  $phase = ($seconds % 1.6) / 1.6
  # Circular pulses match both value and slope at the wrap point.
  $width = [Math]::Sin([Math]::PI * 0.065)
  $first = [Math]::Sin([Math]::PI * ($phase - 0.16)) / $width
  $second = [Math]::Sin([Math]::PI * ($phase - 0.34)) / $width
  $beat = [Math]::Exp(-$first * $first) + 0.65 * [Math]::Exp(-$second * $second)
  return @{ Scale = 1 + 0.16 * $beat; Angle = 0; Y = 0 }
 }
 $phase = 2 * [Math]::PI * (($seconds % 4) / 4)
 return @{ Scale = 1; Angle = 9 * [Math]::Sin(2 * $phase); Y = -2.5 * [Math]::Sin($phase) }
}
function Update-PersonMotion([double]$elapsed) {
 if ($null -eq $script:lastMotionTime) { $script:lastMotionTime = $elapsed; $script:personPhase = 0; $script:personSpeed = 1.6 }
 # A double first argument selects Max(double,double); integer 0 rounds 50ms to zero.
 $delta = [Math]::Max(0.0, $elapsed - $script:lastMotionTime)
 $script:lastMotionTime = $elapsed
 if (-not $defaults.Animation -or -not $window.IsVisible) { $parts.Float.Y = 0; $parts.Breath.ScaleY = 1; return }
 $target = if ($script:status -eq 'idle') { 1.6 } else { 2.6 }
 # Integrate a smoothly changing speed instead of replacing elapsed * speed.
 $decay = [Math]::Exp(-5 * $delta)
 $distance = $target * $delta + ($script:personSpeed - $target) * (1 - $decay) / 5
 $script:personSpeed = $target + ($script:personSpeed - $target) * $decay
 $script:personPhase = ($script:personPhase + $distance / (2 * [Math]::PI)) % 1
 $sample = Get-MotionSample 'person' $script:personPhase
 $parts.Float.Y = $sample.Y; $parts.Breath.ScaleY = $sample.Scale
}
function Update-SymbolMotion([double]$seconds) {
 $parts.SymbolScale.ScaleX = 1; $parts.SymbolScale.ScaleY = 1
 $parts.SymbolRotation.Angle = 0; $parts.SymbolFloat.Y = 0
 if (-not $defaults.Animation -or -not $window.IsVisible -or $parts.PoseSymbol.Visibility -ne 'Visible') { return }
 if ($script:status -in @('notification','needs_input')) {
  $sample = Get-MotionSample 'heart' $seconds
  $parts.SymbolScale.ScaleX = $sample.Scale
  $parts.SymbolScale.ScaleY = $sample.Scale
 } elseif ($script:status -in @('thinking','working')) {
  $sample = Get-MotionSample 'question' $seconds
  $parts.SymbolRotation.Angle = $sample.Angle
  $parts.SymbolFloat.Y = $sample.Y
 }
}
$watch = [Diagnostics.Stopwatch]::StartNew()
function Update-PanelInput($cursor = [Windows.Forms.Cursor]::Position) {
 if (!$window.IsVisible) { return }
 $hwnd = [Windows.Interop.WindowInteropHelper]::new($window).Handle
 $pass = $defaults.PassPanel -and $parts.Card.IsVisible -and !$menu.IsOpen
 if ($pass) {
  $target = if ($defaults.Minimal) { $parts.MiniDragon } else { $parts.PoseStage }
  $point = $target.PointFromScreen([Windows.Point]::new($cursor.X,$cursor.Y))
  $pass = !([Windows.Rect]::new($target.RenderSize).Contains($point))
 }
 [PetDpi]::PassClicks($hwnd, $pass)
}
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
 if (-not ($defaults.HideOnQuotaExhausted -and $script:quotaExhausted)) { $window.Show() }
 [Windows.Threading.Dispatcher]::Run()
}
