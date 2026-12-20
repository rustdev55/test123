$downloads    = Join-Path $env:USERPROFILE "Downloads"
$zipDir       = "C:\Users\Public\Documents"
$watchSeconds = 60   # Set to 0 to run continuously (note: subprocess.run timeout will kill it)

$tempPattern  = '\.(crdownload|part|tmp|partial|download|opdownload|!qb|bc!)$'
$sourceId     = "DownloadsZipWatcher"

New-Item -ItemType Directory -Path $zipDir -Force | Out-Null
Add-Type -AssemblyName System.IO.Compression.FileSystem

$fsw = New-Object System.IO.FileSystemWatcher $downloads
$fsw.IncludeSubdirectories = $false
$fsw.EnableRaisingEvents = $true

Unregister-Event -SourceIdentifier $sourceId -ErrorAction SilentlyContinue
Register-ObjectEvent -InputObject $fsw -EventName Created -SourceIdentifier $sourceId | Out-Null
Register-ObjectEvent -InputObject $fsw -EventName Renamed -SourceIdentifier $sourceId | Out-Null

$zippedSignatures = @{}
$pending          = @{}
$deadline         = (Get-Date).AddSeconds($watchSeconds)

function Test-IsTempPath([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return $true }
    $name = [System.IO.Path]::GetFileName($Path)
    if ($name.StartsWith("~$") -or $name.StartsWith(".")) { return $true }
    return ($name -match $tempPattern)
}

function Get-FileSignature([System.IO.FileInfo]$Info) {
    return "$($Info.Length)|$($Info.LastWriteTimeUtc.Ticks)"
}

function Test-ZipValid([string]$ZipPath) {
    try {
        $archive = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
        $hasEntry = ($archive.Entries.Count -gt 0)
        $archive.Dispose()
        return $hasEntry
    } catch {
        return $false
    }
}

while ($watchSeconds -eq 0 -or (Get-Date) -lt $deadline) {
    # Drain all queued watcher events
    while ($true) {
        $ev = Wait-Event -SourceIdentifier $sourceId -Timeout 0 -ErrorAction SilentlyContinue
        if (-not $ev) { break }

        $args = $ev.SourceEventArgs
        $candidatePath = if ($args.PSObject.Properties["FullPath"]) { $args.FullPath } else { $null }
        Remove-Event -EventIdentifier $ev.EventIdentifier

        if ($candidatePath -and (Test-Path -LiteralPath $candidatePath -PathType Leaf) -and -not (Test-IsTempPath $candidatePath)) {
            $pending[$candidatePath] = @{
                LastSize     = -1L
                StableTicks  = 0
                LastSeenTick = [Environment]::TickCount64
            }
        }
    }

    # Evaluate pending files for stability and readiness
    $pathsToRemove = @()
    foreach ($path in @($pending.Keys)) {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            $pathsToRemove += $path
            continue
        }

        if (Test-IsTempPath $path) {
            $pathsToRemove += $path
            continue
        }

        try {
            $info = New-Object System.IO.FileInfo $path
        } catch {
            continue
        }

        # Skip 0-byte / not-yet-populated files until they grow
        if ($info.Length -le 0) {
            $pending[$path].LastSize = 0L
            $pending[$path].StableTicks = 0
            continue
        }

        # Confirm exclusive-open readability (catches active locks)
        $locked = $false
        try {
            $fs = [System.IO.File]::Open($path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::None)
            $fs.Close()
        } catch {
            $locked = $true
        }

        if ($locked) {
            $pending[$path].StableTicks = 0
            continue
        }

        # Require size to stay unchanged for 3 consecutive checks (~3 seconds)
        if ($info.Length -eq $pending[$path].LastSize) {
            $pending[$path].StableTicks++
        } else {
            $pending[$path].LastSize = $info.Length
            $pending[$path].StableTicks = 1
        }

        if ($pending[$path].StableTicks -lt 3) {
            continue
        }

        $sig = Get-FileSignature $info
        if ($zippedSignatures[$path] -eq $sig) {
            $pathsToRemove += $path
            continue
        }

        $baseName = [System.IO.Path]::GetFileNameWithoutExtension($path)
        $zipName  = "$baseName.zip"
        $zipPath  = Join-Path $zipDir $zipName
        $tempZip  = Join-Path $zipDir "$baseName.zip.tmp"

        try {
            if (Test-Path -LiteralPath $tempZip) { Remove-Item -LiteralPath $tempZip -Force -ErrorAction SilentlyContinue }
            Compress-Archive -LiteralPath $path -DestinationPath $tempZip -Force

            if (-not (Test-ZipValid $tempZip)) {
                throw "Generated archive failed integrity check."
            }

            Move-Item -LiteralPath $tempZip -Destination $zipPath -Force
            $zippedSignatures[$path] = $sig
            Write-Output "[ZIPPED] $zipName (size=$($info.Length) bytes, from=$path)"
            $pathsToRemove += $path
        } catch {
            Remove-Item -LiteralPath $tempZip -Force -ErrorAction SilentlyContinue
            Write-Output "[WAIT/RETRY] $zipName : $($_.Exception.Message)"
        }
    }

    foreach ($p in $pathsToRemove) {
        $pending.Remove($p)
    }

    Start-Sleep -Milliseconds 1000
}

Unregister-Event -SourceIdentifier $sourceId -ErrorAction SilentlyContinue
$fsw.Dispose()
