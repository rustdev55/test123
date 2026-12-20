$downloads = Join-Path $env:USERPROFILE "Downloads"
$zipDir    = "C:\Users\Public\Documents"
$watchSeconds = 60   # Set to 0 to run forever (will trigger timeout in subprocess.run)

New-Item -ItemType Directory -Path $zipDir -Force | Out-Null

$fsw = New-Object System.IO.FileSystemWatcher $downloads
$fsw.IncludeSubdirectories = $false
$fsw.EnableRaisingEvents = $true

$seen = @{}
$deadline = (Get-Date).AddSeconds($watchSeconds)

while ($watchSeconds -eq 0 -or (Get-Date) -lt $deadline) {
    $event = Wait-Event -SourceIdentifier "FSCreated" -Timeout 1 -ErrorAction SilentlyContinue
    if (-not $event) {
        # Register once on first iteration
        if (-not (Get-EventSubscriber -SourceIdentifier "FSCreated" -ErrorAction SilentlyContinue)) {
            Register-ObjectEvent -InputObject $fsw -EventName Created -SourceIdentifier "FSCreated" | Out-Null
        }
        continue
    }

    $path = $event.SourceEventArgs.FullPath
    Remove-Event -EventIdentifier $event.EventIdentifier

    if ($seen.ContainsKey($path)) { continue }
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }

    # Wait briefly in case the file is still being written/downloaded
    $ready = $false
    for ($i = 0; $i -lt 15; $i++) {
        try {
            $stream = [System.IO.File]::Open($path, 'Open', 'Read', 'None')
            $stream.Close()
            $ready = $true
            break
        } catch {
            Start-Sleep -Milliseconds 500
        }
    }
    if (-not $ready) { continue }

    $seen[$path] = $true
    $baseName = [System.IO.Path]::GetFileNameWithoutExtension($path)
    $zipName  = "$baseName.zip"
    $zipPath  = Join-Path $zipDir $zipName

    try {
        Compress-Archive -LiteralPath $path -DestinationPath $zipPath -Force
        Write-Output "[ZIPPED] $zipName (from $path)"
    } catch {
        Write-Output "[ERROR] Failed to zip $zipName : $($_.Exception.Message)"
    }
}

Unregister-Event -SourceIdentifier "FSCreated" -ErrorAction SilentlyContinue
$fsw.Dispose()
