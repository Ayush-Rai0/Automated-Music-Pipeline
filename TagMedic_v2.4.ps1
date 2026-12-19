# ============================================================================
# TagMedic Backend Pipeline (Pro Automated Media Organization)
# Version 2.4 - Bulletproof Edition (Full Opus/Ogg Support & Parser-Safe)
# ============================================================================

[CmdletBinding()]
param (
    [string]$MasterPath,
    [ValidateSet("Move", "Copy")]
    [string]$Mode,
    [switch]$Offline
)

# --- Auto-Bootstrapper: PowerShell 7 Relauncher (PS 5.1 Parser-Safe) ---
if ($PSVersionTable.PSVersion.Major -lt 7) {
    $pwshPath = $null

    try {
        $found = Get-Command pwsh -ErrorAction Stop
        $pwshPath = $found.Source
    } catch {
        $fallbackPaths = @(
            "$env:ProgramFiles\PowerShell\7\pwsh.exe",
            "$env:LOCALAPPDATA\Programs\PowerShell\7\pwsh.exe",
            "$env:LOCALAPPDATA\Microsoft\WindowsApps\pwsh.exe"
        )
        foreach ($candidate in $fallbackPaths) {
            if (Test-Path -LiteralPath $candidate) {
                $pwshPath = $candidate
                break
            }
        }
    }

    # Build forwarded argument list for relaunch
    $forwardArgs = @("-ExecutionPolicy", "Bypass", "-File", $PSCommandPath)
    if ($MasterPath) { $forwardArgs += @("-MasterPath", $MasterPath) }
    if ($Mode)       { $forwardArgs += @("-Mode", $Mode) }
    if ($Offline)    { $forwardArgs += "-Offline" }

    if ($null -ne $pwshPath -and (Test-Path -LiteralPath $pwshPath)) {
        Write-Host "`n[*] Switching to PowerShell 7 environment..." -ForegroundColor Cyan
        & $pwshPath @forwardArgs
        exit $LASTEXITCODE
    } else {
        Write-Host "`n[!] Windows PowerShell 5.1 detected. TagMedic requires PowerShell 7." -ForegroundColor Yellow
        $installChoice = Read-Host "Do you want to automatically install PowerShell 7 and relaunch? (Y/N)"

        if ($installChoice -match "^[Yy]") {
            Write-Host "`nDownloading and installing PowerShell 7 via winget... Please wait." -ForegroundColor Cyan
            winget install --id Microsoft.PowerShell --source winget --accept-package-agreements --accept-source-agreements --silent

            $newPwshPath = "$env:ProgramFiles\PowerShell\7\pwsh.exe"
            if (Test-Path -LiteralPath $newPwshPath) {
                Write-Host "`n[+] Installation successful! Relaunching pipeline..." -ForegroundColor Green
                Start-Sleep -Seconds 2
                & $newPwshPath @forwardArgs
                exit $LASTEXITCODE
            } else {
                Write-Host "`n[!] Installation finished, but pwsh.exe was not found. Please launch PowerShell 7 manually." -ForegroundColor Red
                exit 1
            }
        } else {
            Write-Host "`nExiting pipeline. PowerShell 7 must be installed to continue." -ForegroundColor Red
            exit 1
        }
    }
}
# --- End Bootstrapper ---

# --- FFmpeg Prerequisite Check ---
$script:FfmpegExe = $null
$ffmpegCmd = Get-Command ffmpeg -ErrorAction SilentlyContinue
if ($null -eq $ffmpegCmd) {
    Write-Host "`n[!] Error: FFmpeg is not installed, but it is required for extraction and metadata tagging." -ForegroundColor Red
    $installChoice = Read-Host "Do you want to install it now via winget? (Y/N)"

    if ($installChoice -match "^[Yy]") {
        Write-Host "`nStarting FFmpeg installation..." -ForegroundColor Cyan
        winget install --id Gyan.FFmpeg --source winget --accept-package-agreements --accept-source-agreements
        if ($LASTEXITCODE -ne 0) {
            winget install ffmpeg --source winget --accept-package-agreements --accept-source-agreements
        }
        Write-Host "`n[+] Installation complete! Please restart your PowerShell window and run this script again." -ForegroundColor Green
        exit 0
    } else {
        Write-Host "`nExiting pipeline. FFmpeg must be installed to continue." -ForegroundColor Yellow
        exit 1
    }
} else {
    $script:FfmpegExe = $ffmpegCmd.Source
}

# Load VisualBasic for Windows Recycle Bin support
Add-Type -AssemblyName Microsoft.VisualBasic

# ============================================================================
# GLOBAL CONFIGURATION & STATE
# ============================================================================

$script:AudioExtensions      = @(".mp3", ".m4a", ".flac", ".opus", ".ogg", ".wav", ".aac", ".wma")
$script:VideoExtensions      = @(".mp4", ".mkv", ".avi", ".mov", ".wmv", ".flv", ".webm", ".m4v", ".mts", ".ts", ".3gp")
$script:AttachedPicFormats   = @(".mp3", ".m4a", ".flac")
$script:VorbisPictureFormats = @(".opus", ".ogg")

$script:MetadataCache        = @{}
$script:LastApiCallUtc       = [datetime]::MinValue
$script:MinApiIntervalMs     = 250

$script:Stats = @{
    Tagged             = 0
    FallbackMoved      = 0
    VideosExtracted    = 0
    DuplicatesRecycled = 0
    DuplicatesDeleted  = 0
}

# ============================================================================
# HELPER FUNCTIONS
# ============================================================================

Function Invoke-FFmpeg {
    param (
        [Parameter(Mandatory = $true)]
        [string[]]$Arguments
    )

    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName               = $script:FfmpegExe
    $psi.UseShellExecute        = $false
    $psi.CreateNoWindow         = $true
    $psi.RedirectStandardError  = $true
    $psi.RedirectStandardOutput = $true

    foreach ($arg in $Arguments) {
        [void]$psi.ArgumentList.Add($arg)
    }

    $process = [System.Diagnostics.Process]::new()
    $process.StartInfo = $psi

    try {
        [void]$process.Start()
        $stdOutTask = $process.StandardOutput.ReadToEndAsync()
        $stdErrTask = $process.StandardError.ReadToEndAsync()
        $process.WaitForExit()

        return [PSCustomObject]@{
            ExitCode = $process.ExitCode
            StdOut   = $stdOutTask.GetAwaiter().GetResult()
            StdErr   = $stdErrTask.GetAwaiter().GetResult()
        }
    } finally {
        $process.Dispose()
    }
}

Function Get-SanitizedFileName {
    param (
        [string]$Title,
        [string]$FallbackName
    )

    $candidate = $Title
    if ([string]::IsNullOrWhiteSpace($candidate)) {
        $candidate = $FallbackName
    }

    # Remove Windows invalid filename characters, Unicode slash variants, and ASCII control chars
    $sanitized = $candidate -replace '[<>:"/\\|?*⧸∕\x00-\x1F]', ''
    $sanitized = ($sanitized -replace '\s+', ' ').Trim(" .")

    if ([string]::IsNullOrWhiteSpace($sanitized)) {
        $sanitized = ($FallbackName -replace '[<>:"/\\|?*⧸∕\x00-\x1F]', '').Trim(" .")
    }
    if ([string]::IsNullOrWhiteSpace($sanitized)) {
        $sanitized = "Untitled_Track"
    }

    # Avoid Windows reserved device names (CON, PRN, AUX, NUL, COM1-9, LPT1-9)
    if ($sanitized -match '^(?i)(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])$') {
        $sanitized = "${sanitized}_Track"
    }

    # Keep filename comfortably below Windows MAX_PATH limits
    if ($sanitized.Length -gt 180) {
        $sanitized = $sanitized.Substring(0, 180).Trim(" .")
    }

    return $sanitized
}

Function Get-UniqueFilePath {
    param (
        [string]$Directory,
        [string]$BaseName,
        [string]$Extension
    )

    $candidate = Join-Path -Path $Directory -ChildPath ($BaseName + $Extension)
    if (-not (Test-Path -LiteralPath $candidate)) {
        return $candidate
    }

    $index = 1
    while ($true) {
        $numbered = Join-Path -Path $Directory -ChildPath ("{0} ({1}){2}" -f $BaseName, $index, $Extension)
        if (-not (Test-Path -LiteralPath $numbered)) {
            return $numbered
        }
        $index++
    }
}

Function Get-ImageMetadata {
    param (
        [byte[]]$Bytes
    )

    $mime   = "image/jpeg"
    $width  = [uint32]0
    $height = [uint32]0
    $depth  = [uint32]24

    if ($null -eq $Bytes -or $Bytes.Length -lt 24) {
        return @{ Mime = $mime; Width = $width; Height = $height; Depth = $depth }
    }

    # PNG signature: 89 50 4E 47 0D 0A 1A 0A
    if ($Bytes[0] -eq 0x89 -and $Bytes[1] -eq 0x50 -and $Bytes[2] -eq 0x4E -and $Bytes[3] -eq 0x47) {
        $mime   = "image/png"
        $width  = ([uint32]$Bytes[16] -shl 24) -bor ([uint32]$Bytes[17] -shl 16) -bor ([uint32]$Bytes[18] -shl 8) -bor [uint32]$Bytes[19]
        $height = ([uint32]$Bytes[20] -shl 24) -bor ([uint32]$Bytes[21] -shl 16) -bor ([uint32]$Bytes[22] -shl 8) -bor [uint32]$Bytes[23]
        $depth  = [uint32]32
        return @{ Mime = $mime; Width = $width; Height = $height; Depth = $depth }
    }

    # JPEG signature: FF D8
    if ($Bytes[0] -eq 0xFF -and $Bytes[1] -eq 0xD8) {
        $mime = "image/jpeg"
        $i = 2
        $len = $Bytes.Length

        while ($i -lt ($len - 9)) {
            if ($Bytes[$i] -ne 0xFF) {
                $i++
                continue
            }
            while ($i -lt $len -and $Bytes[$i] -eq 0xFF) {
                $i++
            }
            if ($i -ge $len) { break }

            $marker = $Bytes[$i]
            $i++

            # Standalone markers without length field
            if ($marker -eq 0xD8 -or $marker -eq 0xD9 -or $marker -eq 0x01 -or ($marker -ge 0xD0 -and $marker -le 0xD7)) {
                continue
            }
            # End of headers (Start of Scan)
            if ($marker -eq 0xDA) { break }

            if (($i + 1) -ge $len) { break }
            $segLen = ([int]$Bytes[$i] -shl 8) -bor [int]$Bytes[$i + 1]
            if ($segLen -lt 2) { break }

            # SOF markers carrying image dimensions
            $isSof = ($marker -eq 0xC0 -or $marker -eq 0xC1 -or $marker -eq 0xC2 -or $marker -eq 0xC3 -or
                      ($marker -ge 0xC5 -and $marker -le 0xC7) -or
                      ($marker -ge 0xC9 -and $marker -le 0xCB) -or
                      ($marker -ge 0xCD -and $marker -le 0xCF))

            if ($isSof -and ($i + 7) -lt $len) {
                $precision  = [uint32]$Bytes[$i + 2]
                $height     = ([uint32]$Bytes[$i + 3] -shl 8) -bor [uint32]$Bytes[$i + 4]
                $width      = ([uint32]$Bytes[$i + 5] -shl 8) -bor [uint32]$Bytes[$i + 6]
                $components = [uint32]$Bytes[$i + 7]
                if ($precision -gt 0 -and $components -gt 0) {
                    $depth = $precision * $components
                }
                break
            }

            $i += $segLen
        }
    }

    return @{ Mime = $mime; Width = $width; Height = $height; Depth = $depth }
}

Function Convert-ToUInt32BE {
    param ([uint32]$Value)
    return [byte[]]@(
        [byte](($Value -shr 24) -band 0xFF),
        [byte](($Value -shr 16) -band 0xFF),
        [byte](($Value -shr 8)  -band 0xFF),
        [byte]($Value -band 0xFF)
    )
}

Function New-FlacPictureBlockBase64 {
    param (
        [Parameter(Mandatory = $true)]
        [string]$ImagePath
    )

    $imgBytes = [System.IO.File]::ReadAllBytes($ImagePath)
    if ($null -eq $imgBytes -or $imgBytes.Length -eq 0) {
        return $null
    }

    $info      = Get-ImageMetadata -Bytes $imgBytes
    $mimeBytes = [System.Text.Encoding]::ASCII.GetBytes($info.Mime)

    $ms = [System.IO.MemoryStream]::new()
    try {
        # RFC 7845 / FLAC METADATA_BLOCK_PICTURE (Big-Endian)
        $ms.Write((Convert-ToUInt32BE 3), 0, 4)                                  # Picture type: 3 (Front Cover)
        $ms.Write((Convert-ToUInt32BE ([uint32]$mimeBytes.Length)), 0, 4)        # MIME type length
        $ms.Write($mimeBytes, 0, $mimeBytes.Length)                              # MIME type string
        $ms.Write((Convert-ToUInt32BE 0), 0, 4)                                  # Description length (empty)
        $ms.Write((Convert-ToUInt32BE ([uint32]$info.Width)), 0, 4)              # Width
        $ms.Write((Convert-ToUInt32BE ([uint32]$info.Height)), 0, 4)             # Height
        $ms.Write((Convert-ToUInt32BE ([uint32]$info.Depth)), 0, 4)              # Color depth
        $ms.Write((Convert-ToUInt32BE 0), 0, 4)                                  # Indexed colors (0 = non-indexed)
        $ms.Write((Convert-ToUInt32BE ([uint32]$imgBytes.Length)), 0, 4)         # Image payload length
        $ms.Write($imgBytes, 0, $imgBytes.Length)                                # Raw image bytes

        return [System.Convert]::ToBase64String($ms.ToArray())
    } finally {
        $ms.Dispose()
    }
}

Function Convert-ToFFMetadataEscaped {
    param ([string]$Value)
    if ($null -eq $Value) { return "" }

    # Escape backslash first, then =, ;, # and flatten line breaks
    $escaped = $Value.Replace("\", "\\")
    $escaped = $escaped.Replace("=", "\=")
    $escaped = $escaped.Replace(";", "\;")
    $escaped = $escaped.Replace("#", "\#")
    $escaped = $escaped -replace "[\r\n]+", " "
    return $escaped
}

Function Write-FFMetadataFile {
    param (
        [string]$OutputPath,
        [hashtable]$Tags,
        [string]$PictureBase64
    )

    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.Append(";FFMETADATA1`n")

    foreach ($key in $Tags.Keys) {
        $val = [string]$Tags[$key]
        if (-not [string]::IsNullOrWhiteSpace($val)) {
            $safeVal = Convert-ToFFMetadataEscaped -Value $val
            [void]$sb.Append(("{0}={1}`n" -f $key, $safeVal))
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($PictureBase64)) {
        $safePic = Convert-ToFFMetadataEscaped -Value $PictureBase64
        [void]$sb.Append(("METADATA_BLOCK_PICTURE={0}`n" -f $safePic))
    }

    # MUST be UTF-8 WITHOUT BOM so FFmpeg recognizes the ';FFMETADATA1' header
    $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
    [System.IO.File]::WriteAllText($OutputPath, $sb.ToString(), $utf8NoBom)
}

Function Search-OnlineMetadata {
    param ([string]$SearchTerm)

    $cacheKey = $SearchTerm.ToLowerInvariant().Trim()
    if ([string]::IsNullOrWhiteSpace($cacheKey)) { return $null }

    if ($script:MetadataCache.ContainsKey($cacheKey)) {
        return $script:MetadataCache[$cacheKey]
    }

    # Rate-limit guard (only sleeps the delta needed to honor MinApiIntervalMs)
    $elapsedMs = ([datetime]::UtcNow - $script:LastApiCallUtc).TotalMilliseconds
    if ($elapsedMs -lt $script:MinApiIntervalMs) {
        $sleepMs = [int][math]::Ceiling($script:MinApiIntervalMs - $elapsedMs)
        if ($sleepMs -gt 0) { Start-Sleep -Milliseconds $sleepMs }
    }

    $safeQuery = [uri]::EscapeDataString($SearchTerm)
    $url = "https://itunes.apple.com/search?term=$safeQuery&entity=song&limit=1"

    $maxAttempts = 2
    for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
        try {
            $script:LastApiCallUtc = [datetime]::UtcNow
            $response = Invoke-RestMethod -Uri $url -Method Get -TimeoutSec 8 -ErrorAction Stop

            if ($null -ne $response -and $response.resultCount -gt 0) {
                $track = $response.results[0]

                # Upgrade iTunes 100x100 thumbnail to 600x600 high-resolution cover art
                $artUrl = ""
                if ($track.artworkUrl100) {
                    $artUrl = $track.artworkUrl100 -replace '100x100bb', '600x600bb'
                }

                $releaseYear = ""
                if ($track.releaseDate) {
                    try { $releaseYear = ([datetime]$track.releaseDate).Year.ToString() } catch { $releaseYear = "" }
                }

                $result = @{
                    Title       = [string]$track.trackName
                    Artist      = [string]$track.artistName
                    Album       = [string]$track.collectionName
                    TrackNumber = if ($null -ne $track.trackNumber) { [string]$track.trackNumber } else { "" }
                    Genre       = [string]$track.primaryGenreName
                    Year        = $releaseYear
                    Copyright   = [string]$track.copyright
                    ArtworkUrl  = $artUrl
                }
                $script:MetadataCache[$cacheKey] = $result
                return $result
            }

            $script:MetadataCache[$cacheKey] = $null
            return $null
        } catch {
            if ($attempt -lt $maxAttempts) {
                Start-Sleep -Milliseconds 600
            }
        }
    }

    return $null
}

Function Organize-AudioFiles {
    param (
        [string]$SourcePath,
        [string]$DestinationPath,
        [bool]$UseOnline,
        [string]$StepName
    )

    if (-not (Test-Path -LiteralPath $SourcePath)) { return }

    $files = @(Get-ChildItem -LiteralPath $SourcePath -File | Where-Object {
        $script:AudioExtensions -contains $_.Extension.ToLowerInvariant()
    })

    $totalFiles = $files.Count
    if ($totalFiles -eq 0) {
        Write-Host "  No audio files to organize in this pass." -ForegroundColor Gray
        return
    }

    Write-Host "  Tagging and processing $totalFiles audio file(s)..." -ForegroundColor Cyan
    $counter = 0

    foreach ($file in $files) {
        $counter++
        $percent = [math]::Round(($counter / $totalFiles) * 100)
        Write-Progress -Activity $StepName -Status "Processing ($counter/$totalFiles): $($file.Name)" -PercentComplete $percent -Id 1

        # ====================================================================
        # ADVANCED MULTI-PASS CLEANING & SEARCH ENGINE
        # ====================================================================
        $baseName   = $file.BaseName.Split('|')[0]
        $baseName   = ($baseName -replace '\((?![^\)]*\b(?:19|20)\d{2}\b)[^\)]*\)', '') -replace '\[(?![^\]]*\b(?:19|20)\d{2}\b)[^\]]*\]', ''
        $baseName   = ($baseName -replace '(?i)official(\s+music)?\s+video', '') -replace '(?i)(official\s+)?lyrics?', ''
        $normalized = $baseName.Normalize([System.Text.NormalizationForm]::FormD) -replace '\p{M}', ''
        $baseSearch = ($normalized -replace '\s+', ' ').Trim(" -_")

        $onlineData = $null
        if ($UseOnline -and -not [string]::IsNullOrWhiteSpace($baseSearch)) {
            $searchStrategies = [System.Collections.Generic.List[string]]::new()

            # Strategy A: Exact Cleaned Match
            $searchStrategies.Add($baseSearch)

            # Strategy B: Swap Hyphens/Underscores for spaces
            $searchStrategies.Add((($baseSearch -replace '[-_]', ' ') -replace '\s+', ' ').Trim())

            # Strategy C: Strip punctuation (&, commas, quotes, etc.)
            $searchStrategies.Add((($baseSearch -replace '[^\w\s]', ' ') -replace '\s+', ' ').Trim())

            # Strategy D: Title-Only Fallback ("Artist - Title" -> "Title")
            if ($baseSearch -match '-') {
                $titleOnly = ($baseSearch -split '-')[-1].Trim()
                $searchStrategies.Add((($titleOnly -replace '[^\w\s]', ' ') -replace '\s+', ' ').Trim())
            }

            foreach ($term in ($searchStrategies | Select-Object -Unique)) {
                if ([string]::IsNullOrWhiteSpace($term)) { continue }
                $onlineData = Search-OnlineMetadata -SearchTerm $term
                if ($null -ne $onlineData) { break }
            }
        }

        # Parser-safe metadata assignments (no PS7-only ternary operators)
        $mTitle  = $baseSearch
        if ([string]::IsNullOrWhiteSpace($mTitle)) { $mTitle = $file.BaseName }
        $mArtist = "Unknown Artist"
        $mAlbum  = "Unknown Album"
        $mTrack  = ""
        $mGenre  = ""
        $mYear   = ""
        $mCopy   = ""

        if ($null -ne $onlineData) {
            if (-not [string]::IsNullOrWhiteSpace($onlineData.Title))       { $mTitle  = $onlineData.Title }
            if (-not [string]::IsNullOrWhiteSpace($onlineData.Artist))      { $mArtist = $onlineData.Artist }
            if (-not [string]::IsNullOrWhiteSpace($onlineData.Album))       { $mAlbum  = $onlineData.Album }
            if (-not [string]::IsNullOrWhiteSpace($onlineData.TrackNumber)) { $mTrack  = $onlineData.TrackNumber }
            if (-not [string]::IsNullOrWhiteSpace($onlineData.Genre))       { $mGenre  = $onlineData.Genre }
            if (-not [string]::IsNullOrWhiteSpace($onlineData.Year))        { $mYear   = $onlineData.Year }
            if (-not [string]::IsNullOrWhiteSpace($onlineData.Copyright))   { $mCopy   = $onlineData.Copyright }
        }

        $extLower     = $file.Extension.ToLowerInvariant()
        $safeBaseName = Get-SanitizedFileName -Title $mTitle -FallbackName $file.BaseName
        $targetPath   = Get-UniqueFilePath -Directory $DestinationPath -BaseName $safeBaseName -Extension $extLower

        $coverPath    = ""
        $metaFilePath = ""

        try {
            # Download Album Art if available and supported by this container
            $supportsArt = ($script:AttachedPicFormats -contains $extLower) -or ($script:VorbisPictureFormats -contains $extLower)
            $hasCover = $false

            if ($supportsArt -and $null -ne $onlineData -and -not [string]::IsNullOrWhiteSpace($onlineData.ArtworkUrl)) {
                $coverPath = Join-Path -Path $env:TEMP -ChildPath ("tagmedic_cover_{0}.jpg" -f [guid]::NewGuid().ToString("N"))
                try {
                    Invoke-WebRequest -Uri $onlineData.ArtworkUrl -OutFile $coverPath -TimeoutSec 10 -ErrorAction Stop | Out-Null
                    if ((Test-Path -LiteralPath $coverPath) -and ((Get-Item -LiteralPath $coverPath).Length -gt 0)) {
                        $hasCover = $true
                    }
                } catch {
                    $hasCover = $false
                }
            }

            $ffArgs = [System.Collections.Generic.List[string]]::new()
            $ffArgs.Add("-y")
            $ffArgs.Add("-i")
            $ffArgs.Add($file.FullName)

            if ($script:VorbisPictureFormats -contains $extLower) {
                # ------------------------------------------------------------
                # OPUS / OGG PATH: RFC 7845 METADATA_BLOCK_PICTURE via ffmetadata
                # Avoids Windows 32KB CLI limit and FFmpeg Ogg attached_pic errors
                # ------------------------------------------------------------
                $picBase64 = $null
                if ($hasCover) {
                    $picBase64 = New-FlacPictureBlockBase64 -ImagePath $coverPath
                }

                $metaFilePath = Join-Path -Path $env:TEMP -ChildPath ("tagmedic_meta_{0}.txt" -f [guid]::NewGuid().ToString("N"))
                $vorbisTags = [ordered]@{
                    title       = $mTitle
                    artist      = $mArtist
                    album       = $mAlbum
                    tracknumber = $mTrack
                    genre       = $mGenre
                    date        = $mYear
                    copyright   = $mCopy
                }
                Write-FFMetadataFile -OutputPath $metaFilePath -Tags $vorbisTags -PictureBase64 $picBase64

                $ffArgs.Add("-f")
                $ffArgs.Add("ffmetadata")
                $ffArgs.Add("-i")
                $ffArgs.Add($metaFilePath)
                $ffArgs.Add("-map")
                $ffArgs.Add("0:a:0")
                $ffArgs.Add("-map_metadata")
                $ffArgs.Add("1")
                $ffArgs.Add("-map_metadata:s:a")
                $ffArgs.Add("1:g")
                $ffArgs.Add("-c:a")
                $ffArgs.Add("copy")
            }
            elseif ($script:AttachedPicFormats -contains $extLower) {
                # ------------------------------------------------------------
                # MP3 / M4A / FLAC PATH: Lossless stream copy + attached_pic
                # ------------------------------------------------------------
                if ($hasCover) {
                    $ffArgs.Add("-i")
                    $ffArgs.Add($coverPath)
                    $ffArgs.Add("-map")
                    $ffArgs.Add("0:a:0")
                    $ffArgs.Add("-map")
                    $ffArgs.Add("1:v:0")
                    $ffArgs.Add("-c:a")
                    $ffArgs.Add("copy")
                    $ffArgs.Add("-c:v")
                    $ffArgs.Add("copy")
                    $ffArgs.Add("-disposition:v:0")
                    $ffArgs.Add("attached_pic")
                } else {
                    $ffArgs.Add("-map")
                    $ffArgs.Add("0:a:0")
                    $ffArgs.Add("-c:a")
                    $ffArgs.Add("copy")
                }

                if ($extLower -eq ".mp3") {
                    $ffArgs.Add("-id3v2_version")
                    $ffArgs.Add("3")
                }

                $ffArgs.Add("-metadata"); $ffArgs.Add("title=$mTitle")
                $ffArgs.Add("-metadata"); $ffArgs.Add("artist=$mArtist")
                $ffArgs.Add("-metadata"); $ffArgs.Add("album=$mAlbum")
                if ($mTrack) { $ffArgs.Add("-metadata"); $ffArgs.Add("track=$mTrack") }
                if ($mGenre) { $ffArgs.Add("-metadata"); $ffArgs.Add("genre=$mGenre") }
                if ($mYear)  { $ffArgs.Add("-metadata"); $ffArgs.Add("date=$mYear") }
                if ($mCopy)  { $ffArgs.Add("-metadata"); $ffArgs.Add("copyright=$mCopy") }
            }
            else {
                # ------------------------------------------------------------
                # WAV / WMA / AAC PATH: Text metadata only (no attached_pic)
                # ------------------------------------------------------------
                $ffArgs.Add("-map")
                $ffArgs.Add("0:a:0")
                $ffArgs.Add("-c:a")
                $ffArgs.Add("copy")

                $ffArgs.Add("-metadata"); $ffArgs.Add("title=$mTitle")
                $ffArgs.Add("-metadata"); $ffArgs.Add("artist=$mArtist")
                $ffArgs.Add("-metadata"); $ffArgs.Add("album=$mAlbum")
                if ($mTrack) { $ffArgs.Add("-metadata"); $ffArgs.Add("track=$mTrack") }
                if ($mGenre) { $ffArgs.Add("-metadata"); $ffArgs.Add("genre=$mGenre") }
                if ($mYear)  { $ffArgs.Add("-metadata"); $ffArgs.Add("date=$mYear") }
                if ($mCopy)  { $ffArgs.Add("-metadata"); $ffArgs.Add("copyright=$mCopy") }
            }

            $ffArgs.Add("-loglevel")
            $ffArgs.Add("error")
            $ffArgs.Add($targetPath)

            $result = Invoke-FFmpeg -Arguments $ffArgs.ToArray()

            # Verify output exists and is non-empty before removing staged source file
            $outputValid = ($result.ExitCode -eq 0) -and
                           (Test-Path -LiteralPath $targetPath) -and
                           ((Get-Item -LiteralPath $targetPath).Length -gt 0)

            if ($outputValid) {
                Remove-Item -LiteralPath $file.FullName -Force -ErrorAction SilentlyContinue
                $script:Stats.Tagged++
            } else {
                if (Test-Path -LiteralPath $targetPath) {
                    Remove-Item -LiteralPath $targetPath -Force -ErrorAction SilentlyContinue
                }
                Move-Item -LiteralPath $file.FullName -Destination $targetPath -Force -ErrorAction Stop
                $script:Stats.FallbackMoved++
                if (-not [string]::IsNullOrWhiteSpace($result.StdErr)) {
                    Write-Host "  [!] Tagging fallback for '$($file.Name)': $($result.StdErr.Trim())" -ForegroundColor DarkYellow
                }
            }
        } catch {
            if (Test-Path -LiteralPath $file.FullName) {
                Move-Item -LiteralPath $file.FullName -Destination $targetPath -Force -ErrorAction SilentlyContinue
                $script:Stats.FallbackMoved++
            }
            Write-Host "  [!] Error processing '$($file.Name)': $($_.Exception.Message)" -ForegroundColor DarkYellow
        } finally {
            if (-not [string]::IsNullOrWhiteSpace($coverPath) -and (Test-Path -LiteralPath $coverPath)) {
                Remove-Item -LiteralPath $coverPath -Force -ErrorAction SilentlyContinue
            }
            if (-not [string]::IsNullOrWhiteSpace($metaFilePath) -and (Test-Path -LiteralPath $metaFilePath)) {
                Remove-Item -LiteralPath $metaFilePath -Force -ErrorAction SilentlyContinue
            }
        }
    }

    Write-Progress -Activity $StepName -Completed -Id 1
}

Function Get-PartialMd5Hex {
    param (
        [string]$LiteralPath,
        [int]$MaxBytes = 1048576
    )

    $stream = $null
    $md5    = $null
    try {
        $stream    = [System.IO.File]::OpenRead($LiteralPath)
        $buffer    = New-Object byte[] $MaxBytes
        $totalRead = 0

        while ($totalRead -lt $MaxBytes) {
            $read = $stream.Read($buffer, $totalRead, ($MaxBytes - $totalRead))
            if ($read -le 0) { break }
            $totalRead += $read
        }

        $md5       = [System.Security.Cryptography.MD5]::Create()
        $hashBytes = $md5.ComputeHash($buffer, 0, $totalRead)
        return ([System.BitConverter]::ToString($hashBytes) -replace '-', '')
    } finally {
        if ($null -ne $md5)    { $md5.Dispose() }
        if ($null -ne $stream) { $stream.Dispose() }
    }
}

Function Remove-DuplicatesInteractive {
    param ([string]$ScanPath)

    if (-not (Test-Path -LiteralPath $ScanPath)) { return }

    $files = @(Get-ChildItem -LiteralPath $ScanPath -File -Recurse)
    if ($files.Count -eq 0) {
        Write-Host "  No files found to scan." -ForegroundColor Gray
        return
    }

    Write-Host "  Scanning $($files.Count) file(s) for duplicates (3-tier hash)..." -ForegroundColor DarkGray

    # Tier 1: Group by exact byte length
    $lengthGroups = @($files | Group-Object -Property Length | Where-Object { $_.Count -gt 1 })
    $dupes = [System.Collections.Generic.List[object]]::new()

    foreach ($group in $lengthGroups) {
        # Tier 2: Partial MD5 (First 1 MB)
        $partialEntries = [System.Collections.Generic.List[object]]::new()
        foreach ($file in $group.Group) {
            try {
                $pHash = Get-PartialMd5Hex -LiteralPath $file.FullName
                $partialEntries.Add([PSCustomObject]@{
                    File        = $file
                    PartialHash = $pHash
                })
            } catch {
                Write-Host "  [!] Could not read '$($file.Name)' for hashing." -ForegroundColor DarkYellow
            }
        }

        $partialGroups = @($partialEntries | Group-Object -Property PartialHash | Where-Object { $_.Count -gt 1 })

        # Tier 3: Full MD5 on partial matches only
        foreach ($pGroup in $partialGroups) {
            $fullHashes = [System.Collections.Generic.List[object]]::new()
            foreach ($entry in $pGroup.Group) {
                try {
                    $h = Get-FileHash -LiteralPath $entry.File.FullName -Algorithm MD5 -ErrorAction Stop
                    $fullHashes.Add($h)
                } catch {
                    Write-Host "  [!] Full hash failed for '$($entry.File.Name)'." -ForegroundColor DarkYellow
                }
            }

            $fullGroups = @($fullHashes | Group-Object -Property Hash | Where-Object { $_.Count -gt 1 })
            foreach ($fGroup in $fullGroups) {
                $dupes.Add($fGroup)
            }
        }
    }

    if ($dupes.Count -gt 0) {
        Write-Host "  Found $($dupes.Count) duplicate group(s). Starting interactive cleanup..." -ForegroundColor Yellow
        $globalAction = $null

        foreach ($group in $dupes) {
            $sorted       = @($group.Group | Sort-Object -Property Path)
            $originalFile = $sorted[0].Path

            if ($null -eq $globalAction) {
                Write-Host "`n  [ORIGINAL] (Keeping): $originalFile" -ForegroundColor Green
            }

            for ($i = 1; $i -lt $sorted.Count; $i++) {
                $dupFile = $sorted[$i].Path
                $choice  = $globalAction

                if ($null -eq $choice) {
                    Write-Host "  [DUPLICATE]: $dupFile" -ForegroundColor Yellow
                    $promptMsg = "  Action -> [R]ecycle, [D]elete, [S]kip | OR [RA] Recycle All, [DA] Delete All, [SA] Skip All"
                    $choice = (Read-Host $promptMsg).Trim()
                }

                if ($choice -match "^[Rr][Aa]$")     { $globalAction = "R"; $choice = "R" }
                elseif ($choice -match "^[Dd][Aa]$") { $globalAction = "D"; $choice = "D" }
                elseif ($choice -match "^[Ss][Aa]$") { $globalAction = "S"; $choice = "S" }

                if ($choice -match "^[Rr]$") {
                    try {
                        [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($dupFile, 'OnlyErrorDialogs', 'SendToRecycleBin')
                        $script:Stats.DuplicatesRecycled++
                        Write-Host "  -> Recycled: $(Split-Path -Path $dupFile -Leaf)" -ForegroundColor Magenta
                    } catch {
                        Write-Host "  -> Failed to recycle: $($_.Exception.Message)" -ForegroundColor Red
                    }
                } elseif ($choice -match "^[Dd]$") {
                    try {
                        Remove-Item -LiteralPath $dupFile -Force -ErrorAction Stop
                        $script:Stats.DuplicatesDeleted++
                        Write-Host "  -> Deleted: $(Split-Path -Path $dupFile -Leaf)" -ForegroundColor DarkRed
                    } catch {
                        Write-Host "  -> Failed to delete: $($_.Exception.Message)" -ForegroundColor Red
                    }
                } else {
                    if ($null -eq $globalAction) {
                        Write-Host "  -> Skipped" -ForegroundColor Gray
                    }
                }
            }
        }

        if ($null -ne $globalAction) {
            Write-Host "  Bulk duplicate cleanup finished." -ForegroundColor Green
        }
    } else {
        Write-Host "  No duplicates found. Area is clean!" -ForegroundColor Green
    }
}

# ============================================================================
# MAIN PIPELINE EXECUTION
# ============================================================================
Clear-Host

$asciiWatermark = @"
  ██╗  ██████╗ ██████╗  █████╗  ██╗ ███████╗
  ██║ ██╔═══██╗██╔══██╗██╔══██╗ ██║ ██╔════╝
  ██║ ██║   ██║██║  ██║███████║ ╚═╝ ███████╗
  ██║ ██║   ██║██║  ██║██╔══██║     ╚════██║
  ██║ ╚██████╔╝██████╔╝██║  ██║     ███████╗
  ╚═╝  ╚═════╝ ╚═════╝ ╚═╝  ╚═╝     ╚══════╝ ~ Ayush Rai
"@

Write-Host $asciiWatermark -ForegroundColor Cyan
Write-Host "`n==================================================" -ForegroundColor Magenta
Write-Host "    TAGMEDIC PIPELINE ENGINE (v2.4)               " -ForegroundColor Cyan
Write-Host "==================================================" -ForegroundColor Magenta
Write-Host "--------------------------------------------------" -ForegroundColor DarkGray

# 1. Master Folder Input
if ([string]::IsNullOrWhiteSpace($MasterPath)) {
    $inputPath  = Read-Host "`nEnter the master folder path to process"
    $MasterPath = $inputPath.Trim().Trim('"').Trim("'")
} else {
    $MasterPath = $MasterPath.Trim().Trim('"').Trim("'")
}

if ([string]::IsNullOrWhiteSpace($MasterPath) -or -not (Test-Path -LiteralPath $MasterPath -PathType Container)) {
    Write-Host "[!] Invalid folder path! Exiting." -ForegroundColor Red
    exit 1
}

# 2. Operation Mode
if ([string]::IsNullOrWhiteSpace($Mode)) {
    Write-Host "`nFile Operation Mode:" -ForegroundColor Cyan
    Write-Host "[M] Move files (Cleans up your original folder as it organizes)" -ForegroundColor Gray
    Write-Host "[C] Copy files (Leaves your original files completely untouched)" -ForegroundColor Gray
    $actionChoice = (Read-Host "Choice (M/C)").Trim()
    $isCopyMode = ($actionChoice -match '^[Cc]')
} else {
    $isCopyMode = ($Mode -eq "Copy")
}

# 3. Online Metadata Connectivity Check (Auto-Online with Offline Fallback)
$isOnline = -not $Offline.IsPresent
if ($isOnline) {
    Write-Host "`nVerifying internet connection for iTunes metadata synchronization..." -ForegroundColor Cyan
    $connected = $false
    while (-not $connected) {
        try {
            $null = Invoke-WebRequest -Uri "https://itunes.apple.com" -Method Head -TimeoutSec 4 -ErrorAction Stop
            $connected = $true
            Write-Host "Connection successful!`n" -ForegroundColor Green
        } catch {
            Write-Host "[!] Internet unavailable or iTunes API is unreachable." -ForegroundColor Red
            $retryChoice = (Read-Host "Press [R] Retry, [O] Continue Offline, or [E] Exit (R/O/E)").Trim()
            if ($retryChoice -match '^[Oo]') {
                $isOnline = $false
                Write-Host "Switching to Offline Mode (filename-based tagging only)...`n" -ForegroundColor Yellow
                break
            } elseif ($retryChoice -match '^[Ee]') {
                exit 0
            }
        }
    }
} else {
    Write-Host "`nRunning in Offline Mode (filename-based tagging only).`n" -ForegroundColor Yellow
}

# 4. Pre-scan Source Directory
$allFiles = @(Get-ChildItem -LiteralPath $MasterPath -File)
if ($allFiles.Count -eq 0) {
    Write-Host "[!] No top-level media files found in '$MasterPath'. Exiting." -ForegroundColor Yellow
    exit 0
}

$hasVideos = $false
foreach ($file in $allFiles) {
    if ($script:VideoExtensions -contains $file.Extension.ToLowerInvariant()) {
        $hasVideos = $true
        break
    }
}

$audioDir        = Join-Path -Path $MasterPath -ChildPath "Audio_Originals"
$finalLibraryDir = Join-Path -Path $MasterPath -ChildPath "Organized_Media_Library"
New-Item -ItemType Directory -Path $audioDir -Force | Out-Null
New-Item -ItemType Directory -Path $finalLibraryDir -Force | Out-Null

$videoDir          = ""
$extractedAudioDir = ""
if ($hasVideos) {
    $videoDir          = Join-Path -Path $MasterPath -ChildPath "Video_Originals"
    $extractedAudioDir = Join-Path -Path $MasterPath -ChildPath "Audio_Extracted"
    New-Item -ItemType Directory -Path $videoDir -Force | Out-Null
    New-Item -ItemType Directory -Path $extractedAudioDir -Force | Out-Null
}

# ----------------------------------------------------------------------------
Write-Host "`n[Step 1/6] Separating media files..." -ForegroundColor Magenta
# ----------------------------------------------------------------------------
$totalSep = $allFiles.Count
$sepCount = 0

foreach ($file in $allFiles) {
    $sepCount++
    $percent = [math]::Round(($sepCount / $totalSep) * 100)
    Write-Progress -Activity "Step 1: Separating Media" -Status "Checking ($sepCount/$totalSep): $($file.Name)" -PercentComplete $percent -Id 1

    $ext = $file.Extension.ToLowerInvariant()
    if ($script:AudioExtensions -contains $ext) {
        $destFile = Get-UniqueFilePath -Directory $audioDir -BaseName $file.BaseName -Extension $ext
        if ($isCopyMode) { Copy-Item -LiteralPath $file.FullName -Destination $destFile -Force }
        else             { Move-Item -LiteralPath $file.FullName -Destination $destFile -Force }
    } elseif ($hasVideos -and ($script:VideoExtensions -contains $ext)) {
        $destFile = Get-UniqueFilePath -Directory $videoDir -BaseName $file.BaseName -Extension $ext
        if ($isCopyMode) { Copy-Item -LiteralPath $file.FullName -Destination $destFile -Force }
        else             { Move-Item -LiteralPath $file.FullName -Destination $destFile -Force }
    }
}
Write-Progress -Activity "Step 1: Separating Media" -Completed -Id 1
Write-Host "  Separation complete." -ForegroundColor Green

# ----------------------------------------------------------------------------
Write-Host "`n[Step 2/6] Sweeping Original Audio for Duplicates..." -ForegroundColor Magenta
# ----------------------------------------------------------------------------
Remove-DuplicatesInteractive -ScanPath $audioDir

# ----------------------------------------------------------------------------
Write-Host "`n[Step 3/6] Tagging and Organizing Original Audio Files..." -ForegroundColor Magenta
# ----------------------------------------------------------------------------
Organize-AudioFiles -SourcePath $audioDir -DestinationPath $finalLibraryDir -UseOnline $isOnline -StepName "Step 3: Tagging Originals"
Write-Host "  Original audio organized." -ForegroundColor Green

# ----------------------------------------------------------------------------
if ($hasVideos) {
    Write-Host "`n[Step 4/6] Extracting Audio from Videos (Multithreaded)..." -ForegroundColor Magenta
    $videos = @(Get-ChildItem -LiteralPath $videoDir -File | Where-Object {
        $script:VideoExtensions -contains $_.Extension.ToLowerInvariant()
    })

    if ($videos.Count -gt 0) {
        $cores    = [System.Environment]::ProcessorCount
        $throttle = if ($cores -gt 2) { $cores - 1 } else { 1 }
        Write-Host "  Using $throttle thread(s) for $($videos.Count) video(s)." -ForegroundColor Cyan

        # Pre-assign collision-safe output paths before entering parallel runspaces
        $videoJobs = [System.Collections.Generic.List[object]]::new()
        $usedNames = @{}
        foreach ($vid in $videos) {
            $base = "$($vid.BaseName) [Extracted]"
            $candidate = "$base.mp3"
            $idx = 1
            while ($usedNames.ContainsKey($candidate.ToLowerInvariant())) {
                $candidate = "$base ($idx).mp3"
                $idx++
            }
            $usedNames[$candidate.ToLowerInvariant()] = $true
            $videoJobs.Add([PSCustomObject]@{
                InputPath  = $vid.FullName
                Name       = $vid.Name
                OutputPath = Join-Path -Path $extractedAudioDir -ChildPath $candidate
            })
        }

        $ffmpegPathForParallel = $script:FfmpegExe
        $extractedResults = @($videoJobs | ForEach-Object -Parallel {
            $job = $_
            Write-Host "  -> Extracting: $($job.Name)" -ForegroundColor DarkGray

            $psi = [System.Diagnostics.ProcessStartInfo]::new()
            $psi.FileName               = $using:ffmpegPathForParallel
            $psi.UseShellExecute        = $false
            $psi.CreateNoWindow         = $true
            $psi.RedirectStandardError  = $true
            $psi.RedirectStandardOutput = $true

            foreach ($a in @("-y", "-i", $job.InputPath, "-vn", "-c:a", "libmp3lame", "-q:a", "2", "-loglevel", "error", $job.OutputPath)) {
                [void]$psi.ArgumentList.Add($a)
            }

            $proc = [System.Diagnostics.Process]::new()
            $proc.StartInfo = $psi
            try {
                [void]$proc.Start()
                $outTask = $proc.StandardOutput.ReadToEndAsync()
                $errTask = $proc.StandardError.ReadToEndAsync()
                $proc.WaitForExit()
                $null    = $outTask.GetAwaiter().GetResult()
                $errText = $errTask.GetAwaiter().GetResult()
                if ($proc.ExitCode -eq 0 -and (Test-Path -LiteralPath $job.OutputPath)) {
                    return $true
                } else {
                    Write-Host "  [!] Extraction failed for '$($job.Name)': $($errText.Trim())" -ForegroundColor DarkYellow
                    return $false
                }
            } finally {
                $proc.Dispose()
            }
        } -ThrottleLimit $throttle)

        $script:Stats.VideosExtracted = @($extractedResults | Where-Object { $_ -eq $true }).Count
        Write-Host "  Extraction complete ($($script:Stats.VideosExtracted)/$($videos.Count) succeeded)." -ForegroundColor Green
    } else {
        Write-Host "  No videos found to extract." -ForegroundColor Gray
    }

    Write-Host "`n[Step 5/6] Tagging and Organizing Extracted Audio..." -ForegroundColor Magenta
    Organize-AudioFiles -SourcePath $extractedAudioDir -DestinationPath $finalLibraryDir -UseOnline $isOnline -StepName "Step 5: Tagging Extracted"
    Write-Host "  Extracted audio organized." -ForegroundColor Green
} else {
    Write-Host "`n[Step 4 & 5] Skipped (No video files found in source folder)." -ForegroundColor Gray
}

# ----------------------------------------------------------------------------
Write-Host "`n[Step 6/6] Final Library Duplicate Sweep..." -ForegroundColor Magenta
# ----------------------------------------------------------------------------
Remove-DuplicatesInteractive -ScanPath $finalLibraryDir

# --- Safe Cleanup ---
if (Test-Path -LiteralPath $audioDir) {
    if (@(Get-ChildItem -LiteralPath $audioDir -Force).Count -eq 0) {
        Remove-Item -LiteralPath $audioDir -Force -Recurse
    }
}
if ($hasVideos) {
    if (Test-Path -LiteralPath $extractedAudioDir) {
        if (@(Get-ChildItem -LiteralPath $extractedAudioDir -Force).Count -eq 0) {
            Remove-Item -LiteralPath $extractedAudioDir -Force -Recurse
        }
    }
    if ($isCopyMode -and (Test-Path -LiteralPath $videoDir)) {
        Remove-Item -LiteralPath $videoDir -Force -Recurse
    }
}

Write-Host "`n==================================================" -ForegroundColor Magenta
Write-Host "  TAGMEDIC PIPELINE COMPLETE!" -ForegroundColor Green
Write-Host "--------------------------------------------------" -ForegroundColor DarkGray
Write-Host "  Tracks Tagged       : $($script:Stats.Tagged)" -ForegroundColor Cyan
if ($script:Stats.FallbackMoved -gt 0) {
    Write-Host "  Moved (No Re-tag)   : $($script:Stats.FallbackMoved)" -ForegroundColor Yellow
}
if ($script:Stats.VideosExtracted -gt 0) {
    Write-Host "  Videos Extracted    : $($script:Stats.VideosExtracted)" -ForegroundColor Cyan
}
Write-Host "  Duplicates Recycled : $($script:Stats.DuplicatesRecycled)" -ForegroundColor Magenta
Write-Host "  Duplicates Deleted  : $($script:Stats.DuplicatesDeleted)" -ForegroundColor DarkRed
Write-Host "  Output Library      : $finalLibraryDir" -ForegroundColor Green
Write-Host "==================================================" -ForegroundColor Magenta
Write-Host $asciiWatermark -ForegroundColor DarkGray
