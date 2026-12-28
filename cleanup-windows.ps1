[CmdletBinding()]
param(
    [switch]$Deep,
    [switch]$DryRun,
    [switch]$Analyze,
    [switch]$SmartGuard,
    [switch]$ScheduledGuard,
    [switch]$RetryClosedApps,
    [switch]$AppCachesOnly,
    [switch]$AggressiveSafe,
    [switch]$CleanBrowserCaches,
    [switch]$CleanAppCaches,
    [switch]$CleanSpotifyCache,
    [switch]$CleanDiscordCache,
    [switch]$CleanTelegramCache,
    [switch]$CleanSlackCache,
    [switch]$CleanTeamsCache,
    [switch]$CleanZoomCache,
    [switch]$CleanRegistry,
    [switch]$CleanExtraPaths,
    [switch]$CleanDeveloperCaches,
    [switch]$CleanGameCaches,
    [switch]$CleanNvidiaInstallers,
    [switch]$ClearRecycleBin,
    [switch]$Detailed,
    [switch]$Quiet,
    [switch]$OpenReport,
    [switch]$NotifyOnPressure,
    [int]$MinFreeGB = 35,
    [int]$MinFreePercent = 18,
    [string]$GuardDrive = "",
    [int]$TempOlderThanDays = 2,
    [int]$CacheOlderThanDays = 7,
    [int]$LogRetentionDays = 30,
    [ValidateSet("", "Safe", "Gaming", "Deep", "Emergency")]
    [string]$Profile = "",
    [string]$ExtraPathsFile = "",
    [string[]]$ExcludedPaths = @(),
    [string]$LogDir = "",
    [string]$ConfigPath = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Continue"

$encodingHelper = Join-Path $PSScriptRoot "kappasweep-encoding.ps1"
if (Test-Path -LiteralPath $encodingHelper -PathType Leaf) {
    . $encodingHelper
}

$script:KappaSweepVersion = "1.3.4"
$script:DeletedBytes = [int64]0
$script:DeletedItems = 0
$script:PotentialBytes = [int64]0
$script:PotentialItems = 0
$script:LockedItems = 0
$script:FailedItems = 0
$script:TargetResults = New-Object System.Collections.ArrayList
$script:CloseHints = @{}
$script:PreflightResults = New-Object System.Collections.ArrayList
$script:HtmlReportPath = ""
$script:ConfigSource = ""
$script:ConfigLoadWarning = ""
$script:ExcludedPaths = @()
$script:PerDriveThresholds = $null
$script:LastGuardSnapshot = $null
$script:SmartGuardTier = ""
$script:ScheduledGuardStatePath = ""
$script:RetryEnabled = $false
$script:TrackGrowth = $false
$script:SmartGuardSettings = [pscustomobject]@{
    StandardFreeGB                = 50
    DeepFreeGB                    = 0
    EmergencyFreeGB               = 30
    LightCacheOlderThanDays       = 7
    StandardCacheOlderThanDays    = 3
    NotificationMinimumMB         = 100
    ScheduledGuardCooldownMinutes = 45
}
$script:CliParameters = @{}
foreach ($key in $PSBoundParameters.Keys) {
    $script:CliParameters[$key] = $true
}

function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-ConfigProperty {
    param(
        $Object,
        [string]$Name
    )

    if ($null -eq $Object) {
        return $null
    }

    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) {
        return $null
    }

    return $property.Value
}

function Resolve-KappaSweepPath {
    param([string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) {
        return ""
    }

    $expanded = [Environment]::ExpandEnvironmentVariables($Path)
    if ([IO.Path]::IsPathRooted($expanded)) {
        return $expanded
    }

    return (Join-Path $PSScriptRoot $expanded)
}

function Set-StringFromConfig {
    param(
        [string]$Name,
        $Value
    )

    if ($null -eq $Value -or $script:CliParameters.ContainsKey($Name)) {
        return
    }

    Set-Variable -Name $Name -Value ([string]$Value) -Scope Script
}

function Set-IntFromConfig {
    param(
        [string]$Name,
        $Value
    )

    if ($null -eq $Value -or $script:CliParameters.ContainsKey($Name)) {
        return
    }

    Set-Variable -Name $Name -Value ([int]$Value) -Scope Script
}

function Set-SwitchFromConfig {
    param(
        [string]$Name,
        $Value
    )

    if ($null -eq $Value -or $script:CliParameters.ContainsKey($Name)) {
        return
    }

    Set-Variable -Name $Name -Value ([bool]$Value) -Scope Script
}

function Set-StringArrayFromConfig {
    param(
        [string]$Name,
        $Value
    )

    if ($null -eq $Value -or $script:CliParameters.ContainsKey($Name)) {
        return
    }

    Set-Variable -Name $Name -Value @($Value | ForEach-Object { [string]$_ }) -Scope Script
}

function Set-ExcludedPaths {
    param([string[]]$Paths)

    $normalized = New-Object System.Collections.ArrayList
    foreach ($path in @($Paths)) {
        if ([string]::IsNullOrWhiteSpace($path)) {
            continue
        }

        try {
            $fullPath = [IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($path)).TrimEnd("\\")
            if (-not [string]::IsNullOrWhiteSpace($fullPath) -and -not $normalized.Contains($fullPath)) {
                [void]$normalized.Add($fullPath)
            }
        }
        catch {
            Write-Warning "Ignored invalid excluded path: $path"
        }
    }

    $script:ExcludedPaths = @($normalized)
}

function Test-ExcludedPath {
    param([string]$Path)

    if ($script:ExcludedPaths.Count -eq 0 -or [string]::IsNullOrWhiteSpace($Path)) {
        return $false
    }

    try {
        $candidate = [IO.Path]::GetFullPath($Path).TrimEnd("\\")
    }
    catch {
        return $false
    }

    foreach ($excluded in $script:ExcludedPaths) {
        if ($candidate -ieq $excluded -or $candidate.StartsWith("$excluded\", [StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }

    return $false
}

function Get-PerDriveThreshold {
    param(
        [string]$Drive,
        [int]$FallbackFreeGB,
        [int]$FallbackFreePercent
    )

    $result = [pscustomobject]@{
        MinFreeGB      = $FallbackFreeGB
        MinFreePercent = $FallbackFreePercent
    }

    if ($null -eq $script:PerDriveThresholds -or [string]::IsNullOrWhiteSpace($Drive)) {
        return $result
    }

    $driveKey = $Drive.TrimEnd("\\").ToUpperInvariant()
    $entry = Get-ConfigProperty -Object $script:PerDriveThresholds -Name $driveKey
    if ($null -eq $entry) {
        return $result
    }

    if (-not $script:CliParameters.ContainsKey("MinFreeGB")) {
        $configuredGB = Get-ConfigProperty -Object $entry -Name "minFreeGB"
        if ($null -ne $configuredGB) {
            $result.MinFreeGB = [int]$configuredGB
        }
    }

    if (-not $script:CliParameters.ContainsKey("MinFreePercent")) {
        $configuredPercent = Get-ConfigProperty -Object $entry -Name "minFreePercent"
        if ($null -ne $configuredPercent) {
            $result.MinFreePercent = [int]$configuredPercent
        }
    }

    return $result
}

function Set-SmartGuardSettingFromConfig {
    param(
        [string]$Name,
        $Value,
        [int]$Minimum = 0
    )

    if ($null -eq $Value) {
        return
    }

    try {
        $parsed = [int]$Value
        if ($parsed -ge $Minimum) {
            $script:SmartGuardSettings.$Name = $parsed
        }
    }
    catch {
        Write-Warning "Ignored invalid automation setting ${Name}: $Value"
    }
}

function New-LogFolder {
    param([string]$PreferredLogDir)

    $candidates = @()
    if (-not [string]::IsNullOrWhiteSpace($PreferredLogDir)) {
        $candidates += $PreferredLogDir
    }
    if (-not [string]::IsNullOrWhiteSpace($env:ProgramData)) {
        $candidates += (Join-Path $env:ProgramData "CodexWindowsCleanup\Logs")
    }
    if (-not [string]::IsNullOrWhiteSpace($env:TEMP)) {
        $candidates += (Join-Path $env:TEMP "CodexWindowsCleanup\Logs")
    }

    foreach ($candidate in $candidates) {
        try {
            New-Item -ItemType Directory -Path $candidate -Force -ErrorAction Stop | Out-Null
            $testPath = Join-Path $candidate ".kappasweep-write-test"
            Set-Content -LiteralPath $testPath -Value "ok" -Encoding ASCII -ErrorAction Stop
            Remove-Item -LiteralPath $testPath -Force -ErrorAction SilentlyContinue
            return $candidate
        }
        catch {
            continue
        }
    }

    throw "Could not create a log directory."
}

if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
    $defaultConfigPath = Join-Path $PSScriptRoot "kappasweep-config.json"
    if (Test-Path -LiteralPath $defaultConfigPath -PathType Leaf -ErrorAction SilentlyContinue) {
        $ConfigPath = $defaultConfigPath
    }
}
else {
    $ConfigPath = Resolve-KappaSweepPath -Path $ConfigPath
}

# Existing scheduled tasks can still pass the pre-rebrand config path.
if ([IO.Path]::GetFileName($ConfigPath) -ieq 'winsweep-config.json') {
    $rebrandedConfig = Join-Path (Split-Path -Parent $ConfigPath) 'kappasweep-config.json'
    if (Test-Path -LiteralPath $rebrandedConfig -PathType Leaf) {
        $ConfigPath = $rebrandedConfig
    }
}

$config = $null
if (-not [string]::IsNullOrWhiteSpace($ConfigPath)) {
    try {
        if (Test-Path -LiteralPath $ConfigPath -PathType Leaf -ErrorAction Stop) {
            $configFullPath = (Resolve-Path -LiteralPath $ConfigPath -ErrorAction Stop).ProviderPath
            $config = Get-Content -LiteralPath $configFullPath -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            $script:ConfigSource = $configFullPath
        }
        elseif ($script:CliParameters.ContainsKey("ConfigPath")) {
            $script:ConfigLoadWarning = "Config file was not found: $ConfigPath"
        }
    }
    catch {
        $script:ConfigLoadWarning = "Could not read config file: $ConfigPath. $($_.Exception.Message)"
    }
}

if ($null -ne $config) {
    $configuredProfile = Get-ConfigProperty -Object $config -Name "defaultProfile"
    if ($null -ne $configuredProfile -and -not $script:CliParameters.ContainsKey("Profile")) {
        $validProfiles = @("", "Safe", "Gaming", "Deep", "Emergency")
        if ($validProfiles -contains ([string]$configuredProfile)) {
            $Profile = [string]$configuredProfile
        }
        else {
            $script:ConfigLoadWarning = "Config defaultProfile is invalid: $configuredProfile"
        }
    }

    $thresholds = Get-ConfigProperty -Object $config -Name "thresholds"
    Set-IntFromConfig -Name "MinFreeGB" -Value (Get-ConfigProperty -Object $thresholds -Name "minFreeGB")
    Set-IntFromConfig -Name "MinFreePercent" -Value (Get-ConfigProperty -Object $thresholds -Name "minFreePercent")
    Set-IntFromConfig -Name "TempOlderThanDays" -Value (Get-ConfigProperty -Object $thresholds -Name "tempOlderThanDays")
    Set-IntFromConfig -Name "CacheOlderThanDays" -Value (Get-ConfigProperty -Object $thresholds -Name "cacheOlderThanDays")
    Set-IntFromConfig -Name "LogRetentionDays" -Value (Get-ConfigProperty -Object $thresholds -Name "logRetentionDays")
    $script:PerDriveThresholds = Get-ConfigProperty -Object $thresholds -Name "perDrive"

    $automation = Get-ConfigProperty -Object $config -Name "automation"
    $script:RetryEnabled = (Get-ConfigProperty $automation 'retryClosedApps') -eq $true
    $script:TrackGrowth = (Get-ConfigProperty $automation 'trackFolderGrowth') -eq $true
    Set-SmartGuardSettingFromConfig -Name "StandardFreeGB" -Value (Get-ConfigProperty -Object $automation -Name "standardFreeGB") -Minimum 1
    Set-SmartGuardSettingFromConfig -Name "DeepFreeGB" -Value (Get-ConfigProperty -Object $automation -Name "deepFreeGB") -Minimum 0
    Set-SmartGuardSettingFromConfig -Name "EmergencyFreeGB" -Value (Get-ConfigProperty -Object $automation -Name "emergencyFreeGB") -Minimum 1
    Set-SmartGuardSettingFromConfig -Name "LightCacheOlderThanDays" -Value (Get-ConfigProperty -Object $automation -Name "lightCacheOlderThanDays") -Minimum 0
    Set-SmartGuardSettingFromConfig -Name "StandardCacheOlderThanDays" -Value (Get-ConfigProperty -Object $automation -Name "standardCacheOlderThanDays") -Minimum 0
    Set-SmartGuardSettingFromConfig -Name "NotificationMinimumMB" -Value (Get-ConfigProperty -Object $automation -Name "notificationMinimumMB") -Minimum 0
    Set-SmartGuardSettingFromConfig -Name "ScheduledGuardCooldownMinutes" -Value (Get-ConfigProperty -Object $automation -Name "scheduledGuardCooldownMinutes") -Minimum 1

    $features = Get-ConfigProperty -Object $config -Name "features"
    Set-SwitchFromConfig -Name "AggressiveSafe" -Value (Get-ConfigProperty -Object $features -Name "aggressiveSafe")
    Set-SwitchFromConfig -Name "CleanBrowserCaches" -Value (Get-ConfigProperty -Object $features -Name "browserCaches")
    Set-SwitchFromConfig -Name "CleanAppCaches" -Value (Get-ConfigProperty -Object $features -Name "appCaches")
    Set-SwitchFromConfig -Name "CleanSpotifyCache" -Value (Get-ConfigProperty -Object $features -Name "spotifyCache")
    Set-SwitchFromConfig -Name "CleanDiscordCache" -Value (Get-ConfigProperty -Object $features -Name "discordCache")
    Set-SwitchFromConfig -Name "CleanTelegramCache" -Value (Get-ConfigProperty -Object $features -Name "telegramCache")
    Set-SwitchFromConfig -Name "CleanSlackCache" -Value (Get-ConfigProperty -Object $features -Name "slackCache")
    Set-SwitchFromConfig -Name "CleanTeamsCache" -Value (Get-ConfigProperty -Object $features -Name "teamsCache")
    Set-SwitchFromConfig -Name "CleanZoomCache" -Value (Get-ConfigProperty -Object $features -Name "zoomCache")
    Set-SwitchFromConfig -Name "CleanRegistry" -Value (Get-ConfigProperty -Object $features -Name "registry")
    Set-SwitchFromConfig -Name "CleanExtraPaths" -Value (Get-ConfigProperty -Object $features -Name "extraPaths")
    Set-SwitchFromConfig -Name "CleanDeveloperCaches" -Value (Get-ConfigProperty -Object $features -Name "developerCaches")
    Set-SwitchFromConfig -Name "CleanGameCaches" -Value (Get-ConfigProperty -Object $features -Name "gameCaches")
    Set-SwitchFromConfig -Name "CleanNvidiaInstallers" -Value (Get-ConfigProperty -Object $features -Name "nvidiaInstallers")
    Set-SwitchFromConfig -Name "ClearRecycleBin" -Value (Get-ConfigProperty -Object $features -Name "clearRecycleBin")
    Set-SwitchFromConfig -Name "NotifyOnPressure" -Value (Get-ConfigProperty -Object $features -Name "notifyOnPressure")

    $paths = Get-ConfigProperty -Object $config -Name "paths"
    $configuredGuardDrive = Get-ConfigProperty -Object $paths -Name "guardDrive"
    if ($null -ne $configuredGuardDrive -and -not $script:CliParameters.ContainsKey("GuardDrive")) {
        $GuardDrive = [string]$configuredGuardDrive
    }

    $configuredExtraPathsFile = Get-ConfigProperty -Object $paths -Name "extraPathsFile"
    if ($null -ne $configuredExtraPathsFile -and -not $script:CliParameters.ContainsKey("ExtraPathsFile")) {
        $ExtraPathsFile = Resolve-KappaSweepPath -Path ([string]$configuredExtraPathsFile)
    }

    $configuredLogDir = Get-ConfigProperty -Object $paths -Name "logDir"
    if ($null -ne $configuredLogDir -and -not $script:CliParameters.ContainsKey("LogDir")) {
        $LogDir = Resolve-KappaSweepPath -Path ([string]$configuredLogDir)
    }

    Set-StringArrayFromConfig -Name "ExcludedPaths" -Value (Get-ConfigProperty -Object $paths -Name "excludedPaths")
}

Set-ExcludedPaths -Paths $ExcludedPaths
$policyPath = Join-Path $PSScriptRoot 'cache-policy.ps1'
if (-not [IO.File]::Exists($policyPath)) { throw 'Missing cache-policy.ps1. Reopen KappaSweep to repair the engine.' }
. $policyPath
$script:PendingRoot = Join-Path $env:LOCALAPPDATA 'KappaSweep\Pending'
if ($RetryClosedApps) {
    if (-not $script:RetryEnabled -or -not [IO.Directory]::Exists($script:PendingRoot)) { exit 0 }
    $AppCachesOnly = $true
    $SmartGuard = $true
}
if ($AppCachesOnly -and ($null -eq $config -or $script:ConfigLoadWarning)) {
    throw 'App-only cleanup requires a valid configuration.'
}

$LogDir = New-LogFolder -PreferredLogDir $LogDir
$LogStamp = "{0:yyyy-MM-dd-HHmmss-fff}-pid{1}" -f (Get-Date), $PID
$LogFile = Join-Path $LogDir ("cleanup-$LogStamp.log")
$script:ScheduledGuardStatePath = Join-Path (Join-Path (Split-Path -Parent $LogDir) "State") "last-scheduled-guard.json"

function Write-Log {
    param(
        [string]$Message,
        [ValidateSet("INFO", "WARN", "ERROR")]
        [string]$Level = "INFO",
        [switch]$Detail
    )

    $line = "{0:u} [{1}] {2}" -f (Get-Date), $Level, $Message
    try {
        Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8 -ErrorAction Stop
    }
    catch {
        if (-not $Quiet) {
            Write-Host "Could not write to log file: $LogFile"
        }
    }

    if ($Quiet) {
        return
    }

    if ($Detail -and -not $Detailed) {
        return
    }

    if ($Level -eq "INFO" -and -not $Detailed) {
        if ($Message.StartsWith("Skipped missing path")) {
            return
        }
        if ($Message.StartsWith("[dry-run] Would remove")) {
            return
        }
        if ($Message.StartsWith("[dry-run] Would export")) {
            return
        }
    }

    $prefix = switch ($Level) {
        "WARN" { "!" }
        "ERROR" { "x" }
        default { ">" }
    }
    $color = switch ($Level) {
        "WARN" { "Yellow" }
        "ERROR" { "Red" }
        default { "Cyan" }
    }

    Write-Host ("{0} {1}" -f $prefix, $Message) -ForegroundColor $color
}

function Write-Panel {
    param(
        [string]$Title,
        [string[]]$Lines = @()
    )

    if ($Quiet) {
        return
    }

    Write-Host ""
    Write-Host ("== {0} ==" -f $Title) -ForegroundColor Green
    foreach ($line in $Lines) {
        Write-Host ("   {0}" -f $line) -ForegroundColor Gray
    }
}

function Format-ByteSize {
    param([int64]$Bytes)

    if ($Bytes -ge 1GB) {
        return "{0:N2} GB" -f ($Bytes / 1GB)
    }
    if ($Bytes -ge 1MB) {
        return "{0:N2} MB" -f ($Bytes / 1MB)
    }
    if ($Bytes -ge 1KB) {
        return "{0:N2} KB" -f ($Bytes / 1KB)
    }
    return "$Bytes bytes"
}

function Get-TargetCategory {
    param([string]$Label)

    $text = $Label.ToLowerInvariant()
    if ($text -match "chrome|edge|brave|firefox|browser") {
        return "browser"
    }
    if ($text -match "spotify|discord|telegram|slack|teams|zoom") {
        return "app"
    }
    if ($text -match "steam|epic|battle\.net|ea desktop|ubisoft|riot|rockstar|game") {
        return "game"
    }
    if ($text -match "npm|yarn|pnpm|pip|poetry|nuget|gradle") {
        return "developer"
    }
    if ($text -match "nvidia installers") { return "installer" }
    if ($text -match "nvidia|amd|directx|opengl|shader") {
        return "graphics"
    }
    if ($text -match "windows|prefetch|explorer|crash|temp|delivery|update") {
        return "windows"
    }
    if ($text -match "extra") {
        return "extra"
    }
    return "cache"
}

function Get-TargetRisk {
    param([string]$Category)

    switch ($Category) {
        "developer" { return "medium" }
        "game" { return "medium" }
        "installer" { return "medium" }
        "extra" { return "custom" }
        default { return "safe" }
    }
}

function Add-CleanupResult {
    param(
        [string]$Label,
        [string]$Path,
        [int]$Days,
        [int64]$Bytes,
        [int]$Items,
        [int]$Failures,
        [string]$Status
    )

    $category = Get-TargetCategory -Label $Label
    [void]$script:TargetResults.Add([pscustomobject]@{
        Label = $Label
        Path = $Path
        Days = $Days
        Bytes = $Bytes
        Items = $Items
        Failures = $Failures
        Status = $Status
        Category = $category
        Risk = (Get-TargetRisk -Category $category)
    })
}

function Get-CloseHint {
    param([string]$Label)

    $text = $Label.ToLowerInvariant()
    if ($text -match "spotify") {
        return "Close Spotify and run the same KappaSweep action again."
    }
    if ($text -match "telegram") {
        return "Close Telegram Desktop and run the same KappaSweep action again."
    }
    if ($text -match "chrome|edge|brave|firefox|browser") {
        return "Close browsers before browser-cache cleanup."
    }
    if ($text -match "discord|slack|teams|zoom") {
        return "Close chat/meeting apps before app-cache cleanup."
    }
    if ($text -match "steam|epic|battle\.net|ea desktop|ubisoft|riot|rockstar") {
        return "Close game launchers before gaming-cache cleanup."
    }
    if ($text -match "nvidia|amd|directx|opengl|shader") {
        return "Close games and GPU-heavy apps before graphics-cache cleanup."
    }
    return ""
}

function Add-CloseHint {
    param([string]$Label)

    $hint = Get-CloseHint -Label $Label
    if (-not [string]::IsNullOrWhiteSpace($hint)) {
        $script:CloseHints[$hint] = $true
    }
}

function Add-AdminRetryHint {
    $script:CloseHints["Run KappaSweep as administrator if protected Windows or Store app caches are skipped."] = $true
}

function Test-IsLockedResourceException {
    param(
        [System.Exception]$Exception,
        [string]$Path = ""
    )

    $current = $Exception
    while ($null -ne $current) {
        # ERROR_SHARING_VIOLATION and ERROR_LOCK_VIOLATION are normal for open apps.
        if ($current.HResult -in @(-2147024864, -2147024863)) {
            return $true
        }

        $message = [string]$current.Message
        if ($message -match 'being used by another process|used by another process|used by another program|используется другим процессом|используется другой программой') {
            return $true
        }

        # PyInstaller keeps its active runtime DLLs under %TEMP%\_MEI... and reports
        # ERROR_ACCESS_DENIED in Russian Windows instead of a sharing violation.
        if ($current.HResult -eq -2147024891 -and $Path -match '(?i)\\Temp\\_MEI\d+(\\|$)') {
            return $true
        }

        $current = $current.InnerException
    }

    return $false
}

function Test-IsMissingPathException {
    param([System.Exception]$Exception)

    $current = $Exception
    while ($null -ne $current) {
        if ($current -is [System.IO.FileNotFoundException] -or
            $current -is [System.IO.DirectoryNotFoundException] -or
            $current -is [System.Management.Automation.ItemNotFoundException] -or
            $current.HResult -in @(-2147024894, -2147024893)) {
            return $true
        }

        $message = [string]$current.Message
        if ($message -match 'Could not find (a part of )?the path|Cannot find path|Не удается найти (путь|часть пути)') {
            return $true
        }

        $current = $current.InnerException
    }

    return $false
}

function Register-RemovalIssue {
    param(
        [string]$Label,
        [string]$Path,
        [string]$ItemType,
        [System.Exception]$Exception
    )

    if (Test-IsLockedResourceException -Exception $Exception -Path $Path) {
        $script:LockedItems += 1
        Add-CloseHint -Label $Label
        Write-Log "Skipped locked $ItemType for ${Label}: $Path. $($Exception.Message)" "WARN"
        return
    }

    if (Test-IsMissingPathException -Exception $Exception) {
        Write-Log "Skipped already removed $ItemType for ${Label}: $Path." -Detail
        return
    }

    $script:FailedItems += 1
    Write-Log "Cleanup error removing $ItemType for ${Label}: $Path. $($Exception.Message)" "ERROR"
}

function Get-ProfileName {
    if ([string]::IsNullOrWhiteSpace($Profile)) {
        return "custom"
    }
    return $Profile
}

function Show-ScanResults {
    param([string]$Mode)

    $rows = @($script:TargetResults | Where-Object { $_.Bytes -gt 0 } | Sort-Object Bytes -Descending)
    $totalBytes = [int64]0
    $totalItems = 0
    foreach ($row in $rows) {
        $totalBytes += [int64]$row.Bytes
        $totalItems += [int]$row.Items
    }

    $title = if ($Mode -eq "clean") { "Cleaned Results" } else { "Scan Results" }
    $lines = @(
        ("profile: {0}" -f (Get-ProfileName)),
        ("selected: {0} item(s), {1}" -f $totalItems, (Format-ByteSize $totalBytes))
    )

    if ($rows.Count -eq 0) {
        $lines += "no sizeable removable cache found for this profile."
        Write-Panel -Title $title -Lines $lines
        return
    }

    $lines += "top categories:"
    foreach ($row in ($rows | Select-Object -First 12)) {
        $lines += ("{0} | {1} | {2} item(s) | {3}/{4}" -f (Format-ByteSize ([int64]$row.Bytes)), $row.Label, $row.Items, $row.Category, $row.Risk)
        Write-Log ("Result: {0} | {1} | {2} item(s) | {3}/{4} | {5}" -f (Format-ByteSize ([int64]$row.Bytes)), $row.Label, $row.Items, $row.Category, $row.Risk, $row.Path) -Detail
    }

    Write-Panel -Title $title -Lines $lines
}

function Get-DiskSummaryLines {
    param(
        $Before,
        $After
    )

    if ($null -eq $Before -or $null -eq $After) {
        return @()
    }

    if ($DryRun) {
        return @(
            ("disk free: {0} ({1}%)" -f (Format-ByteSize ([int64]$After.FreeBytes)), $After.FreePercent)
        )
    }

    $delta = [int64]$After.FreeBytes - [int64]$Before.FreeBytes
    $deltaText = Format-ByteSize ([Math]::Abs($delta))
    if ($delta -ge 0) {
        $deltaText = "+$deltaText"
    }
    else {
        $deltaText = "-$deltaText"
    }

    return @(
        ("disk before: {0} free ({1}%)" -f (Format-ByteSize ([int64]$Before.FreeBytes)), $Before.FreePercent),
        ("disk after: {0} free ({1}%)" -f (Format-ByteSize ([int64]$After.FreeBytes)), $After.FreePercent),
        ("disk delta: {0}" -f $deltaText)
    )
}

function Show-CloseHints {
    if ($script:CloseHints.Count -eq 0) {
        return
    }

    $lines = @($script:CloseHints.Keys | Sort-Object)
    Write-Panel -Title "Retry Tips" -Lines $lines
}

function Add-PreflightResult {
    param(
        [string]$App,
        [string[]]$Processes,
        [string]$Reason
    )

    $running = @(Get-RunningProcessNames -Processes $Processes)
    if ($running.Count -eq 0) {
        return
    }

    [void]$script:PreflightResults.Add([pscustomobject]@{
        App = $App
        Processes = ($running -join ", ")
        Reason = $Reason
    })

    $script:CloseHints["Close $App before cleanup to free more cache files."] = $true
}

function Invoke-PreflightCheck {
    if ($Quiet) {
        return
    }

    if ($CleanSpotifyCache) {
        Add-PreflightResult -App "Spotify" -Processes @("Spotify") -Reason "Spotify Store/classic cache can be locked while it is running."
    }
    if ($CleanAppCaches -or $CleanTelegramCache -or $AggressiveSafe) {
        Add-PreflightResult -App "Telegram Desktop" -Processes @("Telegram") -Reason "Telegram media cache may stay locked while Telegram is open."
    }
    if ($CleanAppCaches -or $CleanDiscordCache -or $AggressiveSafe) {
        Add-PreflightResult -App "Discord" -Processes @("Discord") -Reason "Discord cache and GPU cache may stay locked."
    }
    if ($CleanAppCaches -or $CleanSlackCache -or $AggressiveSafe) {
        Add-PreflightResult -App "Slack" -Processes @("Slack") -Reason "Slack cache may stay locked."
    }
    if ($CleanAppCaches -or $CleanTeamsCache -or $AggressiveSafe) {
        Add-PreflightResult -App "Microsoft Teams" -Processes @("Teams", "ms-teams") -Reason "Teams cache may stay locked."
    }
    if ($CleanBrowserCaches -or $AggressiveSafe) {
        Add-PreflightResult -App "browsers" -Processes @("chrome", "msedge", "brave", "firefox") -Reason "Browser cache cleanup is skipped while a supported browser is open."
    }
    if ($CleanGameCaches -or $AggressiveSafe) {
        Add-PreflightResult -App "Steam" -Processes @("steam", "steamwebhelper") -Reason "Steam shader/http cache may be active."
        Add-PreflightResult -App "Epic Games Launcher" -Processes @("EpicGamesLauncher") -Reason "Epic webcache may be active."
        Add-PreflightResult -App "Battle.net" -Processes @("Battle.net", "Agent") -Reason "Battle.net cache may be active."
        Add-PreflightResult -App "Riot Client" -Processes @("RiotClientServices", "RiotClientUx", "RiotClientUxRender") -Reason "Riot client cache/logs may be active."
        Add-PreflightResult -App "Ubisoft Connect" -Processes @("UbisoftConnect", "upc") -Reason "Ubisoft launcher cache/logs may be active."
        Add-PreflightResult -App "Rockstar Launcher" -Processes @("Launcher", "RockstarService") -Reason "Rockstar launcher cache/logs may be active."
    }

    if ($script:PreflightResults.Count -eq 0) {
        Write-Log "Preflight: no tracked cache-heavy apps appear to be open." -Detail
        return
    }

    $lines = @()
    foreach ($item in $script:PreflightResults) {
        $lines += ("{0}: {1}" -f $item.App, $item.Reason)
        Write-Log ("Preflight open app: {0}; processes: {1}; reason: {2}" -f $item.App, $item.Processes, $item.Reason) -Detail
    }

    Write-Panel -Title "Preflight" -Lines $lines
}

function ConvertTo-HtmlText {
    param([string]$Text)

    if ($null -eq $Text) {
        return ""
    }

    return [System.Net.WebUtility]::HtmlEncode($Text)
}

function Get-HtmlRows {
    param($Rows)

    $html = New-Object System.Text.StringBuilder
    foreach ($row in $Rows) {
        [void]$html.AppendLine("<tr><td>$(ConvertTo-HtmlText $row.Label)</td><td>$(ConvertTo-HtmlText (Format-ByteSize ([int64]$row.Bytes)))</td><td>$($row.Items)</td><td>$(ConvertTo-HtmlText $row.Category)</td><td>$(ConvertTo-HtmlText $row.Risk)</td><td>$(ConvertTo-HtmlText $row.Status)</td><td>$(ConvertTo-HtmlText $row.Path)</td></tr>")
    }
    return $html.ToString()
}

function Write-HtmlReport {
    param(
        [string]$Mode,
        $Before,
        $After,
        [string[]]$SummaryLines
    )

    try {
        $reportDir = Join-Path $LogDir "Reports"
        New-Item -ItemType Directory -Path $reportDir -Force -ErrorAction Stop | Out-Null
        $reportPath = Join-Path $reportDir ("report-$LogStamp.html")
        $latestPath = Join-Path $reportDir "latest.html"

        $rows = @($script:TargetResults | Where-Object { $_.Bytes -gt 0 } | Sort-Object Bytes -Descending)
        $allRows = @($script:TargetResults | Sort-Object Bytes -Descending)
        $totalBytes = [int64]0
        $totalItems = 0
        foreach ($row in $rows) {
            $totalBytes += [int64]$row.Bytes
            $totalItems += [int]$row.Items
        }

        $preflightHtml = if ($script:PreflightResults.Count -gt 0) {
            (($script:PreflightResults | ForEach-Object { "<li><strong>$(ConvertTo-HtmlText $_.App)</strong>: $(ConvertTo-HtmlText $_.Reason) <span>$(ConvertTo-HtmlText $_.Processes)</span></li>" }) -join "`n")
        }
        else {
            "<li>No tracked cache-heavy apps were detected as open.</li>"
        }

        $tipsHtml = if ($script:CloseHints.Count -gt 0) {
            (($script:CloseHints.Keys | Sort-Object | ForEach-Object { "<li>$(ConvertTo-HtmlText $_)</li>" }) -join "`n")
        }
        else {
            "<li>No retry tips for this run.</li>"
        }

        $summaryHtml = (($SummaryLines | ForEach-Object { "<li>$(ConvertTo-HtmlText $_)</li>" }) -join "`n")
        $topRowsHtml = Get-HtmlRows -Rows ($rows | Select-Object -First 15)
        $allRowsHtml = Get-HtmlRows -Rows $allRows
        $generated = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
        $diskBefore = if ($null -ne $Before) { "{0} ({1}%)" -f (Format-ByteSize ([int64]$Before.FreeBytes)), $Before.FreePercent } else { "unknown" }
        $diskAfter = if ($null -ne $After) { "{0} ({1}%)" -f (Format-ByteSize ([int64]$After.FreeBytes)), $After.FreePercent } else { "unknown" }

        $html = @"
<!doctype html>
<html lang="ru">
<head>
  <meta charset="utf-8">
  <title>KappaSweep Report</title>
  <style>
    :root { color-scheme: light; font-family: Segoe UI, Arial, sans-serif; }
    body { margin: 0; background: #f4f6f8; color: #17212b; }
    main { max-width: 1180px; margin: 0 auto; padding: 28px; }
    header { background: #0f1720; color: white; padding: 24px 28px; border-radius: 8px; }
    h1 { margin: 0 0 8px; font-size: 30px; }
    h2 { margin: 28px 0 12px; font-size: 19px; }
    .meta { color: #c7d1dc; }
    .grid { display: grid; grid-template-columns: repeat(4, minmax(0, 1fr)); gap: 12px; margin-top: 18px; }
    .metric { background: white; border: 1px solid #d9e0e7; border-radius: 8px; padding: 14px; }
    .metric b { display: block; font-size: 22px; margin-top: 5px; }
    section { background: white; border: 1px solid #d9e0e7; border-radius: 8px; padding: 18px; margin-top: 16px; }
    table { width: 100%; border-collapse: collapse; font-size: 13px; }
    th, td { text-align: left; padding: 8px 10px; border-bottom: 1px solid #edf0f3; vertical-align: top; }
    th { background: #f8fafc; color: #3b4652; position: sticky; top: 0; }
    code { background: #edf2f7; padding: 2px 5px; border-radius: 4px; }
    ul { margin: 8px 0 0; padding-left: 20px; }
    li { margin: 5px 0; }
    span { color: #657282; }
    .empty { color: #657282; }
  </style>
</head>
<body>
<main>
  <header>
    <h1>KappaSweep Report</h1>
    <div class="meta">Generated $generated | mode: $(ConvertTo-HtmlText $Mode) | profile: $(ConvertTo-HtmlText (Get-ProfileName)) | version: $script:KappaSweepVersion</div>
  </header>
  <div class="grid">
    <div class="metric">Selected reclaim<b>$(ConvertTo-HtmlText (Format-ByteSize $totalBytes))</b></div>
    <div class="metric">Selected items<b>$totalItems</b></div>
    <div class="metric">Disk before<b>$(ConvertTo-HtmlText $diskBefore)</b></div>
    <div class="metric">Disk after<b>$(ConvertTo-HtmlText $diskAfter)</b></div>
  </div>
  <section>
    <h2>Summary</h2>
    <ul>$summaryHtml</ul>
    <p>Log file: <code>$(ConvertTo-HtmlText $LogFile)</code></p>
  </section>
  <section>
    <h2>Preflight</h2>
    <ul>$preflightHtml</ul>
  </section>
  <section>
    <h2>Top Results</h2>
    <table>
      <thead><tr><th>Target</th><th>Size</th><th>Items</th><th>Category</th><th>Risk</th><th>Status</th><th>Path</th></tr></thead>
      <tbody>$topRowsHtml</tbody>
    </table>
  </section>
  <section>
    <h2>Retry Tips</h2>
    <ul>$tipsHtml</ul>
  </section>
  <section>
    <h2>All Targets</h2>
    <table>
      <thead><tr><th>Target</th><th>Size</th><th>Items</th><th>Category</th><th>Risk</th><th>Status</th><th>Path</th></tr></thead>
      <tbody>$allRowsHtml</tbody>
    </table>
  </section>
</main>
</body>
</html>
"@

        Set-Content -LiteralPath $reportPath -Value $html -Encoding UTF8 -ErrorAction Stop
        Copy-Item -LiteralPath $reportPath -Destination $latestPath -Force -ErrorAction Stop
        $jsonPath = [IO.Path]::ChangeExtension($reportPath, '.json')
        [ordered]@{
            schemaVersion = 1
            kind = 'cleanup'
            generated = (Get-Date).ToString('o')
            version = $script:KappaSweepVersion
            mode = $Mode
            profile = (Get-ProfileName)
            totalBytes = $totalBytes
            totalItems = $totalItems
            before = $Before
            after = $After
            results = $allRows
            tips = @($script:CloseHints.Keys | Sort-Object)
        } | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $jsonPath -Encoding UTF8 -ErrorAction Stop
        $script:HtmlReportPath = $reportPath
        Write-Log "HTML report saved: $reportPath"

        if ($OpenReport -and -not $Quiet) {
            $chromeOpener = Join-Path $PSScriptRoot "open-report-in-chrome.ps1"
            if (Test-Path -LiteralPath $chromeOpener -PathType Leaf) {
                & $chromeOpener -Path $reportPath
            }
            else {
                Start-Process -FilePath $reportPath -ErrorAction SilentlyContinue
            }
        }
    }
    catch {
        Write-Log "Could not write HTML report. $($_.Exception.Message)" "WARN"
    }
}

function Get-DriveSnapshot {
    param([string]$Drive)

    if ([string]::IsNullOrWhiteSpace($Drive)) {
        $Drive = $env:SystemDrive
    }

    if ([string]::IsNullOrWhiteSpace($Drive)) {
        return $null
    }

    $driveName = $Drive.TrimEnd("\")
    if ($driveName.Length -eq 1) {
        $driveName = "$driveName`:"
    }

    try {
        $disk = Get-CimInstance -ClassName Win32_LogicalDisk -Filter ("DeviceID='{0}'" -f $driveName) -ErrorAction Stop
        if ($null -ne $disk -and [int64]$disk.Size -gt 0) {
            $freeBytes = [int64]$disk.FreeSpace
            $totalBytes = [int64]$disk.Size
            $freePercent = [Math]::Round(($freeBytes / $totalBytes) * 100, 1)

            return [pscustomobject]@{
                Drive = $driveName
                FreeBytes = $freeBytes
                TotalBytes = $totalBytes
                FreePercent = $freePercent
            }
        }
    }
    catch {
        Write-Log "CIM drive lookup failed for $Drive. Trying PSDrive fallback. $($_.Exception.Message)" "WARN" -Detail
    }

    try {
        $psDriveName = $driveName.TrimEnd(":")
        $psDrive = Get-PSDrive -Name $psDriveName -PSProvider FileSystem -ErrorAction Stop
        $freeBytes = [int64]$psDrive.Free
        $usedBytes = [int64]$psDrive.Used
        $totalBytes = $freeBytes + $usedBytes
        if ($totalBytes -gt 0) {
            $freePercent = [Math]::Round(($freeBytes / $totalBytes) * 100, 1)

            return [pscustomobject]@{
                Drive = $driveName
                FreeBytes = $freeBytes
                TotalBytes = $totalBytes
                FreePercent = $freePercent
            }
        }

        Write-Log "PSDrive lookup returned an empty disk size for $Drive. Trying DriveInfo fallback." "WARN" -Detail
    }
    catch {
        Write-Log "PSDrive lookup failed for $Drive. Trying DriveInfo fallback. $($_.Exception.Message)" "WARN" -Detail
    }

    try {
        $root = "$($driveName.TrimEnd(':')):\"
        $driveInfo = New-Object -TypeName System.IO.DriveInfo -ArgumentList $root
        if (-not $driveInfo.IsReady -or $driveInfo.TotalSize -le 0) {
            return $null
        }

        $freeBytes = [int64]$driveInfo.AvailableFreeSpace
        $totalBytes = [int64]$driveInfo.TotalSize
        $freePercent = [Math]::Round(($freeBytes / $totalBytes) * 100, 1)

        return [pscustomobject]@{
            Drive = $driveName
            FreeBytes = $freeBytes
            TotalBytes = $totalBytes
            FreePercent = $freePercent
        }
    }
    catch {
        Write-Log "Could not read drive information for $Drive. $($_.Exception.Message)" "WARN"
        return $null
    }
}

function Test-ShouldRunSmartGuard {
    param(
        [string]$Drive,
        [int]$MinimumFreeGB,
        [int]$MinimumFreePercent
    )

    $snapshot = Get-DriveSnapshot -Drive $Drive
    $script:LastGuardSnapshot = $snapshot
    if ($null -eq $snapshot) {
        Write-Log "Smart guard could not read disk state, skipping cleanup." "WARN"
        return $false
    }

    $freeGB = $snapshot.FreeBytes / 1GB
    Write-Panel -Title "Disk Pressure" -Lines @(
        ("{0}: {1} free of {2} ({3}%)" -f $snapshot.Drive, (Format-ByteSize $snapshot.FreeBytes), (Format-ByteSize $snapshot.TotalBytes), $snapshot.FreePercent),
        ("threshold: below {0} GB or below {1}%" -f $MinimumFreeGB, $MinimumFreePercent)
    )

    if ($freeGB -lt $MinimumFreeGB) {
        Write-Log ("Smart guard triggered: {0} has only {1} GB free." -f $snapshot.Drive, $freeGB)
        return $true
    }

    if ($snapshot.FreePercent -lt $MinimumFreePercent) {
        Write-Log ("Smart guard triggered: {0} has only {1}% free." -f $snapshot.Drive, $snapshot.FreePercent)
        return $true
    }

    Write-Log ("Smart guard skipped cleanup: {0} still has {1} free ({2}%)." -f $snapshot.Drive, (Format-ByteSize $snapshot.FreeBytes), $snapshot.FreePercent)
    return $false
}

function Set-SmartGuardTier {
    param($Snapshot)

    if ($null -eq $Snapshot) {
        return
    }

    $freeGB = $Snapshot.FreeBytes / 1GB
    $tier = "light"
    $effectiveTempDays = [Math]::Max($TempOlderThanDays, 1)
    $effectiveCacheDays = [Math]::Max($CacheOlderThanDays, $script:SmartGuardSettings.LightCacheOlderThanDays)
    if ($freeGB -lt $script:SmartGuardSettings.EmergencyFreeGB) {
        $tier = "emergency"
        $effectiveTempDays = 0
        $effectiveCacheDays = 0
    }
    elseif ($freeGB -lt $script:SmartGuardSettings.DeepFreeGB) {
        # Deep caches, not the weekly DISM job, and never fresh temp files.
        $tier = "deep"
        $effectiveCacheDays = 0
    }
    elseif ($freeGB -lt $script:SmartGuardSettings.StandardFreeGB) {
        $tier = "standard"
        $effectiveTempDays = [Math]::Max($TempOlderThanDays, 1)
        $effectiveCacheDays = [Math]::Max($CacheOlderThanDays, $script:SmartGuardSettings.StandardCacheOlderThanDays)
    }

    Set-Variable -Name "TempOlderThanDays" -Value $effectiveTempDays -Scope Script
    Set-Variable -Name "CacheOlderThanDays" -Value $effectiveCacheDays -Scope Script
    $script:SmartGuardTier = $tier
    Write-Log "Smart guard tier: $tier. $($Snapshot.Drive) has $([math]::Round($freeGB,2)) GB free; temp age=$effectiveTempDays day(s), cache age=$effectiveCacheDays day(s)."
    Write-Panel -Title "Pressure policy" -Lines @(
        ("tier: $tier"),
        ("temp: older than $effectiveTempDays day(s)"),
        ("cache: older than $effectiveCacheDays day(s)")
    )
}

function Test-RecentScheduledGuard {
    if ([string]::IsNullOrWhiteSpace($script:ScheduledGuardStatePath) -or
        -not (Test-Path -LiteralPath $script:ScheduledGuardStatePath -PathType Leaf -ErrorAction SilentlyContinue)) {
        return $false
    }

    try {
        $state = Get-Content -LiteralPath $script:ScheduledGuardStatePath -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        $startedAt = [DateTimeOffset]::Parse(
            [string](Get-ConfigProperty -Object $state -Name "startedAtUtc"),
            [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::RoundtripKind
        ).ToUniversalTime()
        $elapsedMinutes = ([DateTimeOffset]::UtcNow - $startedAt).TotalMinutes
        $cooldownMinutes = $script:SmartGuardSettings.ScheduledGuardCooldownMinutes

        if ($elapsedMinutes -ge 0 -and $elapsedMinutes -lt $cooldownMinutes) {
            Write-Log ("Scheduled guard skipped: another scheduled guard started {0:N0} minute(s) ago; cooldown is {1} minute(s)." -f $elapsedMinutes, $cooldownMinutes)
            return $true
        }
    }
    catch {
        Write-Log "Could not read scheduled guard state. Continuing safely. $($_.Exception.Message)" "WARN"
    }

    return $false
}

function Save-ScheduledGuardState {
    if ([string]::IsNullOrWhiteSpace($script:ScheduledGuardStatePath)) {
        return
    }

    try {
        $stateFolder = Split-Path -Parent $script:ScheduledGuardStatePath
        New-Item -ItemType Directory -Path $stateFolder -Force -ErrorAction Stop | Out-Null
        $state = [ordered]@{
            startedAtUtc = [DateTimeOffset]::UtcNow.ToString("o")
            processId = $PID
            version = $script:KappaSweepVersion
        }
        $state | ConvertTo-Json | Set-Content -LiteralPath $script:ScheduledGuardStatePath -Encoding UTF8 -ErrorAction Stop
    }
    catch {
        Write-Log "Could not save scheduled guard state. Continuing safely. $($_.Exception.Message)" "WARN"
    }
}

function Get-NotificationLabel {
    param([string]$Label)

    $labels = @{
        "user temp" = "временные файлы"
        "local app temp" = "временные файлы приложений"
        "Windows temp" = "временные файлы Windows"
        "Windows error reports" = "отчёты об ошибках Windows"
        "DirectX shader cache" = "кэш шейдеров DirectX"
        "Windows Update download cache" = "кэш Windows Update"
        "Delivery Optimization cache" = "кэш оптимизации доставки"
        "Microsoft Edge cache" = "кэш Microsoft Edge"
        "Google Chrome cache" = "кэш Google Chrome"
        "Brave cache" = "кэш Brave"
        "Firefox cache" = "кэш Firefox"
    }

    if ($labels.ContainsKey($Label)) {
        return $labels[$Label]
    }

    return $Label
}

function Show-CleanupNotification {
    param($After)

    if (-not $NotifyOnPressure -or $Quiet) {
        return
    }

    $minimumBytes = [int64]$script:SmartGuardSettings.NotificationMinimumMB * 1MB
    if ($script:DeletedBytes -lt $minimumBytes) {
        Write-Log "Skipped cleanup notification: reclaimed less than $($script:SmartGuardSettings.NotificationMinimumMB) MB." -Detail
        return
    }

    try {
        $rows = @($script:TargetResults | Where-Object { $_.Bytes -gt 0 } | Sort-Object Bytes -Descending)
        $title = "KappaSweep: очистка завершена"
        if ($script:DeletedItems -gt 0) {
            $notificationText = "Освобождено: $(Format-ByteSize $script:DeletedBytes). Удалено: $($script:DeletedItems) объектов."
            $categories = @(
                foreach ($row in ($rows | Select-Object -First 3)) {
                    "$(Get-NotificationLabel -Label $row.Label) ($(Format-ByteSize ([int64]$row.Bytes)))"
                }
            )
            if ($categories.Count -gt 0) {
                $notificationText += "`nОчищено: $($categories -join ', ')."
            }
        }
        else {
            $notificationText = "Безопасный кэш для удаления не найден."
        }

        if ($null -ne $After) {
            $notificationText += "`n$($After.Drive): свободно $(Format-ByteSize ([int64]$After.FreeBytes)) ($($After.FreePercent)%)."
        }

        if ($notificationText.Length -gt 240) {
            $notificationText = $notificationText.Substring(0, 237) + "..."
        }
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        Add-Type -AssemblyName System.Drawing -ErrorAction Stop
        $notify = New-Object System.Windows.Forms.NotifyIcon
        $notify.Icon = [System.Drawing.SystemIcons]::Information
        $notify.BalloonTipIcon = [System.Windows.Forms.ToolTipIcon]::Info
        $notify.BalloonTipTitle = $title
        $notify.BalloonTipText = $notificationText
        $notify.Visible = $true
        $notify.ShowBalloonTip(7000)
        Start-Sleep -Seconds 7
        $notify.Dispose()
    }
    catch {
        Write-Log "Could not show cleanup notification. $($_.Exception.Message)" "WARN"
    }
}

function Test-SafeCleanupDirectory {
    param([string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) {
        return $false
    }

    try {
        $fullPath = [IO.Path]::GetFullPath($Path).TrimEnd("\")
        $rootPath = [IO.Path]::GetPathRoot($fullPath).TrimEnd("\")
    }
    catch {
        return $false
    }

    if ([string]::IsNullOrWhiteSpace($fullPath) -or [string]::IsNullOrWhiteSpace($rootPath)) {
        return $false
    }

    if ($fullPath -ieq $rootPath) {
        return $false
    }

    if ($fullPath.Length -lt ($rootPath.Length + 4)) {
        return $false
    }

    $forbidden = New-Object System.Collections.ArrayList
    if (-not [string]::IsNullOrWhiteSpace($env:SystemDrive)) {
        [void]$forbidden.Add("$($env:SystemDrive)\")
        [void]$forbidden.Add((Join-Path "$($env:SystemDrive)\" "Users"))
    }
    foreach ($candidate in @($env:USERPROFILE, $env:PUBLIC, $env:SystemRoot, $env:ProgramFiles, ${env:ProgramFiles(x86)})) {
        if (-not [string]::IsNullOrWhiteSpace($candidate)) {
            [void]$forbidden.Add($candidate)
        }
    }

    foreach ($candidate in $forbidden) {
        try {
            $candidateFull = [IO.Path]::GetFullPath($candidate).TrimEnd("\")
            if ($fullPath -ieq $candidateFull) {
                return $false
            }
        }
        catch {
            continue
        }
    }

    return $true
}

function Remove-OldContents {
    param(
        [string]$Label,
        [string]$Path,
        [int]$OlderThanDays,
        [string[]]$Processes = @()
    )

    if (-not (Test-SafeCleanupDirectory -Path $Path)) {
        Write-Log "Skipped unsafe or empty path for ${Label}: $Path" "WARN"
        Add-CleanupResult -Label $Label -Path $Path -Days $OlderThanDays -Bytes 0 -Items 0 -Failures 0 -Status "unsafe"
        return
    }

    if (Test-ExcludedPath -Path $Path) {
        Write-Log "Skipped excluded path for ${Label}: $Path"
        Add-CleanupResult -Label $Label -Path $Path -Days $OlderThanDays -Bytes 0 -Items 0 -Failures 0 -Status "excluded"
        return
    }

    try {
        $pathExists = Test-Path -LiteralPath $Path -PathType Container -ErrorAction Stop
    }
    catch {
        Write-Log "Skipped inaccessible path for ${Label}: $Path. $($_.Exception.Message)" "WARN"
        Add-AdminRetryHint
        Add-CleanupResult -Label $Label -Path $Path -Days $OlderThanDays -Bytes 0 -Items 0 -Failures 0 -Status "inaccessible"
        return
    }

    if (-not $pathExists) {
        Write-Log "Skipped missing path for ${Label}: $Path"
        Add-CleanupResult -Label $Label -Path $Path -Days $OlderThanDays -Bytes 0 -Items 0 -Failures 0 -Status "missing"
        return
    }

    $cutoff = (Get-Date).AddDays(-[Math]::Abs($OlderThanDays))
    $targetBytes = [int64]0
    $targetItems = 0
    $targetFailures = 0
    $actionVerb = if ($DryRun) { "Scanning" } else { "Cleaning" }
    if ($DryRun) {
        Write-Log "$actionVerb $Label older than $OlderThanDays day(s): $Path" -Detail
    }
    else {
        Write-Log "$actionVerb $Label older than $OlderThanDays day(s): $Path"
    }

    # Keep one directory's enumerator per nesting level. Never follow junctions.
    $stack = [Collections.Generic.Stack[object]]::new()
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $nextCheck = 0L
    $visited = 0
    try {
        $stack.Push(@{ Dir=[IO.DirectoryInfo]::new($Path); Iterator=$null })
        while ($stack.Count) {
            if (++$visited -gt 150000 -or $watch.Elapsed.TotalSeconds -gt 45) {
                Write-Log "Stopped at scan limit for $Label." "WARN"
                $script:LockedItems++
                break
            }
            if ($Processes -and $watch.ElapsedMilliseconds -ge $nextCheck) {
                if (@(Get-RunningProcessNames $Processes).Count) {
                    Write-Log "Application reopened; stopping $Label."
                    $script:AppReopened = $true
                    break
                }
                $nextCheck = $watch.ElapsedMilliseconds + 150
            }
            $frame = $stack.Peek()
            try {
                if ($null -eq $frame.Iterator) {
                    if (-not (Test-PlainDirectory $frame.Dir.FullName)) { [void]$stack.Pop(); continue }
                    $frame.Iterator = $frame.Dir.EnumerateFileSystemInfos().GetEnumerator()
                }
                $hasNext = $frame.Iterator.MoveNext()
            } catch {
                if ($frame.Iterator) { $frame.Iterator.Dispose() }
                [void]$stack.Pop()
                $script:LockedItems++
                Write-Log "Skipped inaccessible directory for $Label. $_" "WARN"
                continue
            }
            if (-not $hasNext) {
                $frame.Iterator.Dispose()
                [void]$stack.Pop()
                if (-not $stack.Count -or $Processes -or $frame.Dir.LastWriteTime -ge $cutoff) { continue }
                try {
                    if (-not (Test-PlainDirectory $frame.Dir.FullName)) { continue }
                    if ($DryRun) { continue }
                    [IO.Directory]::Delete($frame.Dir.FullName, $false)
                    $script:DeletedItems++
                    $targetItems++
                } catch [IO.IOException] { } # Nonempty or busy. Never remove recursively.
                catch { $script:LockedItems++ }
                continue
            }
            $file = $frame.Iterator.Current
            if (($file.Attributes -band 1024) -or (Test-ExcludedPath $file.FullName)) { continue }
            if ($file -is [IO.DirectoryInfo]) {
                if ($stack.Count -lt 64) { $stack.Push(@{ Dir=$file; Iterator=$null }) }
                continue
            }
            if ($file.LastWriteTime -ge $cutoff) { continue }
            try {
                $length = $file.Length
                if ($DryRun) {
                    $script:PotentialBytes += $length
                    $script:PotentialItems++
                } else {
                    if (-not (Test-PlainDirectory $file.DirectoryName) -or ([IO.File]::GetAttributes($file.FullName) -band 1024)) { continue }
                    [IO.File]::Delete($file.FullName)
                    $script:DeletedBytes += $length
                    $script:DeletedItems++
                }
                $targetBytes += $length
                $targetItems++
            } catch {
                $targetFailures++
                Register-RemovalIssue -Label $Label -Path $file.FullName -ItemType "file" -Exception $_.Exception
            }
        }
    } finally {
        foreach ($frame in $stack) { if ($frame.Iterator) { $frame.Iterator.Dispose() } }
    }

    if ($targetItems -gt 0) {
        if ($DryRun) {
            Write-Log ("Would clean {0}: {1} item(s), about {2}." -f $Label, $targetItems, (Format-ByteSize $targetBytes))
        }
        else {
            Write-Log ("Cleaned {0}: {1} item(s), about {2}." -f $Label, $targetItems, (Format-ByteSize $targetBytes))
        }
    }

    $status = if ($targetItems -gt 0) {
        if ($DryRun) { "would clean" } else { "cleaned" }
    }
    else {
        "empty"
    }
    Add-CleanupResult -Label $Label -Path $Path -Days $OlderThanDays -Bytes $targetBytes -Items $targetItems -Failures $targetFailures -Status $status
}

function Add-Target {
    param(
        [System.Collections.ArrayList]$Targets,
        [string]$Label,
        [string]$Path,
        [int]$Days
    )

    if ([string]::IsNullOrWhiteSpace($Path)) {
        return
    }

    [void]$Targets.Add([pscustomobject]@{
        Label = $Label
        Path = $Path
        Days = $Days
    })
}

function Get-RunningProcessNames {
    param([string[]]$Processes)

    $running = @()
    foreach ($processName in $Processes) {
        $running += @(Get-Process -Name $processName -ErrorAction SilentlyContinue | ForEach-Object { $_.ProcessName })
    }

    return @($running | Sort-Object -Unique)
}

function Test-AppCacheCleanupAllowed {
    param(
        [string]$App,
        [string[]]$Processes,
        [string]$ResultLabel
    )

    $running = @(Get-RunningProcessNames -Processes $Processes)
    if ($running.Count -eq 0) {
        return $true
    }

    $processList = $running -join ", "
    Write-Log "Skipped $App cache cleanup because the application is open: $processList."
    $script:CloseHints["$App cache skipped because it is open: $processList."] = $true
    Add-CleanupResult -Label $ResultLabel -Path "open processes: $processList" -Days $CacheOlderThanDays -Bytes 0 -Items 0 -Failures 0 -Status "app open"
    return $false
}

function Test-BrowserCacheCleanupAllowed {
    return (Test-AppCacheCleanupAllowed -App "browser" -Processes @("msedge", "brave", "firefox") -ResultLabel "browser cache")
}

function Add-WildcardTargets {
    param(
        [System.Collections.ArrayList]$Targets,
        [string]$Label,
        [string]$Pattern,
        [int]$Days
    )

    if ([string]::IsNullOrWhiteSpace($Pattern)) {
        return
    }

    try {
        Get-ChildItem -Path $Pattern -Directory -ErrorAction SilentlyContinue | ForEach-Object {
            Add-Target -Targets $Targets -Label $Label -Path $_.FullName -Days $Days
        }
    }
    catch {
        Write-Log "Could not resolve browser cache pattern: $Pattern. $($_.Exception.Message)" "WARN"
    }
}

function Add-SpotifyCacheTargets {
    param(
        [System.Collections.ArrayList]$Targets,
        [int]$Days
    )

    $message = "Spotify cache cleanup is disabled by the safety policy. Use Spotify storage settings for any manual download cleanup."
    Write-Log $message
    $script:CloseHints[$message] = $true
    Add-CleanupResult -Label "Spotify cache" -Path "disabled by safety policy" -Days $Days -Bytes 0 -Items 0 -Failures 0 -Status "disabled"
}

function Add-DiscordCacheTargets {
    param(
        [System.Collections.ArrayList]$Targets,
        [int]$Days
    )

    foreach ($discordName in @("discord", "discordptb", "discordcanary")) {
        Add-Target -Targets $Targets -Label "$discordName cache" -Path (Join-Path $env:APPDATA "$discordName\Cache") -Days $Days
        Add-Target -Targets $Targets -Label "$discordName code cache" -Path (Join-Path $env:APPDATA "$discordName\Code Cache") -Days $Days
        Add-Target -Targets $Targets -Label "$discordName GPU cache" -Path (Join-Path $env:APPDATA "$discordName\GPUCache") -Days $Days
    }
}

function Add-SlackCacheTargets {
    param(
        [System.Collections.ArrayList]$Targets,
        [int]$Days
    )

    Add-Target -Targets $Targets -Label "Slack cache" -Path (Join-Path $env:APPDATA "Slack\Cache") -Days $Days
    Add-Target -Targets $Targets -Label "Slack code cache" -Path (Join-Path $env:APPDATA "Slack\Code Cache") -Days $Days
    Add-Target -Targets $Targets -Label "Slack GPU cache" -Path (Join-Path $env:APPDATA "Slack\GPUCache") -Days $Days
}

function Add-TelegramCacheTargets {
    param(
        [System.Collections.ArrayList]$Targets,
        [int]$Days
    )

    Add-Target -Targets $Targets -Label "Telegram Desktop cache" -Path (Join-Path $env:APPDATA "Telegram Desktop\tdata\user_data\cache") -Days $Days
    Add-Target -Targets $Targets -Label "Telegram Desktop media cache" -Path (Join-Path $env:APPDATA "Telegram Desktop\tdata\user_data\media_cache") -Days $Days
}

function Add-ZoomCacheTargets {
    param(
        [System.Collections.ArrayList]$Targets,
        [int]$Days
    )

    Add-Target -Targets $Targets -Label "Zoom webview cache" -Path (Join-Path $env:APPDATA "Zoom\data\WebviewCache") -Days $Days
}

function Add-TeamsCacheTargets {
    param(
        [System.Collections.ArrayList]$Targets,
        [int]$Days
    )

    Add-Target -Targets $Targets -Label "Microsoft Teams cache" -Path (Join-Path $env:APPDATA "Microsoft\Teams\Cache") -Days $Days
    Add-Target -Targets $Targets -Label "Microsoft Teams code cache" -Path (Join-Path $env:APPDATA "Microsoft\Teams\Code Cache") -Days $Days
    Add-Target -Targets $Targets -Label "Microsoft Teams GPU cache" -Path (Join-Path $env:APPDATA "Microsoft\Teams\GPUCache") -Days $Days
    Add-WildcardTargets -Targets $Targets -Label "new Teams package cache" -Pattern (Join-Path $env:LOCALAPPDATA "Packages\MSTeams_*\LocalCache\Microsoft\MSTeams\Cache") -Days $Days
}

function Add-RazerCacheTargets {
    param(
        [System.Collections.ArrayList]$Targets,
        [int]$Days
    )

    Add-Target -Targets $Targets -Label "Razer app cache" -Path (Join-Path $env:LOCALAPPDATA "Razer\RazerAppEngine\User Data\Default\Cache") -Days $Days
    Add-Target -Targets $Targets -Label "Razer app code cache" -Path (Join-Path $env:LOCALAPPDATA "Razer\RazerAppEngine\User Data\Default\Code Cache") -Days $Days
    Add-Target -Targets $Targets -Label "Razer app GPU cache" -Path (Join-Path $env:LOCALAPPDATA "Razer\RazerAppEngine\User Data\Default\GPUCache") -Days $Days
    Add-Target -Targets $Targets -Label "Razer app service worker cache" -Path (Join-Path $env:LOCALAPPDATA "Razer\RazerAppEngine\User Data\Default\Service Worker\CacheStorage") -Days $Days
    Add-Target -Targets $Targets -Label "Razer app logs" -Path (Join-Path $env:LOCALAPPDATA "Razer\RazerAppEngine\User Data\Logs") -Days $Days
}

function Add-AppCacheTargets {
    param(
        [System.Collections.ArrayList]$Targets,
        [int]$Days
    )

    if ($CleanSlackCache -and (Test-AppCacheCleanupAllowed -App "Slack" -Processes @("Slack") -ResultLabel "Slack cache")) {
        Add-SlackCacheTargets -Targets $Targets -Days $Days
    }
    if ($CleanZoomCache -and (Test-AppCacheCleanupAllowed -App "Zoom" -Processes @("Zoom") -ResultLabel "Zoom cache")) {
        Add-ZoomCacheTargets -Targets $Targets -Days $Days
    }
    if ($CleanTeamsCache -and (Test-AppCacheCleanupAllowed -App "Microsoft Teams" -Processes @("Teams", "ms-teams") -ResultLabel "Microsoft Teams cache")) {
        Add-TeamsCacheTargets -Targets $Targets -Days $Days
    }
    if (Test-AppCacheCleanupAllowed -App "Razer" -Processes @("RazerAppEngine", "RazerCentral", "razerwdl") -ResultLabel "Razer app cache") {
        Add-RazerCacheTargets -Targets $Targets -Days $Days
    }
}

function Add-SystemCacheTargets {
    param(
        [System.Collections.ArrayList]$Targets,
        [int]$Days
    )

    Add-Target -Targets $Targets -Label "Explorer thumbnail/icon cache" -Path (Join-Path $env:LOCALAPPDATA "Microsoft\Windows\Explorer") -Days $Days
    Add-Target -Targets $Targets -Label "user crash dumps" -Path (Join-Path $env:LOCALAPPDATA "CrashDumps") -Days $Days
    Add-Target -Targets $Targets -Label "Windows Prefetch" -Path (Join-Path $env:SystemRoot "Prefetch") -Days ([Math]::Max($Days, 7))
    if (@(Get-RunningProcessNames @('gameoverlayui','gameoverlayui64','XCom2','Marvel-Win64-Shipping','MarvelRivals')).Count) {
        Write-Log 'Skipped graphics caches while a game or Steam overlay is running.'
        return
    }
    Add-Target -Targets $Targets -Label "DirectX shader cache" -Path (Join-Path $env:LOCALAPPDATA "D3DSCache") -Days $Days
    Add-Target -Targets $Targets -Label "NVIDIA DirectX cache" -Path (Join-Path $env:LOCALAPPDATA "NVIDIA\DXCache") -Days $Days
    Add-Target -Targets $Targets -Label "NVIDIA OpenGL cache" -Path (Join-Path $env:LOCALAPPDATA "NVIDIA\GLCache") -Days $Days
    Add-Target -Targets $Targets -Label "NVIDIA compute cache" -Path (Join-Path $env:LOCALAPPDATA "NVIDIA\ComputeCache") -Days $Days
    Add-Target -Targets $Targets -Label "AMD DirectX cache" -Path (Join-Path $env:LOCALAPPDATA "AMD\DxCache") -Days $Days
    Add-Target -Targets $Targets -Label "AMD OpenGL cache" -Path (Join-Path $env:LOCALAPPDATA "AMD\GLCache") -Days $Days
}

function Add-DeveloperCacheTargets {
    param(
        [System.Collections.ArrayList]$Targets,
        [int]$Days
    )

    Add-Target -Targets $Targets -Label "npm cache" -Path (Join-Path $env:LOCALAPPDATA "npm-cache") -Days $Days
    Add-Target -Targets $Targets -Label "Yarn cache" -Path (Join-Path $env:LOCALAPPDATA "Yarn\Cache") -Days $Days
    Add-Target -Targets $Targets -Label "Yarn data cache" -Path (Join-Path $env:LOCALAPPDATA "Yarn\Data\cache") -Days $Days
    Add-Target -Targets $Targets -Label "pnpm store" -Path (Join-Path $env:LOCALAPPDATA "pnpm\store") -Days $Days
    Add-Target -Targets $Targets -Label "pip cache" -Path (Join-Path $env:LOCALAPPDATA "pip\Cache") -Days $Days
    Add-Target -Targets $Targets -Label "Poetry cache" -Path (Join-Path $env:LOCALAPPDATA "pypoetry\Cache") -Days $Days
    Add-Target -Targets $Targets -Label "NuGet http cache" -Path (Join-Path $env:LOCALAPPDATA "NuGet\v3-cache") -Days $Days
    Add-Target -Targets $Targets -Label "NuGet plugins cache" -Path (Join-Path $env:LOCALAPPDATA "NuGet\plugins-cache") -Days $Days
    Add-Target -Targets $Targets -Label "Gradle build cache" -Path (Join-Path $env:USERPROFILE ".gradle\caches\build-cache-1") -Days $Days
}

function Add-GameCacheTargets {
    param(
        [System.Collections.ArrayList]$Targets,
        [int]$Days
    )

    $programFilesX86 = ${env:ProgramFiles(x86)}
    if ($programFilesX86 -and -not @(Get-RunningProcessNames @('steam','steamwebhelper','gameoverlayui','gameoverlayui64','XCom2')).Count) {
        Add-Target -Targets $Targets -Label "Steam shader cache" -Path (Join-Path $programFilesX86 "Steam\steamapps\shadercache") -Days $Days
    }

    if (Test-AppCacheCleanupAllowed -App "Epic Games Launcher" -Processes @("EpicGamesLauncher", "EpicWebHelper") -ResultLabel "Epic Games Launcher cache") {
        Add-WildcardTargets -Targets $Targets -Label "Epic Games Launcher webcache" -Pattern (Join-Path $env:LOCALAPPDATA "EpicGamesLauncher\Saved\webcache*") -Days $Days
    }
    if (Test-AppCacheCleanupAllowed -App "Battle.net" -Processes @("Battle.net", "Agent") -ResultLabel "Battle.net cache") {
        Add-Target -Targets $Targets -Label "Battle.net cache" -Path (Join-Path $env:ProgramData "Battle.net\Cache") -Days $Days
        Add-Target -Targets $Targets -Label "Battle.net local cache" -Path (Join-Path $env:LOCALAPPDATA "Battle.net\Cache") -Days $Days
    }
    if (Test-AppCacheCleanupAllowed -App "EA Desktop" -Processes @("EADesktop", "EABackgroundService") -ResultLabel "EA Desktop cache") {
        Add-Target -Targets $Targets -Label "EA Desktop cache" -Path (Join-Path $env:LOCALAPPDATA "Electronic Arts\EA Desktop\cache") -Days $Days
    }
    if (Test-AppCacheCleanupAllowed -App "Battlefield" -Processes @("bf2042", "bf1", "bfv") -ResultLabel "Battlefield game data cache") {
        Add-Target -Targets $Targets -Label "Battlefield game data cache" -Path (Join-Path $env:LOCALAPPDATA "BattlefieldGameData.kin-release.Win32\cache") -Days $Days
    }
    if (Test-AppCacheCleanupAllowed -App "Ubisoft Connect" -Processes @("UbisoftConnect", "upc") -ResultLabel "Ubisoft Connect cache") {
        Add-Target -Targets $Targets -Label "Ubisoft Connect cache" -Path (Join-Path $env:LOCALAPPDATA "Ubisoft Game Launcher\cache") -Days $Days
        Add-Target -Targets $Targets -Label "Ubisoft Connect logs" -Path (Join-Path $env:LOCALAPPDATA "Ubisoft Game Launcher\logs") -Days $Days
    }
    if (Test-AppCacheCleanupAllowed -App "Riot Client" -Processes @("RiotClientServices", "RiotClientUx", "RiotClientUxRender") -ResultLabel "Riot Client cache") {
        Add-Target -Targets $Targets -Label "Riot Client cache" -Path (Join-Path $env:LOCALAPPDATA "Riot Games\Riot Client\Data\Cache") -Days $Days
        Add-Target -Targets $Targets -Label "Riot Client logs" -Path (Join-Path $env:LOCALAPPDATA "Riot Games\Riot Client\Logs") -Days $Days
    }
    if (Test-AppCacheCleanupAllowed -App "Rockstar Launcher" -Processes @("RockstarService", "Launcher") -ResultLabel "Rockstar Launcher cache") {
        Add-Target -Targets $Targets -Label "Rockstar Launcher cache" -Path (Join-Path $env:LOCALAPPDATA "Rockstar Games\Launcher\Cache") -Days $Days
        Add-Target -Targets $Targets -Label "Rockstar Launcher logs" -Path (Join-Path $env:LOCALAPPDATA "Rockstar Games\Launcher\Logs") -Days $Days
    }
}

function Add-ExtraPathTargets {
    param(
        [System.Collections.ArrayList]$Targets,
        [string]$PathFile,
        [int]$Days
    )

    if ([string]::IsNullOrWhiteSpace($PathFile)) {
        return
    }

    if (-not (Test-Path -LiteralPath $PathFile -PathType Leaf -ErrorAction SilentlyContinue)) {
        Write-Log "Extra paths file is missing, skipped: $PathFile"
        return
    }

    try {
        Get-Content -LiteralPath $PathFile -ErrorAction Stop | ForEach-Object {
            $line = $_.Trim()
            if (-not [string]::IsNullOrWhiteSpace($line) -and -not $line.StartsWith("#")) {
                $expandedPath = [Environment]::ExpandEnvironmentVariables($line)
                Add-Target -Targets $Targets -Label "extra cache path" -Path $expandedPath -Days $Days
            }
        }
    }
    catch {
        Write-Log "Could not read extra paths file: $PathFile. $($_.Exception.Message)" "WARN"
    }
}

function Get-SafeFileName {
    param([string]$Name)

    $safe = $Name -replace '[\\/:*?"<>|\s]+', '_'
    return $safe.Trim("_")
}

function Backup-RegistryKey {
    param(
        [string]$RegistryKey,
        [string]$BackupRoot
    )

    $regExe = Join-Path $env:SystemRoot "System32\reg.exe"
    if (-not (Test-Path -LiteralPath $regExe -PathType Leaf)) {
        Write-Log "reg.exe was not found, registry backup skipped for $RegistryKey." "WARN"
        return
    }

    if ($DryRun) {
        Write-Log "[dry-run] Would export registry key before deleting it: $RegistryKey"
        return
    }

    try {
        New-Item -ItemType Directory -Path $BackupRoot -Force -ErrorAction Stop | Out-Null
        $backupPath = Join-Path $BackupRoot ("{0}.reg" -f (Get-SafeFileName -Name $RegistryKey))
        & $regExe export $RegistryKey $backupPath /y *> $null
        if ($LASTEXITCODE -eq 0) {
            Write-Log "Registry backup saved: $backupPath"
        }
        else {
            Write-Log "Registry backup failed for $RegistryKey with exit code $LASTEXITCODE." "WARN"
        }
    }
    catch {
        Write-Log "Registry backup failed for $RegistryKey. $($_.Exception.Message)" "WARN"
    }
}

function Remove-RegistryTree {
    param(
        [string]$Label,
        [string]$ProviderPath,
        [string]$RegistryKey,
        [string]$BackupRoot
    )

    if (-not (Test-Path -LiteralPath $ProviderPath)) {
        Write-Log "Skipped missing registry key for ${Label}: $RegistryKey"
        return
    }

    Backup-RegistryKey -RegistryKey $RegistryKey -BackupRoot $BackupRoot

    if ($DryRun) {
        Write-Log "[dry-run] Would remove registry key for ${Label}: $RegistryKey"
        return
    }

    try {
        Remove-Item -LiteralPath $ProviderPath -Recurse -Force -ErrorAction Stop
        $script:DeletedItems += 1
        Write-Log "Removed registry key for ${Label}: $RegistryKey"
    }
    catch {
        Register-RemovalIssue -Label $Label -Path $RegistryKey -ItemType "registry key" -Exception $_.Exception
    }
}

function Invoke-RegistryCleanup {
    if (-not $CleanRegistry) {
        return
    }

    $backupRoot = Join-Path $LogDir ("RegistryBackups\{0:yyyy-MM-dd-HHmmss}" -f (Get-Date))
    Write-Log "Registry cleanup enabled. Backups will be saved under: $backupRoot"

    $registryTargets = @(
        [pscustomobject]@{
            Label = "Run dialog history"
            ProviderPath = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\RunMRU"
            RegistryKey = "HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\RunMRU"
        },
        [pscustomobject]@{
            Label = "Recent documents history"
            ProviderPath = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\RecentDocs"
            RegistryKey = "HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\RecentDocs"
        },
        [pscustomobject]@{
            Label = "Explorer typed paths"
            ProviderPath = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\TypedPaths"
            RegistryKey = "HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\TypedPaths"
        },
        [pscustomobject]@{
            Label = "Explorer search box history"
            ProviderPath = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\WordWheelQuery"
            RegistryKey = "HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\WordWheelQuery"
        },
        [pscustomobject]@{
            Label = "Open/save dialog history"
            ProviderPath = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\ComDlg32\OpenSavePidlMRU"
            RegistryKey = "HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\ComDlg32\OpenSavePidlMRU"
        },
        [pscustomobject]@{
            Label = "Last visited dialog history"
            ProviderPath = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\ComDlg32\LastVisitedPidlMRU"
            RegistryKey = "HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\ComDlg32\LastVisitedPidlMRU"
        }
    )

    foreach ($target in $registryTargets) {
        Remove-RegistryTree -Label $target.Label -ProviderPath $target.ProviderPath -RegistryKey $target.RegistryKey -BackupRoot $backupRoot
    }
}

function Invoke-DismComponentCleanup {
    if (-not $Deep) {
        return
    }

    if (-not (Test-IsAdministrator)) {
        Write-Log "Skipped DISM component cleanup because the script is not running as administrator." "WARN"
        return
    }

    $dismPath = Join-Path $env:SystemRoot "System32\dism.exe"
    if (-not (Test-Path -LiteralPath $dismPath)) {
        Write-Log "DISM was not found: $dismPath" "WARN"
        return
    }

    if ($DryRun) {
        Write-Log "[dry-run] Would run: dism.exe /Online /Cleanup-Image /StartComponentCleanup"
        return
    }

    Write-Log "Running DISM component cleanup. This can take a while."
    try {
        $process = Start-Process -FilePath $dismPath -ArgumentList "/Online", "/Cleanup-Image", "/StartComponentCleanup" -Wait -PassThru -NoNewWindow
        Write-Log "DISM finished with exit code $($process.ExitCode)."
    }
    catch {
        Write-Log "DISM component cleanup failed. $($_.Exception.Message)" "WARN"
    }
}

function Invoke-RecycleBinCleanup {
    if (-not $ClearRecycleBin) {
        return
    }

    $cmd = Get-Command Clear-RecycleBin -ErrorAction SilentlyContinue
    if ($null -eq $cmd) {
        Write-Log "Clear-RecycleBin is not available on this Windows installation." "WARN"
        return
    }

    if ($DryRun) {
        Write-Log "[dry-run] Would clear the Recycle Bin."
        return
    }

    try {
        Clear-RecycleBin -Force -ErrorAction Stop
        Write-Log "Recycle Bin cleared."
    }
    catch {
        Write-Log "Could not clear Recycle Bin. $($_.Exception.Message)" "WARN"
    }
}

if (-not [string]::IsNullOrWhiteSpace($Profile)) {
    switch ($Profile) {
        "Safe" {
            $AggressiveSafe = $true
            $TempOlderThanDays = [Math]::Min($TempOlderThanDays, 1)
            $CacheOlderThanDays = [Math]::Min($CacheOlderThanDays, 3)
        }
        "Gaming" {
            $AggressiveSafe = $true
            $CleanBrowserCaches = $true
            $CleanAppCaches = $true
            $CleanGameCaches = $true
            $TempOlderThanDays = [Math]::Min($TempOlderThanDays, 1)
            $CacheOlderThanDays = [Math]::Min($CacheOlderThanDays, 1)
        }
        "Deep" {
            $Deep = $true
            $AggressiveSafe = $true
            $CleanDeveloperCaches = $true
            $CleanGameCaches = $true
            $CleanRegistry = $true
            $TempOlderThanDays = [Math]::Min($TempOlderThanDays, 1)
            $CacheOlderThanDays = [Math]::Min($CacheOlderThanDays, 3)
        }
        "Emergency" {
            $Deep = $true
            $AggressiveSafe = $true
            $CleanDeveloperCaches = $true
            $CleanGameCaches = $true
            $CleanRegistry = $true
            $TempOlderThanDays = 0
            $CacheOlderThanDays = 0
        }
    }
}

if ($Analyze) {
    $DryRun = $true
}

$groups = @(Get-CacheGroups)
if ($RetryClosedApps) {
    $groups = @(Get-ReadyGroups $groups)
    if (-not $groups.Count) { exit 0 }
}

if ([string]::IsNullOrWhiteSpace($ExtraPathsFile)) {
    $ExtraPathsFile = Join-Path $PSScriptRoot "extra-cache-paths.txt"
}

if ([string]::IsNullOrWhiteSpace($GuardDrive)) {
    $GuardDrive = $env:SystemDrive
}

$driveThreshold = Get-PerDriveThreshold `
    -Drive $GuardDrive `
    -FallbackFreeGB $MinFreeGB `
    -FallbackFreePercent $MinFreePercent
$MinFreeGB = $driveThreshold.MinFreeGB
$MinFreePercent = $driveThreshold.MinFreePercent

if ($RetryClosedApps) {
    $current = Get-DriveSnapshot $GuardDrive
    if (-not $current -or ($current.FreeBytes -ge $MinFreeGB * 1GB -and $current.FreePercent -ge $MinFreePercent)) { exit 0 }
}

$acquired = $false
$runLock = [Threading.Mutex]::new($false, ('Local\KappaSweep-' + [Security.Principal.WindowsIdentity]::GetCurrent().User.Value))
try {
    $waitForDeep = $Deep -and -not ($SmartGuard -or $DryRun -or $AppCachesOnly)
    $acquired = Enter-CleanupLock $runLock $waitForDeep
    if (-not $acquired) {
        if ($waitForDeep) { exit 1 }
        exit 0
    }

$modeName = if ($Analyze) {
    "analyze"
}
elseif ($DryRun) {
    "preview"
}
else {
    "clean"
}

$introLines = @(
    ("mode: {0}{1}{2}" -f $modeName, ($(if ($Deep) { " + deep" } else { "" })), ($(if ($SmartGuard) { " + guard" } else { "" }))),
    ("profile: {0}" -f (Get-ProfileName)),
    ("log: {0}" -f $LogFile)
)
if (-not [string]::IsNullOrWhiteSpace($script:ConfigSource)) {
    $introLines = @($introLines[0], $introLines[1], ("config: {0}" -f $script:ConfigSource), $introLines[2])
}

Write-Panel -Title "KappaSweep" -Lines $introLines

Write-Log "Windows cleanup started. Version=$script:KappaSweepVersion Profile=$(Get-ProfileName) Config=$script:ConfigSource Analyze=$Analyze Deep=$Deep DryRun=$DryRun SmartGuard=$SmartGuard ScheduledGuard=$ScheduledGuard GuardDrive=$GuardDrive MinFreeGB=$MinFreeGB MinFreePercent=$MinFreePercent AggressiveSafe=$AggressiveSafe BrowserCaches=$CleanBrowserCaches AppCaches=$CleanAppCaches SpotifyCache=$CleanSpotifyCache DiscordCache=$CleanDiscordCache TelegramCache=$CleanTelegramCache SlackCache=$CleanSlackCache TeamsCache=$CleanTeamsCache ZoomCache=$CleanZoomCache Registry=$CleanRegistry ExtraPaths=$CleanExtraPaths DeveloperCaches=$CleanDeveloperCaches GameCaches=$CleanGameCaches ClearRecycleBin=$ClearRecycleBin ExcludedPaths=$($script:ExcludedPaths.Count)"
Write-Log "Log file: $LogFile" -Detail
if (-not [string]::IsNullOrWhiteSpace($script:ConfigLoadWarning)) {
    Write-Log $script:ConfigLoadWarning "WARN"
}

if ($SmartGuard) {
    $shouldRunSmartGuard = Test-ShouldRunSmartGuard -Drive $GuardDrive -MinimumFreeGB $MinFreeGB -MinimumFreePercent $MinFreePercent
    if ($shouldRunSmartGuard -and $ScheduledGuard -and (Test-RecentScheduledGuard)) {
        Write-Panel -Title "Done" -Lines @("A recent scheduled cleanup already handled this check.")
        exit 0
    }

    if (-not $shouldRunSmartGuard) {
        if (-not $AppCachesOnly) { Save-FolderHistory $groups $script:LastGuardSnapshot }
        Write-Panel -Title "Done" -Lines @("No cleanup needed right now.")
        exit 0
    }

    Set-SmartGuardTier -Snapshot $script:LastGuardSnapshot
    if ($ScheduledGuard -and -not $DryRun -and -not $AppCachesOnly) {
        Save-ScheduledGuardState
    }
}

$startSnapshot = Get-DriveSnapshot -Drive $GuardDrive
if (-not $RetryClosedApps) { Save-FolderHistory $groups $startSnapshot }
Invoke-CacheGroups $groups $CacheOlderThanDays

function Add-GeneralTargets($targets) {
Invoke-PreflightCheck

Add-Target -Targets $targets -Label "user temp" -Path $env:TEMP -Days $TempOlderThanDays
Add-Target -Targets $targets -Label "local app temp" -Path (Join-Path $env:LOCALAPPDATA "Temp") -Days $TempOlderThanDays
Add-Target -Targets $targets -Label "Windows temp" -Path (Join-Path $env:SystemRoot "Temp") -Days $TempOlderThanDays
Add-Target -Targets $targets -Label "Windows error reports" -Path (Join-Path $env:LOCALAPPDATA "Microsoft\Windows\WER") -Days $CacheOlderThanDays
Add-SystemCacheTargets -Targets $targets -Days $CacheOlderThanDays

if ($Deep) {
    Add-Target -Targets $targets -Label "Windows Update download cache" -Path (Join-Path $env:SystemRoot "SoftwareDistribution\Download") -Days $CacheOlderThanDays
}

if ($CleanBrowserCaches -and (Test-BrowserCacheCleanupAllowed)) {
    Add-WildcardTargets -Targets $targets -Label "Microsoft Edge cache" -Pattern (Join-Path $env:LOCALAPPDATA "Microsoft\Edge\User Data\*\Cache\Cache_Data") -Days $CacheOlderThanDays
    Add-WildcardTargets -Targets $targets -Label "Brave cache" -Pattern (Join-Path $env:LOCALAPPDATA "BraveSoftware\Brave-Browser\User Data\*\Cache\Cache_Data") -Days $CacheOlderThanDays
    Add-WildcardTargets -Targets $targets -Label "Firefox cache" -Pattern (Join-Path $env:LOCALAPPDATA "Mozilla\Firefox\Profiles\*\cache2\entries") -Days $CacheOlderThanDays
}

if ($CleanSpotifyCache -and -not $CleanAppCaches) {
    Add-SpotifyCacheTargets -Targets $targets -Days $CacheOlderThanDays
}

if ($CleanAppCaches) {
    Add-AppCacheTargets -Targets $targets -Days $CacheOlderThanDays
}
else {
    if ($CleanSlackCache) {
        if (Test-AppCacheCleanupAllowed -App "Slack" -Processes @("Slack") -ResultLabel "Slack cache") {
            Add-SlackCacheTargets -Targets $targets -Days $CacheOlderThanDays
        }
    }
    if ($CleanTeamsCache) {
        if (Test-AppCacheCleanupAllowed -App "Microsoft Teams" -Processes @("Teams", "ms-teams") -ResultLabel "Microsoft Teams cache") {
            Add-TeamsCacheTargets -Targets $targets -Days $CacheOlderThanDays
        }
    }
    if ($CleanZoomCache) {
        if (Test-AppCacheCleanupAllowed -App "Zoom" -Processes @("Zoom") -ResultLabel "Zoom cache") {
            Add-ZoomCacheTargets -Targets $targets -Days $CacheOlderThanDays
        }
    }
}

if ($CleanDeveloperCaches) {
    Add-DeveloperCacheTargets -Targets $targets -Days $CacheOlderThanDays
}

if ($CleanGameCaches) {
    Add-GameCacheTargets -Targets $targets -Days $CacheOlderThanDays
}

if ($CleanRegistry) {
    Add-Target -Targets $targets -Label "Explorer recent shortcuts" -Path (Join-Path $env:APPDATA "Microsoft\Windows\Recent") -Days 0
}

if ($CleanExtraPaths) {
    Add-ExtraPathTargets -Targets $targets -PathFile $ExtraPathsFile -Days $CacheOlderThanDays
}

}

$targets = New-Object System.Collections.ArrayList
if (-not $AppCachesOnly) { Add-GeneralTargets $targets }
$seen = @{}
foreach ($target in $targets) {
    if ([string]::IsNullOrWhiteSpace($target.Path)) {
        continue
    }

    try {
        $key = [IO.Path]::GetFullPath($target.Path).TrimEnd("\").ToLowerInvariant()
    }
    catch {
        Write-Log "Skipped invalid path for $($target.Label): $($target.Path)" "WARN"
        continue
    }

    if ($seen.ContainsKey($key)) {
        continue
    }

    $seen[$key] = $true
    Remove-OldContents -Label $target.Label -Path $target.Path -OlderThanDays $target.Days
}

if ($CleanNvidiaInstallers -and -not $AppCachesOnly) {
    try {
        . (Join-Path $PSScriptRoot 'nvidia-installer-cache.ps1')
        foreach ($result in (Invoke-NvidiaInstallerCache -Apply:(-not $DryRun) -ExcludedPaths $script:ExcludedPaths)) {
            $label = "NVIDIA installers $($result.Version)"
            Write-Log ("{0}: {1}; {2}; {3}" -f $label, $result.Status, (Format-ByteSize $result.Bytes), $result.Message)
            if ($DryRun) {
                $script:PotentialBytes += $result.Bytes
                $script:PotentialItems += $result.Items
            } else {
                $script:DeletedBytes += $result.Bytes
                $script:DeletedItems += $result.Items
            }
            if ($result.Status -eq 'partial') { $script:FailedItems += $result.Failures }
            if ($result.Status -eq 'skipped') { $script:LockedItems++ }
            Add-CleanupResult -Label $label -Path $result.Path -Days 1 -Bytes $result.Bytes -Items $result.Items -Failures $result.Failures -Status $result.Status
        }
    }
    catch {
        Write-Log "NVIDIA installer cleanup failed: $($_.Exception.Message)" "ERROR"
        $script:FailedItems++
    }
}

if (-not $AppCachesOnly) {
    Invoke-DeliveryCache
    Invoke-RegistryCleanup
    Invoke-RecycleBinCleanup
    Invoke-DismComponentCleanup
}

if (-not $AppCachesOnly -and -not $DryRun) {
try {
    $logCutoff = (Get-Date).AddDays(-[Math]::Abs($LogRetentionDays))
    Get-ChildItem -LiteralPath $LogDir -Filter "cleanup-*.log" -File -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -lt $logCutoff } |
        Remove-Item -Force -ErrorAction SilentlyContinue
}
catch {
    Write-Log "Could not rotate old logs. $($_.Exception.Message)" "WARN"
}

}

$endSnapshot = Get-DriveSnapshot -Drive $GuardDrive
$diskSummaryLines = Get-DiskSummaryLines -Before $startSnapshot -After $endSnapshot

if ($DryRun) {
    $previewName = if ($Analyze) { "Analyze" } else { "Preview" }
    Write-Log ("{0} finished. Would clean {1} item(s), about {2}, blocked: {3}, errors: {4}." -f $previewName, $script:PotentialItems, (Format-ByteSize $script:PotentialBytes), $script:LockedItems, $script:FailedItems)
    Show-ScanResults -Mode "preview"
    $summaryLines = @(
        ("would clean: {0} item(s)" -f $script:PotentialItems),
        ("estimated reclaim: {0}" -f (Format-ByteSize $script:PotentialBytes)),
        ("blocked: {0}" -f $script:LockedItems),
        ("errors: {0}" -f $script:FailedItems)
    )
    $summaryLines += $diskSummaryLines
    Write-HtmlReport -Mode $previewName -Before $startSnapshot -After $endSnapshot -SummaryLines $summaryLines
    if (-not [string]::IsNullOrWhiteSpace($script:HtmlReportPath)) {
        $summaryLines += ("html report: {0}" -f $script:HtmlReportPath)
    }
    Write-Panel -Title "Summary" -Lines $summaryLines
}
else {
    Write-Log ("Windows cleanup finished. Removed {0} item(s), reclaimed about {1}, blocked: {2}, errors: {3}." -f $script:DeletedItems, (Format-ByteSize $script:DeletedBytes), $script:LockedItems, $script:FailedItems)
    Show-ScanResults -Mode "clean"
    Show-CleanupNotification -After $endSnapshot
    $summaryLines = @(
        ("removed: {0} item(s)" -f $script:DeletedItems),
        ("reclaimed: {0}" -f (Format-ByteSize $script:DeletedBytes)),
        ("blocked: {0}" -f $script:LockedItems),
        ("errors: {0}" -f $script:FailedItems)
    )
    $summaryLines += $diskSummaryLines
    Write-HtmlReport -Mode "clean" -Before $startSnapshot -After $endSnapshot -SummaryLines $summaryLines
    if (-not [string]::IsNullOrWhiteSpace($script:HtmlReportPath)) {
        $summaryLines += ("html report: {0}" -f $script:HtmlReportPath)
    }
    Write-Panel -Title "Summary" -Lines $summaryLines
}

Show-CloseHints

if ($script:LockedItems -gt 0) {
    Write-Log "Cleanup completed with $($script:LockedItems) skipped or locked item(s); they will be retried on the next run." "WARN"
}

if ($script:FailedItems -gt 0) {
    Write-Log "Cleanup completed with $($script:FailedItems) actual error(s). Review the log before retrying." "ERROR"
    exit 1
}

exit 0
} finally {
    if ($acquired) { $runLock.ReleaseMutex() }
    $runLock.Dispose()
}
