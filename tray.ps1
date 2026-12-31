# Tray icon, visibility and automatic hiding policies.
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
