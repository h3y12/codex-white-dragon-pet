# Motion and notification effects. The dispatcher owns the frame clock.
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
