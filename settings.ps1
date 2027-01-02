# Load user preferences and apply preview overrides.
$settingsPath = Join-Path $runtime 'settings.json'
$defaults = @{ Left = $null; Top = $null; Scale = 0.6; Animation = $true; CardVisible = $true; FontSize = 12; PanelOpacity = 95; PlanExpiry = ''; AutoHide = $true; AutoHideMinutes = 30; HideOnQuotaExhausted = $true }
$defaults.Minimal = $false
$defaults.IdleMini = $false
$defaults.QuotaMini = $false
$defaults.Animation = [Windows.SystemParameters]::ClientAreaAnimation
$defaults.PassPanel = $true
if (Test-Path -LiteralPath $settingsPath) {
 try {
  $saved = [IO.File]::ReadAllText($settingsPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
  foreach ($key in @($defaults.Keys)) {
   $value = $saved.$key
   if ($null -eq $value) { continue }
   if ($key -in @('Animation','CardVisible','AutoHide','Minimal','IdleMini','QuotaMini','HideOnQuotaExhausted','PassPanel')) {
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

function Save-Settings {
 if ($PreviewOnly) { return }
 $defaults.Left = $window.Left; $defaults.Top = $window.Top
 [IO.File]::WriteAllText($settingsPath, ($defaults | ConvertTo-Json), [Text.Encoding]::UTF8)
}
