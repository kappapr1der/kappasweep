# Rebuild targets from fixed locations. Retry markers carry no paths or arguments.
function Get-CacheGroups {
    $chrome = New-Object System.Collections.ArrayList
    $data = Join-Path $env:LOCALAPPDATA 'Google\Chrome\User Data'
    foreach ($profileDir in (Get-ChildItem -LiteralPath $data -Directory -ErrorAction SilentlyContinue)) {
        if ($profileDir.Name -notmatch '^(Default|Profile \d+)$' -or ($profileDir.Attributes -band 1024)) { continue }
        Add-Target $chrome 'Google Chrome cache' (Join-Path $profileDir.FullName 'Cache\Cache_Data') 0
        Add-Target $chrome 'Google Chrome code cache' (Join-Path $profileDir.FullName 'Code Cache') 0
    }

    $steam = New-Object System.Collections.ArrayList
    $programs = [Environment]::GetEnvironmentVariable('ProgramFiles(x86)')
    if ($programs) { Add-Target $steam 'Steam http cache' (Join-Path $programs 'Steam\appcache\httpcache') 0 }
    foreach ($leaf in @('Cache\Cache_Data', 'Code Cache')) {
        Add-Target $steam "Steam web $leaf" (Join-Path $env:LOCALAPPDATA "Steam\htmlcache\Default\$leaf") 0
    }
    $discord = New-Object System.Collections.ArrayList
    $telegram = New-Object System.Collections.ArrayList
    Add-DiscordCacheTargets $discord 0
    Add-TelegramCacheTargets $telegram 0
    [pscustomobject]@{ Name='Chrome'; Enabled=$CleanBrowserCaches; Processes=@('chrome'); Targets=$chrome }
    [pscustomobject]@{ Name='Steam'; Enabled=$CleanGameCaches; Processes=@('steam','steamwebhelper','gameoverlayui','gameoverlayui64'); Targets=$steam }
    [pscustomobject]@{ Name='Discord'; Enabled=$CleanDiscordCache; Processes=@('Discord','DiscordPTB','DiscordCanary'); Targets=$discord }
    [pscustomobject]@{ Name='Telegram'; Enabled=$CleanTelegramCache; Processes=@('Telegram'); Targets=$telegram }
}

function Enter-CleanupLock($Lock, [bool]$WaitForDeep) {
    try {
        if ($Lock.WaitOne(0)) { return $true }
        # Windows can start missed weekly maintenance and the logon check together.
        if ($WaitForDeep) {
            Write-Log 'Deep cleanup waiting for the active run (up to 120 seconds).'
            if ($Lock.WaitOne(120000)) { return $true }
        }
    } catch [Threading.AbandonedMutexException] {
        return $true
    }
    Write-Log 'Cleanup skipped: another cleanup is running.' 'WARN'
    return $false
}

function Test-PlainDirectory([string]$Path) {
    try {
        $dir = [IO.DirectoryInfo]::new($Path)
        while ($null -ne $dir) {
            if (-not $dir.Exists -or ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return $false }
            $dir = $dir.Parent
        }
        return $true
    } catch { return $false }
}

function Get-PendingMarker([string]$Name) {
    return Join-Path $script:PendingRoot "$Name.pending"
}

function Get-ReadyGroups($Groups) {
    foreach ($group in $Groups) {
        if (-not $group.Enabled -or -not [IO.File]::Exists((Get-PendingMarker $group.Name))) { continue }
        if (@(Get-RunningProcessNames $group.Processes).Count -eq 0) { $group }
    }
}

function Set-PendingCache([string]$Name, [bool]$Pending) {
    if ($DryRun -or -not $script:RetryEnabled) { return }
    try {
        $path = Get-PendingMarker $Name
        if ($Pending) {
            [void][IO.Directory]::CreateDirectory($script:PendingRoot)
            if ((Test-PlainDirectory $script:PendingRoot) -and -not [IO.File]::Exists($path)) {
                [IO.File]::Open($path, 'CreateNew', 'Write').Dispose()
            }
        } elseif ([IO.File]::Exists($path) -and (Test-PlainDirectory $script:PendingRoot)) {
            [IO.File]::Delete($path)
        }
    } catch { Write-Log "Cannot update retry marker for $Name. $_" 'WARN' }
}

function Invoke-CacheGroups($Groups, [int]$Days) {
    foreach ($group in $Groups) {
        if (-not $group.Enabled) { continue }
        $app = $group.Name
        if (-not (Test-AppCacheCleanupAllowed -App $app -Processes $group.Processes -ResultLabel "$app cache")) {
            Set-PendingCache $app $true
            continue
        }
        $script:AppReopened = $false
        $errorsBefore = $script:FailedItems + $script:LockedItems
        foreach ($target in $group.Targets) {
            Remove-OldContents -Label $target.Label -Path $target.Path -OlderThanDays $Days -Processes $group.Processes
            if ($script:AppReopened) { break }
        }
        Set-PendingCache $app ($script:AppReopened -or ($script:FailedItems + $script:LockedItems -gt $errorsBefore))
    }
}

function Invoke-DeliveryCache {
    # This API flushes the entire unpinned cache. It cannot apply per-file rules.
    if (-not $Deep -or $SmartGuard -or $AppCachesOnly -or $CacheOlderThanDays -ne 0 -or $script:ExcludedPaths.Count) { return }
    if (-not $DryRun -and -not (Test-IsAdministrator)) { return }
    $label = 'Delivery Optimization cache'
    try {
        $before = Get-DeliveryOptimizationPerfSnap -WarningAction SilentlyContinue -ErrorAction Stop
        if ($null -eq $before -or $before.CacheSizeBytes -le 0) { return }
        foreach ($metric in @('ForegroundDownloadCount','BackgroundDownloadCount','ForegroundDownloadsPending',
                               'BackgroundDownloadsPending','UplinkUsageBps','DownlinkUsageBps')) {
            if ($null -eq $before.$metric -or $before.$metric -ne 0) {
                Write-Log "Skipped $label because transfers are active or pending."
                return
            }
        }
        $jobs = @(Get-DeliveryOptimizationStatus -WarningAction SilentlyContinue -ErrorAction Stop)
        if (-not $jobs.Count -or ($jobs | Where-Object { $_.Status -ne 'Caching' })) {
            Write-Log "Skipped $label because the cache is not idle."
            return
        }
        if ($DryRun) {
            Write-Log "Total $label including pinned files: $(Format-ByteSize $before.CacheSizeBytes)."
            Add-CleanupResult $label 'DeliveryOptimization' 0 0 0 0 'preview only'
            return
        }
        Delete-DeliveryOptimizationCache -Force -ErrorAction Stop
        $after = Get-DeliveryOptimizationPerfSnap -WarningAction SilentlyContinue -ErrorAction Stop
        if ($null -eq $after.CacheSizeBytes -or $after.CacheSizeBytes -lt 0) { return }
        $delta = [long]$before.CacheSizeBytes - [long]$after.CacheSizeBytes
        if ($delta -le 0) { return }
        $script:DeletedBytes += $delta
        $script:DeletedItems++
        Add-CleanupResult $label 'DeliveryOptimization' 0 $delta 1 0 'cleaned'
        Write-Log "Cleaned $($label): 1 item(s), about $(Format-ByteSize $delta)."
    } catch {
        Write-Log "Skipped $label. $_" 'WARN'
    }
}

function Measure-TrackedFolder([string]$Path, $Budget) {
    if (-not [IO.Directory]::Exists($Path) -or -not (Test-PlainDirectory $Path)) { return }
    $pending = [Collections.Generic.Stack[IO.DirectoryInfo]]::new()
    $pending.Push([IO.DirectoryInfo]::new($Path))
    $bytes = 0L
    $count = 0
    $watch = [Diagnostics.Stopwatch]::StartNew()
    try {
        while ($pending.Count) {
            $folder = $pending.Pop()
            if ($folder.Attributes -band 1024) { continue }
            foreach ($item in $folder.EnumerateFileSystemInfos()) {
                $count++
                if ($count -gt 50000 -or $watch.ElapsedMilliseconds -gt 1200 -or $Budget.ElapsedMilliseconds -gt 8000) { return }
                if ($item.Attributes -band 1024) { continue }
                if ($script:ExcludedPaths.Count -and (Test-ExcludedPath $item.FullName)) { continue }
                if ($item -is [IO.DirectoryInfo]) { $pending.Push($item) }
                else { $bytes += $item.Length }
            }
        }
        return $bytes
    } catch { return } # Partial scans must not look like a drop in size.
}

function Save-FolderHistory($Groups, $Snapshot) {
    if ($DryRun -or -not $script:TrackGrowth -or $null -eq $Snapshot) { return }
    try {
        $paths = [Collections.Generic.List[string]]::new()
        # Observe installer growth even when driver cleanup is disabled. Never add it to deletion targets.
        if ($env:ProgramData) {
            $paths.Add((Join-Path $env:ProgramData 'NVIDIA Corporation\NVIDIA App\UpdateFramework\ota-artifacts\grd'))
        }
        foreach ($group in $Groups) {
            if (-not $group.Enabled) { continue }
            foreach ($target in $group.Targets) { $paths.Add($target.Path) }
        }
        foreach ($leaf in @('D3DSCache','NVIDIA\DXCache','NVIDIA\GLCache','AMD\DxCache','Temp','Packages','Programs','Discord')) {
            $paths.Add((Join-Path $env:LOCALAPPDATA $leaf))
        }
        $paths.Add((Join-Path $env:SystemRoot 'SoftwareDistribution\Download'))
        $paths.Add((Join-Path $env:SystemRoot 'assembly'))
        $paths.Add((Join-Path $env:USERPROFILE 'Documents\Codex'))
        $timer = [Diagnostics.Stopwatch]::StartNew()
        $sizes = [ordered]@{}
        foreach ($path in $paths) {
            if ($timer.ElapsedMilliseconds -gt 8000) { break }
            if ((Test-ExcludedPath $path) -or [IO.Path]::GetPathRoot($path).TrimEnd('\') -ine $Snapshot.Drive) { continue }
            $bytes = Measure-TrackedFolder $path $timer
            if ($null -ne $bytes) { $sizes[$path] = $bytes }
        }
        if ($sizes.Count -eq 0) { return }
        $history = Join-Path $LogDir 'folder-growth.jsonl'
        $entry = [ordered]@{ utc=[DateTime]::UtcNow.ToString('o'); drive=$Snapshot.Drive; free=$Snapshot.FreeBytes; sizes=$sizes }
        $row = $entry | ConvertTo-Json -Compress -Depth 4
        $lines = @()
        if ([IO.File]::Exists($history) -and ([IO.FileInfo]::new($history)).Length -lt 4MB) {
            $lines = @(Get-Content -LiteralPath $history -Tail 239 -Encoding UTF8 -ErrorAction Stop)
        }
        $tmp = "$history.$([guid]::NewGuid().ToString('N')).tmp"
        [IO.File]::WriteAllLines($tmp, [string[]]($lines + $row), [Text.UTF8Encoding]::new($false))
        if ([IO.File]::Exists($history)) { [IO.File]::Replace($tmp, $history, [NullString]::Value) }
        else { [IO.File]::Move($tmp, $history) }
    } catch { Write-Log "Could not record folder sizes. $_" 'WARN' }
}
