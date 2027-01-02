# Build the context menu, its controls and the subscription date editor.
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
 $script:autoHideActivity = Get-PlanClock
 Set-MinimalMode $minimalItem.IsChecked
 Keep-InWorkArea
 Save-Settings
})
$menu.FontSize = $defaults.FontSize
function Add-MenuItem([string]$text, [scriptblock]$action, $parent = $menu) {
 $item = New-Object Windows.Controls.MenuItem; $item.Header = $text; $item.Add_Click($action); $parent.Items.Add($item) | Out-Null
}
$menu.MinWidth = 220
$menuStyle = [Windows.Style]::new([Windows.Controls.MenuItem])
$menuStyle.Setters.Add([Windows.Setter]::new([Windows.Controls.Control]::PaddingProperty,[Windows.Thickness]::new(10,5,10,5)))
$menu.Resources.Add([Windows.Controls.MenuItem],$menuStyle)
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
function Sync-ActionMenu($group) {
 $enabled = $defaults[$group.Tag.EnabledKey]
 $mini = $defaults[$group.Tag.MiniKey]
 $group.Tag.Toggle.IsChecked = $enabled
 $group.Tag.Hide.IsChecked = -not $mini
 $group.Tag.Mini.IsChecked = $mini
 $action = if (-not $enabled) { $labels.actionOff } elseif ($mini) { $group.Tag.Mini.Header } else { $group.Tag.Hide.Header }
 $group.Header = $labels.actionSummary -f $group.Tag.Title, $action
}
function New-ActionMenu($title, $enabledKey, $miniKey) {
 $group = New-MenuGroup $title
 $group.Tag = @{Title=$title; EnabledKey=$enabledKey; MiniKey=$miniKey}
 $group.Tag.Toggle = New-MenuGroup $labels.enableAction
 $group.Tag.Hide = New-MenuGroup $labels.hidePet
 $group.Tag.Mini = New-MenuGroup $labels.switchMini
 foreach ($choice in @($group.Tag.Toggle, $group.Tag.Hide, $group.Tag.Mini)) {
  $choice.IsCheckable = $true
  $choice.StaysOpenOnClick = $true
  $choice.Add_Click({
   $parentMenu = $this.Parent
   $keys = $parentMenu.Tag
   if ($this -eq $keys.Toggle) {
    $defaults[$keys.EnabledKey] = [bool]$this.IsChecked
   } else {
    $defaults[$keys.EnabledKey] = $true
    $defaults[$keys.MiniKey] = $this -eq $keys.Mini
   }
   Sync-ActionMenu $parentMenu
   if ($keys.MiniKey -eq 'IdleMini') {
    $script:autoHideActivity = Get-PlanClock
    if ($script:autoMini -eq 'Idle') { Set-AutoMini '' }
   } else {
    Reset-QuotaAction
    $script:lastRaw = ''
    Update-State
   }
   Save-Settings
  })
  $group.Items.Add($choice) | Out-Null
  if ($choice -eq $group.Tag.Toggle) { $group.Items.Add((New-Object Windows.Controls.Separator)) | Out-Null }
 }
 Sync-ActionMenu $group
 return $group
}
$autoHideItem = New-ActionMenu $labels.autoHide 'AutoHide' 'IdleMini'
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
 if ($script:autoMini -eq 'Idle') { Set-AutoMini '' }
 Save-Settings
})
$autoHideDelayPanel.Children.Add($autoHideDelaySlider) | Out-Null
$autoHideDelayItem.Header = $autoHideDelayPanel
$behaviorMenu.Items.Add($autoHideDelayItem) | Out-Null
$quotaHideItem = New-ActionMenu $labels.hideOnQuotaExhausted 'HideOnQuotaExhausted' 'QuotaMini'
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
