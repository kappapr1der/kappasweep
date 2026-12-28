$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = Split-Path -Parent $PSScriptRoot
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'cleanup-windows.ps1'), [ref]$null, [ref]$errors)
if ($errors) { throw $errors[0] }
foreach ($func in $ast.FindAll({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst]}, $true)) {
    . ([scriptblock]::Create($func.Extent.Text))
}
. (Join-Path $root 'cache-policy.ps1')
function Assert($Condition, [string]$Name) {
    if (-not $Condition) { throw "FAILED: $Name" }
    Write-Output "PASS $Name"
}
function Write-Log { param($Message, $Level, [switch]$Detail)
    if ($Message -eq 'Cleanup skipped: another cleanup is running.') { $script:busyLogged=$true; return }
    if ($Level -eq 'WARN') { throw $Message }
}
function Write-Panel {}
$lock = [pscustomobject]@{ Delays=@(); FreeOnRetry=$false }
$lock | Add-Member ScriptMethod WaitOne {
    param($milliseconds)
    $this.Delays += $milliseconds
    return ($this.FreeOnRetry -and $milliseconds -gt 0)
}
$script:busyLogged=$false
Assert (-not (Enter-CleanupLock $lock $false) -and $lock.Delays.Count -eq 1 -and $script:busyLogged) 'routine check skips immediately and logs contention'
$lock.Delays=@()
$script:busyLogged=$false
Assert (-not (Enter-CleanupLock $lock $true) -and $lock.Delays[1] -eq 120000 -and $script:busyLogged) 'deep maintenance timeout is logged'
$lock.FreeOnRetry=$true
Assert (Enter-CleanupLock $lock $true) 'deep maintenance runs after guard finishes'
function Test-IsAdministrator { $true }
function Get-DeliveryOptimizationPerfSnap {
    [CmdletBinding()]param()
    [pscustomobject]@{CacheSizeBytes=$script:doBytes;ForegroundDownloadCount=0;BackgroundDownloadCount=0;
        ForegroundDownloadsPending=0;BackgroundDownloadsPending=$script:pendingCount;UplinkUsageBps=0;DownlinkUsageBps=0}
}
function Get-DeliveryOptimizationStatus {
    [CmdletBinding()]param()
    [pscustomobject]@{Status=$script:jobStatus}
}
function Delete-DeliveryOptimizationCache {
    [CmdletBinding()]param([switch]$Force)
    if (-not $Force) { throw 'Expected non-interactive cleanup' }
    $script:doBytes=2MB
}
function Add-CleanupResult {}
function Get-DriveSnapshot { return $script:sample }
function Get-RunningProcessNames($Processes) {
    if ($script:startsAgain -and $script:checks++ -gt 0) { return 'chrome' }
    if ($script:running) { return 'chrome' }
}
$script:SmartGuardSettings = [pscustomobject]@{ StandardFreeGB=140; DeepFreeGB=130; EmergencyFreeGB=30; LightCacheOlderThanDays=7; StandardCacheOlderThanDays=1 }
foreach ($test in @(@(150,'none',0),@(149.99,'light',7),@(140,'light',7),@(139.99,'standard',1),@(130,'standard',1),@(129.99,'deep',0),@(29,'emergency',0))) {
    $script:sample = [pscustomobject]@{Drive='C:';FreeBytes=[long]($test[0]*1GB);TotalBytes=232GB;FreePercent=60}
    $script:TempOlderThanDays=1
    $script:CacheOlderThanDays=0
    $script:SmartGuardTier='none'
    if (Test-ShouldRunSmartGuard 'C:' 150 18) { Set-SmartGuardTier $script:sample }
    Assert ($script:SmartGuardTier -eq $test[1] -and $script:CacheOlderThanDays -eq $test[2]) "threshold $($test[0])"
}
$script:doBytes=50MB
$script:DeletedBytes=0L
$script:DeletedItems=0
$script:ExcludedPaths=@()
$script:pendingCount=0
$script:jobStatus='Caching'
$Deep=$true
$SmartGuard=$true
$AppCachesOnly=$false
$CacheOlderThanDays=0
$DryRun=$false
Invoke-DeliveryCache
Assert ($script:doBytes -eq 50MB) 'no delivery flush in smart mode'
$SmartGuard=$false
$DryRun=$true
Invoke-DeliveryCache
Assert ($script:doBytes -eq 50MB) 'no delivery flush during preview'
$DryRun=$false
$script:pendingCount=1
Invoke-DeliveryCache
Assert ($script:doBytes -eq 50MB) 'pending download protected'
$script:pendingCount=0
$script:jobStatus='Downloading'
Invoke-DeliveryCache
Assert ($script:doBytes -eq 50MB) 'active download protected'
$script:jobStatus='Caching'
Invoke-DeliveryCache
Assert ($script:DeletedBytes -eq 48MB) 'only measured delivery delta counted'
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('ks-fixture-' + [guid]::NewGuid().ToString('N'))
$script:PendingRoot = Join-Path $fixture 'pending'
$LogDir = Join-Path $fixture 'log'
$oldLocal=$env:LOCALAPPDATA
$oldRoaming=$env:APPDATA
$oldProfile=$env:USERPROFILE
$oldPF=[Environment]::GetEnvironmentVariable('ProgramFiles(x86)')
$oldData=$env:ProgramData
try {
    [void][IO.Directory]::CreateDirectory($LogDir)
    $env:LOCALAPPDATA=$fixture
    $env:APPDATA=$fixture
    $env:USERPROFILE=$fixture
    $env:ProgramData=$fixture
    $artifacts=Join-Path $fixture 'NVIDIA Corporation\NVIDIA App\UpdateFramework\ota-artifacts\grd'
    [void][IO.Directory]::CreateDirectory($artifacts)
    $installer=Join-Path $artifacts 'sample.exe'
    [IO.File]::WriteAllText($installer,'dummy')
    [Environment]::SetEnvironmentVariable('ProgramFiles(x86)', $fixture)
    $profileDir=Join-Path $fixture 'Google\Chrome\User Data\Profile 3'
    $folder=Join-Path $profileDir 'Code Cache'
    $ignore=Join-Path $folder 'protected'
    $cache=Join-Path $folder 'js'
    $steam=Join-Path $fixture 'Steam\htmlcache\Default\Cache\Cache_Data'
    foreach ($dir in @($cache,$ignore,$steam)) { [void][IO.Directory]::CreateDirectory($dir) }
    $keep=Join-Path $ignore 'keep.bin'
    $cookie=Join-Path $profileDir 'Cookies'
    $fresh=Join-Path $cache 'new.bin'
    $aged=Join-Path $cache 'old.bin'
    $steamFile=Join-Path $steam 'cache.bin'
    foreach ($f in @($fresh,$aged,$keep,$cookie,$steamFile)) { [IO.File]::WriteAllText($f,'test') }
    [IO.File]::SetLastWriteTimeUtc($aged,[datetime]::UtcNow.AddDays(-2))
    $script:TrackGrowth=$true
    $script:RetryEnabled=$true
    $script:FailedItems=$script:LockedItems=$script:DeletedBytes=$script:DeletedItems=$script:PotentialBytes=$script:PotentialItems=0
    $script:CloseHints=@{}
    $CleanBrowserCaches=$CleanGameCaches=$true
    $CleanDiscordCache=$CleanTelegramCache=$false
    $script:running=$true
    $script:startsAgain=$false
    $script:checks=0
    Set-ExcludedPaths @($ignore)
    Assert (Test-ExcludedPath $keep) 'nested exclusion'
    $groups=@(Get-CacheGroups)
    $chrome=@($groups | Where-Object Name -eq Chrome)
    Assert ($chrome.Count -eq 1 -and $chrome[0].Targets.Count -eq 2) 'Chrome cache allowlist'
    foreach ($target in $groups.Targets) {
        if (-not $target.Path.StartsWith("$fixture\",[StringComparison]::OrdinalIgnoreCase)) { throw "Not a fixture: $($target.Path)" }
    }
    $DryRun=$false
    Invoke-CacheGroups $groups 0
    Assert ((Test-Path (Get-PendingMarker Chrome)) -and @(Get-ReadyGroups $groups).Count -eq 0) 'open apps queued only'
    $script:running=$false
    Assert (@(Get-ReadyGroups $groups).Count -eq 2) 'retry only closed and pending'
    $script:startsAgain=$true
    Invoke-CacheGroups $chrome 0
    Assert ((Test-Path $aged) -and (Test-Path (Get-PendingMarker Chrome))) 'reopened app retained'
    $script:startsAgain=$false
    $DryRun=$true
    Invoke-CacheGroups $chrome 0
    Assert ((Test-Path $aged) -and (Test-Path (Get-PendingMarker Chrome))) 'preview leaves files and markers intact'
    $DryRun=$false
    Invoke-CacheGroups $chrome 1
    Assert ((Test-Path $fresh) -and -not (Test-Path $aged)) 'standard age cutoff'
    $sample.Drive=[IO.Path]::GetPathRoot($fixture).TrimEnd('\')
    Save-FolderHistory $groups $sample
    Invoke-CacheGroups $groups 0
    Save-FolderHistory $groups $sample
    Assert ((Test-Path $keep) -and (Test-Path $cookie) -and -not (Test-Path $fresh) -and -not (Test-Path $steamFile)) 'deep caches only'
    Assert (@(Get-ReadyGroups $groups).Count -eq 0) 'no repeat after success'
    $rows=@(Get-Content (Join-Path $LogDir 'folder-growth.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
    Assert ($rows.Count -eq 2 -and $rows[0].sizes.$folder -gt $rows[1].sizes.$folder) 'history samples'
    Assert ($rows[1].drive -eq $sample.Drive -and $rows[1].sizes.$artifacts -eq 5 -and (Test-Path -LiteralPath $installer)) 'NVIDIA installer storage measured only'
    Assert ($rows[1].sizes.$folder -eq 0) 'excluded subtree omitted from measurements'
    $defaults = Get-Content -Raw -LiteralPath (Join-Path $root 'kappasweep-config.json') | ConvertFrom-Json
    Assert ($defaults.automation.retryClosedApps -eq $false) 'no frequent PowerShell launches by default'
} finally {
    $env:LOCALAPPDATA=$oldLocal
    $env:APPDATA=$oldRoaming
    $env:USERPROFILE=$oldProfile
    $env:ProgramData=$oldData
    [Environment]::SetEnvironmentVariable('ProgramFiles(x86)', $oldPF)
    $base = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
    if ((Resolve-Path -LiteralPath $fixture).ProviderPath -eq "$base\$(Split-Path -Leaf $fixture)" -and (Test-PlainDirectory $fixture)) {
        Remove-Item -LiteralPath $fixture -Recurse -Force
    }
}
