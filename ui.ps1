# Build the window and map collector snapshots to the view.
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
 $window.Width = if ($script:displayMini) { 42 + $parts.MiniDragon.Width + 7 * $defaults.FontSize } else { 304 + 12 * ($defaults.FontSize - 14) }
 Sync-PetLayout
}
function Set-MinimalMode([bool]$enabled) {
 $defaults.Minimal = $enabled
 $script:autoMini = ''
 Set-DisplayedMode $enabled
}
function Set-DisplayedMode([bool]$enabled) {
 $script:displayMini = $enabled
 if ($script:minimalItem) { $minimalItem.IsChecked = $enabled }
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

function Update-PanelInput($cursor = [Windows.Forms.Cursor]::Position) {
 if (!$window.IsVisible) { return }
 $hwnd = [Windows.Interop.WindowInteropHelper]::new($window).Handle
 $pass = $defaults.PassPanel -and $parts.Card.IsVisible -and !$menu.IsOpen
 if ($pass) {
  $target = if ($script:displayMini) { $parts.MiniDragon } else { $parts.PoseStage }
  $point = $target.PointFromScreen([Windows.Point]::new($cursor.X,$cursor.Y))
  $pass = !([Windows.Rect]::new($target.RenderSize).Contains($point))
 }
 [PetDpi]::PassClicks($hwnd, $pass)
}

$script:lastRaw = ''
$script:status = 'idle'
$script:lastUpdated = 0
$script:primaryBucket = $null
$script:secondaryBucket = $null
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
  $parts.Card.Visibility = if ($script:displayMini -or $isNotification -or $defaults.CardVisible) { 'Visible' } else { 'Collapsed' }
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
