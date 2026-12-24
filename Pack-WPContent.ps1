
# ============================================================
# WordPress wp-content Smart ZIP Archiver
# Windows 11 / Windows PowerShell 5.1+
#
# Smart adaptive splitting + greedy merging
# Actual ZIP size validation
# Independent archives
# Preserves all directories, including empty directories
# SHA256 manifests
# Never modifies source files
# ============================================================

$ErrorActionPreference = "Stop"

# ------------------------------------------------------------
# INTERACTIVE PATH INPUT
# ------------------------------------------------------------

Clear-Host

Write-Host "==================================================" -ForegroundColor Cyan
Write-Host "       WORDPRESS SMART ZIP BACKUP" -ForegroundColor Cyan
Write-Host "==================================================" -ForegroundColor Cyan
Write-Host ""

$Source = (Read-Host "Source Path (original wp-content folder)").Trim().Trim('"')
$Output = (Read-Host "ZIP Path (new folder for ZIP archives and manifests)").Trim().Trim('"')

if ([string]::IsNullOrWhiteSpace($Source)) {
    throw "Source Path cannot be empty."
}

if ([string]::IsNullOrWhiteSpace($Output)) {
    throw "ZIP Path cannot be empty."
}

# ------------------------------------------------------------
# CONFIGURATION
# ------------------------------------------------------------

$MaxZipBytes = 9MB
$InitialGroupBytes = 100MB

# ------------------------------------------------------------
# VALIDATE PATHS
# ------------------------------------------------------------

if (-not (Test-Path -LiteralPath $Source -PathType Container)) {
    throw "Source folder not found: $Source"
}

$Source = (Resolve-Path -LiteralPath $Source).Path.TrimEnd('\', '/')
$Output = [System.IO.Path]::GetFullPath($Output).TrimEnd('\', '/')

$Separator = [System.IO.Path]::DirectorySeparatorChar
$SourcePrefix = $Source + $Separator
$OutputPrefix = $Output + $Separator

if (
    $Output.Equals($Source, [System.StringComparison]::OrdinalIgnoreCase) -or
    $Output.StartsWith($SourcePrefix, [System.StringComparison]::OrdinalIgnoreCase) -or
    $Source.StartsWith($OutputPrefix, [System.StringComparison]::OrdinalIgnoreCase)
) {
    throw "ZIP Path and Source Path must be separate, non-overlapping folders."
}

if (Test-Path -LiteralPath $Output) {

    # Reuse an existing output folder only when it is completely empty.
    $ExistingItems = @(
        Get-ChildItem -LiteralPath $Output -Force
    )

    if ($ExistingItems.Count -gt 0) {
        throw "ZIP Path already exists and is not empty. Choose an empty output folder: $Output"
    }

    Write-Host "Existing output folder is empty. Using it..." -ForegroundColor Green
}
else {
    $OutputParent = Split-Path -Parent $Output

    if (!(Test-Path -LiteralPath $OutputParent -PathType Container)) {
        New-Item -ItemType Directory -Path $OutputParent -Force | Out-Null
    }

    New-Item -ItemType Directory -Path $Output | Out-Null
}

Write-Host "`nPaths accepted." -ForegroundColor Green
Write-Host "Source : $Source" -ForegroundColor Gray
Write-Host "ZIP    : $Output" -ForegroundColor Gray

$WorkFolder = Join-Path $Output ".work"
New-Item -ItemType Directory -Path $WorkFolder | Out-Null

Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

# ------------------------------------------------------------
# COLLECTIONS
# ------------------------------------------------------------

$FileRecords = [System.Collections.Generic.List[object]]::new()
$DirectoryRecords = [System.Collections.Generic.List[object]]::new()
$ArchiveRecords = [System.Collections.Generic.List[object]]::new()

$InitialGroups = [System.Collections.Generic.List[object]]::new()
$FitGroups = [System.Collections.Generic.List[object]]::new()
$FinalGroups = [System.Collections.Generic.List[object]]::new()

$script:TempCounter = 0
$script:ArchiveCounter = 0

# ------------------------------------------------------------
# SCAN SOURCE
# ------------------------------------------------------------

Write-Host "`nScanning source folder..." -ForegroundColor Cyan

$AllFiles = @(
    Get-ChildItem -LiteralPath $Source -File -Recurse -Force |
    Sort-Object FullName
)

$AllDirectories = @(
    Get-ChildItem -LiteralPath $Source -Directory -Recurse -Force |
    Sort-Object FullName
)

Write-Host "Files       : $($AllFiles.Count)"
Write-Host "Directories : $($AllDirectories.Count)"

function Get-RelativePath {
    param([string]$FullPath)

    return $FullPath.Substring(
        $Source.Length
    ).TrimStart('\').Replace('\', '/')
}

# ------------------------------------------------------------
# CREATE ZIP AND RETURN ITS ACTUAL SIZE
# Temporary archives are deleted after measurement.
# ------------------------------------------------------------

function Get-ZipSize {
    param(
        [System.IO.FileInfo[]]$Group
    )

    $script:TempCounter++

    $tempPath = Join-Path $WorkFolder (
        "test-{0:D6}.zip" -f $script:TempCounter
    )

    $zip = $null

    try {
        $zip = [System.IO.Compression.ZipFile]::Open(
            $tempPath,
            [System.IO.Compression.ZipArchiveMode]::Create
        )

        foreach ($file in $Group) {

            $relative = Get-RelativePath $file.FullName

            [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile(
                $zip,
                $file.FullName,
                $relative,
                [System.IO.Compression.CompressionLevel]::Optimal
            ) | Out-Null
        }
    }
    finally {
        if ($null -ne $zip) {
            $zip.Dispose()
        }
    }

    $size = (Get-Item -LiteralPath $tempPath).Length

    Remove-Item -LiteralPath $tempPath -Force

    return [long]$size
}

# ------------------------------------------------------------
# STAGE 1: INITIAL GROUPING BY RAW SIZE
# ------------------------------------------------------------

Write-Host "`nPreparing initial groups..." -ForegroundColor Cyan

$currentGroup = [System.Collections.Generic.List[System.IO.FileInfo]]::new()
$currentSize = [long]0

foreach ($file in $AllFiles) {

    if (
        $currentGroup.Count -gt 0 -and
        ($currentSize + $file.Length) -gt $InitialGroupBytes
    ) {
        $InitialGroups.Add(@($currentGroup.ToArray()))
        $currentGroup.Clear()
        $currentSize = 0
    }

    $currentGroup.Add($file)
    $currentSize += $file.Length
}

if ($currentGroup.Count -gt 0) {
    $InitialGroups.Add(@($currentGroup.ToArray()))
}

Write-Host "Initial groups: $($InitialGroups.Count)"

# ------------------------------------------------------------
# STAGE 2: ADAPTIVE SPLITTING
# Split only when actual ZIP size exceeds the limit.
# ------------------------------------------------------------

function Split-UntilFits {
    param(
        [System.IO.FileInfo[]]$Group
    )

    if ($Group.Count -eq 0) {
        return
    }

    $actualSize = Get-ZipSize -Group $Group

    if ($actualSize -le $MaxZipBytes) {
        $FitGroups.Add([object]$Group)

        Write-Host (
            "Fit group: {0} files | {1:N2} MB" -f
            $Group.Count,
            ($actualSize / 1MB)
        ) -ForegroundColor Green

        return
    }

    if ($Group.Count -eq 1) {

        $file = $Group[0]

        $FileRecords.Add([PSCustomObject]@{
            RelativePath = Get-RelativePath $file.FullName
            SizeBytes = $file.Length
            SHA256 = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash
            Archive = ""
            Status = "Skipped"
            Note = "Single file exceeds maximum compressed ZIP size."
        })

        Write-Warning "Skipped: $($file.Name)"
        return
    }

    $middle = [int][Math]::Floor($Group.Count / 2)

    $left = @($Group[0..($middle - 1)])
    $right = @($Group[$middle..($Group.Count - 1)])

    Split-UntilFits -Group $left
    Split-UntilFits -Group $right
}

Write-Host "`nStage 1: Adaptive splitting..." -ForegroundColor Cyan

foreach ($group in $InitialGroups) {
    Split-UntilFits -Group $group
}

Write-Host "`nGroups after splitting: $($FitGroups.Count)"

# ------------------------------------------------------------
# STAGE 3: GREEDY MERGING
# Merge adjacent groups whenever their actual ZIP fits.
# ------------------------------------------------------------

Write-Host "`nStage 2: Smart merging..." -ForegroundColor Cyan

$currentMergedGroup = @()

foreach ($group in $FitGroups) {

    if ($currentMergedGroup.Count -eq 0) {
        $currentMergedGroup = @($group)
        continue
    }

    $candidate = @($currentMergedGroup) + @($group)

    $candidateSize = Get-ZipSize -Group $candidate

    if ($candidateSize -le $MaxZipBytes) {

        $currentMergedGroup = $candidate

        Write-Host (
            "Merged groups: {0} files | {1:N2} MB" -f
            $candidate.Count,
            ($candidateSize / 1MB)
        ) -ForegroundColor DarkGreen
    }
    else {

        $FinalGroups.Add([object]$currentMergedGroup)
        $currentMergedGroup = @($group)
    }
}

if ($currentMergedGroup.Count -gt 0) {
    $FinalGroups.Add([object]$currentMergedGroup)
}

Write-Host "`nFinal file groups: $($FinalGroups.Count)" -ForegroundColor Cyan

# ------------------------------------------------------------
# CREATE DIRECTORY STRUCTURE ARCHIVE
# Includes empty directories.
# ------------------------------------------------------------

Write-Host "`nCreating directory archive..." -ForegroundColor Cyan

$directoryZipName = "wp-content-directories.zip"
$directoryZipPath = Join-Path $Output $directoryZipName

$directoryZip = $null

try {
    $directoryZip = [System.IO.Compression.ZipFile]::Open(
        $directoryZipPath,
        [System.IO.Compression.ZipArchiveMode]::Create
    )

    foreach ($directory in $AllDirectories) {

        $relative = Get-RelativePath $directory.FullName
        $entryName = $relative.TrimEnd('/') + '/'

        $directoryZip.CreateEntry($entryName) | Out-Null
    }
}
finally {
    if ($null -ne $directoryZip) {
        $directoryZip.Dispose()
    }
}

$directoryInfo = Get-Item -LiteralPath $directoryZipPath

if ($directoryInfo.Length -gt $MaxZipBytes) {
    throw "Directory archive exceeds maximum ZIP size."
}

$ArchiveRecords.Add([PSCustomObject]@{
    Archive = $directoryZipName
    Type = "DirectoryStructure"
    SizeBytes = $directoryInfo.Length
    SHA256 = (Get-FileHash -LiteralPath $directoryZipPath -Algorithm SHA256).Hash
    FileCount = 0
    DirectoryCount = $AllDirectories.Count
})

foreach ($directory in $AllDirectories) {
    $DirectoryRecords.Add([PSCustomObject]@{
        RelativePath = Get-RelativePath $directory.FullName
        Status = "Archived"
    })
}

Write-Host (
    "Created directory archive: {0:N2} MB" -f
    ($directoryInfo.Length / 1MB)
) -ForegroundColor Green

# ------------------------------------------------------------
# CREATE FINAL FILE ARCHIVES
# ------------------------------------------------------------

Write-Host "`nCreating final ZIP archives..." -ForegroundColor Cyan

foreach ($group in $FinalGroups) {

    $script:ArchiveCounter++

    $archiveName = "wp-content-part-{0:D3}.zip" -f $script:ArchiveCounter
    $archivePath = Join-Path $Output $archiveName

    $zip = $null

    try {
        $zip = [System.IO.Compression.ZipFile]::Open(
            $archivePath,
            [System.IO.Compression.ZipArchiveMode]::Create
        )

        foreach ($file in $group) {

            $relative = Get-RelativePath $file.FullName

            [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile(
                $zip,
                $file.FullName,
                $relative,
                [System.IO.Compression.CompressionLevel]::Optimal
            ) | Out-Null
        }
    }
    finally {
        if ($null -ne $zip) {
            $zip.Dispose()
        }
    }

    $archiveInfo = Get-Item -LiteralPath $archivePath

    if ($archiveInfo.Length -gt $MaxZipBytes) {
        throw "Final archive exceeded size limit: $archiveName"
    }

    $archiveHash = (
        Get-FileHash -LiteralPath $archivePath -Algorithm SHA256
    ).Hash

    $ArchiveRecords.Add([PSCustomObject]@{
        Archive = $archiveName
        Type = "Files"
        SizeBytes = $archiveInfo.Length
        SHA256 = $archiveHash
        FileCount = $group.Count
        DirectoryCount = 0
    })

    foreach ($file in $group) {

        $FileRecords.Add([PSCustomObject]@{
            RelativePath = Get-RelativePath $file.FullName
            SizeBytes = $file.Length
            SHA256 = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash
            Archive = $archiveName
            Status = "Archived"
            Note = ""
        })
    }

    Write-Host (
        "Created {0} | {1:N2} MB | {2} files" -f
        $archiveName,
        ($archiveInfo.Length / 1MB),
        $group.Count
    ) -ForegroundColor Green
}

# ------------------------------------------------------------
# REMOVE TEMPORARY WORK DIRECTORY
# Only generated temporary files are removed.
# ------------------------------------------------------------

if (Test-Path -LiteralPath $WorkFolder) {
    Remove-Item -LiteralPath $WorkFolder -Recurse -Force
}

# ------------------------------------------------------------
# MANIFESTS
# ------------------------------------------------------------

Write-Host "`nGenerating manifests..." -ForegroundColor Cyan

$ArchivedFiles = @(
    $FileRecords | Where-Object Status -eq "Archived"
)

$SkippedFiles = @(
    $FileRecords | Where-Object Status -eq "Skipped"
)

$TotalZipBytes = [long]0

foreach ($archive in $ArchiveRecords) {
    $TotalZipBytes += $archive.SizeBytes
}

$manifest = [PSCustomObject]@{
    CreatedAt = (Get-Date).ToString("o")
    SourceFolder = $Source

    MaximumZipSizeBytes = $MaxZipBytes
    InitialGroupSizeBytes = $InitialGroupBytes

    TotalSourceFiles = $AllFiles.Count
    ArchivedFiles = $ArchivedFiles.Count
    SkippedFiles = $SkippedFiles.Count

    TotalSourceDirectories = $AllDirectories.Count
    ArchivedDirectories = $DirectoryRecords.Count

    TotalArchives = $ArchiveRecords.Count
    TotalArchiveBytes = $TotalZipBytes

    Archives = @($ArchiveRecords.ToArray())
    Directories = @($DirectoryRecords.ToArray())
    Files = @($FileRecords.ToArray())
}

$manifest |
    ConvertTo-Json -Depth 10 |
    Set-Content -LiteralPath (Join-Path $Output "manifest.json") -Encoding UTF8

$FileRecords |
    Export-Csv `
        -LiteralPath (Join-Path $Output "manifest-files.csv") `
        -NoTypeInformation -Encoding UTF8

$DirectoryRecords |
    Export-Csv `
        -LiteralPath (Join-Path $Output "manifest-directories.csv") `
        -NoTypeInformation -Encoding UTF8

$ArchiveRecords |
    Export-Csv `
        -LiteralPath (Join-Path $Output "manifest-archives.csv") `
        -NoTypeInformation -Encoding UTF8

# ------------------------------------------------------------
# FINAL REPORT
# ------------------------------------------------------------

Write-Host "`n========================================" -ForegroundColor Cyan
Write-Host "      SMART WORDPRESS BACKUP COMPLETED"
Write-Host "========================================" -ForegroundColor Cyan

Write-Host "Source files        : $($AllFiles.Count)"
Write-Host "Archived files      : $($ArchivedFiles.Count)" -ForegroundColor Green
Write-Host "Skipped files       : $($SkippedFiles.Count)" -ForegroundColor Yellow

Write-Host "Source directories  : $($AllDirectories.Count)"
Write-Host "Archived directories: $($DirectoryRecords.Count)" -ForegroundColor Green

Write-Host "Total ZIP archives  : $($ArchiveRecords.Count)"
Write-Host "Total ZIP size      : $([Math]::Round($TotalZipBytes / 1MB, 2)) MB"

Write-Host "`nOutput folder: $Output"

Write-Host "`nManifest files:"
Write-Host " - manifest.json"
Write-Host " - manifest-files.csv"
Write-Host " - manifest-directories.csv"
Write-Host " - manifest-archives.csv"

Write-Host "`nOriginal source files and directories were not modified." -ForegroundColor Green
