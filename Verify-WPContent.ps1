
# ============================================================
# WordPress Backup - Extract, Verify & Source Comparison
# ============================================================

$ErrorActionPreference = "Stop"

# ------------------------------------------------------------
# Helper functions
# ------------------------------------------------------------

function Get-RelativePath {
    param(
        [string]$Root,
        [string]$FullPath
    )

    $Root = [System.IO.Path]::GetFullPath($Root).TrimEnd('\', '/') +
            [System.IO.Path]::DirectorySeparatorChar

    $FullPath = [System.IO.Path]::GetFullPath($FullPath)

    return $FullPath.Substring($Root.Length).Replace('\', '/')
}

function Get-ObjectValue {
    param(
        $Object,
        [string[]]$Names
    )

    foreach ($Name in $Names) {
        $Property = $Object.PSObject.Properties[$Name]

        if ($null -ne $Property) {
            return $Property.Value
        }
    }

    return $null
}

function Normalize-RelativePath {
    param([string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) {
        return ""
    }

    return $Path.Replace('\', '/').TrimStart('/')
}

function Get-FileMap {
    param([string]$Root)

    $Map = @{}

    $Files = Get-ChildItem -LiteralPath $Root -File -Recurse -Force

    foreach ($File in $Files) {
        $Relative = Get-RelativePath -Root $Root -FullPath $File.FullName

        $Map[$Relative] = [PSCustomObject]@{
            Path   = $Relative
            Full   = $File.FullName
            Size   = $File.Length
            SHA256 = (Get-FileHash -LiteralPath $File.FullName -Algorithm SHA256).Hash
        }
    }

    return $Map
}

function Get-DirectoryMap {
    param([string]$Root)

    $Map = @{}

    $Directories = Get-ChildItem -LiteralPath $Root -Directory -Recurse -Force

    foreach ($Directory in $Directories) {
        $Relative = Get-RelativePath -Root $Root -FullPath $Directory.FullName
        $Map[$Relative] = $Directory.FullName
    }

    return $Map
}

# ------------------------------------------------------------
# Ask for paths
# ------------------------------------------------------------

Clear-Host

Write-Host "==================================================" -ForegroundColor Cyan
Write-Host "       WORDPRESS BACKUP VERIFICATION SYSTEM" -ForegroundColor Cyan
Write-Host "==================================================" -ForegroundColor Cyan

Write-Host ""

$ZipPath = Read-Host "ZIP Path (folder containing ZIP files and manifest.json)"
$UnZipPath = Read-Host "UnZip Path (extraction destination)"
$SourcePath = Read-Host "Source Path (original wp-content folder)"

$ZipPath = $ZipPath.Trim('"').Trim()
$UnZipPath = $UnZipPath.Trim('"').Trim()
$SourcePath = $SourcePath.Trim('"').Trim()

foreach ($Path in @($ZipPath, $SourcePath)) {
    if (!(Test-Path -LiteralPath $Path -PathType Container)) {
        throw "Folder not found: $Path"
    }
}

if ([string]::IsNullOrWhiteSpace($UnZipPath)) {
    throw "UnZip Path cannot be empty."
}

$ZipPath = (Resolve-Path -LiteralPath $ZipPath).Path
$SourcePath = (Resolve-Path -LiteralPath $SourcePath).Path
$UnZipPath = [System.IO.Path]::GetFullPath($UnZipPath)

if ($SourcePath.TrimEnd('\') -ieq $UnZipPath.TrimEnd('\')) {
    throw "Source Path and UnZip Path must be different."
}

if ($ZipPath.TrimEnd('\') -ieq $UnZipPath.TrimEnd('\')) {
    throw "ZIP Path and UnZip Path must be different."
}

$ManifestPath = Join-Path $ZipPath "manifest.json"

if (!(Test-Path -LiteralPath $ManifestPath -PathType Leaf)) {
    throw "manifest.json not found in ZIP Path."
}

if (!(Test-Path -LiteralPath $UnZipPath)) {
    New-Item -ItemType Directory -Path $UnZipPath -Force | Out-Null
}

$UnZipPath = (Resolve-Path -LiteralPath $UnZipPath).Path

# Prevent extraction into source or ZIP folder
if (
    $UnZipPath.TrimEnd('\') -ieq $SourcePath.TrimEnd('\') -or
    $UnZipPath.StartsWith($SourcePath.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase) -or
    $SourcePath.StartsWith($UnZipPath.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)
) {
    throw "Source Path and UnZip Path must not contain one another."
}

if (
    $UnZipPath.TrimEnd('\') -ieq $ZipPath.TrimEnd('\') -or
    $UnZipPath.StartsWith($ZipPath.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase) -or
    $ZipPath.StartsWith($UnZipPath.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)
) {
    throw "ZIP Path and UnZip Path must not contain one another."
}

$TimeStamp = Get-Date -Format "yyyyMMdd-HHmmss"
$ReportFolder = Join-Path $ZipPath "verification-report-$TimeStamp"

New-Item -ItemType Directory -Path $ReportFolder -Force | Out-Null

Write-Host "`nAll paths accepted." -ForegroundColor Green

# ------------------------------------------------------------
# Load manifest
# ------------------------------------------------------------

Write-Host "`nLoading source manifest..." -ForegroundColor Cyan

$ManifestData = Get-Content -LiteralPath $ManifestPath -Raw |
    ConvertFrom-Json

$ManifestFiles = @($ManifestData.Files)
$ManifestDirectories = @($ManifestData.Directories)

$ExpectedFiles = @(
    $ManifestFiles | Where-Object {
        $_.Status -eq "Archived"
    }
)

$SkippedFiles = @(
    $ManifestFiles | Where-Object {
        $_.Status -ne "Archived"
    }
)

Write-Host "Manifest files       : $($ManifestFiles.Count)"
Write-Host "Expected files       : $($ExpectedFiles.Count)"
Write-Host "Expected directories : $($ManifestDirectories.Count)"
Write-Host "Skipped files        : $($SkippedFiles.Count)"

# ------------------------------------------------------------
# Locate ZIP archives
# ------------------------------------------------------------

Write-Host "`nLocating archives..." -ForegroundColor Cyan

$DirectoryArchive = Join-Path $ZipPath "wp-content-directories.zip"

if (!(Test-Path -LiteralPath $DirectoryArchive)) {
    throw "Directory archive not found."
}

$FileArchives = @(
    Get-ChildItem -LiteralPath $ZipPath -Filter "wp-content-part-*.zip" |
    Sort-Object Name
)

if ($FileArchives.Count -eq 0) {
    throw "No wp-content-part ZIP archives found."
}

$AllArchives = @(
    Get-Item -LiteralPath $DirectoryArchive
) + $FileArchives

# ------------------------------------------------------------
# Check archive integrity
# ------------------------------------------------------------

Write-Host "`nChecking ZIP archives..." -ForegroundColor Cyan

Add-Type -AssemblyName System.IO.Compression.FileSystem

$ArchiveResults = @()

foreach ($Archive in $AllArchives) {
    try {
        $Zip = [System.IO.Compression.ZipFile]::OpenRead($Archive.FullName)
        $Zip.Dispose()

        $ArchiveResults += [PSCustomObject]@{
            Archive = $Archive.Name
            Status  = "PASS"
            SizeMB  = [math]::Round($Archive.Length / 1MB, 2)
            Message = "ZIP structure readable"
        }

        Write-Host "[PASS] $($Archive.Name)" -ForegroundColor Green
    }
    catch {
        $ArchiveResults += [PSCustomObject]@{
            Archive = $Archive.Name
            Status  = "FAIL"
            SizeMB  = [math]::Round($Archive.Length / 1MB, 2)
            Message = $_.Exception.Message
        }

        throw "Damaged ZIP archive: $($Archive.Name)"
    }
}

# ------------------------------------------------------------
# Extract archives
# ------------------------------------------------------------

Write-Host "`nExtracting directory structure..." -ForegroundColor Cyan

Expand-Archive `
    -LiteralPath $DirectoryArchive `
    -DestinationPath $UnZipPath `
    -Force

Write-Host "[OK] Directory structure extracted." -ForegroundColor Green

Write-Host "`nExtracting file archives..." -ForegroundColor Cyan

$Counter = 0

foreach ($Archive in $FileArchives) {
    $Counter++

    Write-Progress `
        -Activity "Extracting WordPress files" `
        -Status "$($Archive.Name) ($Counter/$($FileArchives.Count))" `
        -PercentComplete (($Counter / $FileArchives.Count) * 100)

    Expand-Archive `
        -LiteralPath $Archive.FullName `
        -DestinationPath $UnZipPath `
        -Force

    Write-Host "[OK] $($Archive.Name)" -ForegroundColor Green
}

Write-Progress -Activity "Extracting WordPress files" -Completed

Write-Host "`nExtraction completed." -ForegroundColor Green

# ------------------------------------------------------------
# Manifest verification
# ------------------------------------------------------------

Write-Host "`nBuilding extracted file index..." -ForegroundColor Cyan

$ExtractedFiles = Get-FileMap -Root $UnZipPath
$ExtractedDirectories = Get-DirectoryMap -Root $UnZipPath

Write-Host "`nVerifying extracted files against manifest..." -ForegroundColor Cyan

$ManifestFileReport = @()

foreach ($Expected in $ExpectedFiles) {

    $Relative = Normalize-RelativePath (
        Get-ObjectValue $Expected @("RelativePath", "Path", "FilePath")
    )

    $ExpectedHash = Get-ObjectValue $Expected @("SHA256", "Sha256", "Hash")
    $ExpectedSize = Get-ObjectValue $Expected @("SizeBytes", "Size", "Length")

    $Actual = $ExtractedFiles[$Relative]

    if ($null -eq $Actual) {
        $Status = "MISSING"
        $ActualHash = ""
        $ActualSize = ""
    }
    elseif (
        $null -ne $ExpectedHash -and
        $Actual.SHA256 -ne $ExpectedHash
    ) {
        $Status = "HASH_MISMATCH"
        $ActualHash = $Actual.SHA256
        $ActualSize = $Actual.Size
    }
    elseif (
        $null -ne $ExpectedSize -and
        [long]$Actual.Size -ne [long]$ExpectedSize
    ) {
        $Status = "SIZE_MISMATCH"
        $ActualHash = $Actual.SHA256
        $ActualSize = $Actual.Size
    }
    else {
        $Status = "PASS"
        $ActualHash = $Actual.SHA256
        $ActualSize = $Actual.Size
    }

    $ManifestFileReport += [PSCustomObject]@{
        Path         = $Relative
        Status       = $Status
        ExpectedSize = $ExpectedSize
        ActualSize   = $ActualSize
        ExpectedHash = $ExpectedHash
        ActualHash   = $ActualHash
    }
}

$ExpectedManifestPaths = @{}

foreach ($Expected in $ExpectedFiles) {
    $Relative = Normalize-RelativePath (
        Get-ObjectValue $Expected @("RelativePath", "Path", "FilePath")
    )

    $ExpectedManifestPaths[$Relative] = $true
}

$ExtraExtractedFiles = @(
    foreach ($Path in $ExtractedFiles.Keys) {
        if (!$ExpectedManifestPaths.ContainsKey($Path)) {
            [PSCustomObject]@{
                Path = $Path
                Status = "EXTRA"
            }
        }
    }
)

# ------------------------------------------------------------
# Compare directories against manifest
# ------------------------------------------------------------

$ManifestDirectoryReport = @()
$ExpectedManifestDirectories = @{}

foreach ($Directory in $ManifestDirectories) {

    if ($Directory -is [string]) {
        $Relative = Normalize-RelativePath $Directory
    }
    else {
        $Relative = Normalize-RelativePath (
            Get-ObjectValue $Directory @("RelativePath", "Path", "DirectoryPath")
        )
    }

    if ([string]::IsNullOrWhiteSpace($Relative)) {
        continue
    }

    $ExpectedManifestDirectories[$Relative] = $true

    if ($ExtractedDirectories.ContainsKey($Relative)) {
        $Status = "PASS"
    }
    else {
        $Status = "MISSING"
    }

    $ManifestDirectoryReport += [PSCustomObject]@{
        Path = $Relative
        Status = $Status
    }
}

$ExtraManifestDirectories = @(
    foreach ($Path in $ExtractedDirectories.Keys) {
        if (!$ExpectedManifestDirectories.ContainsKey($Path)) {
            [PSCustomObject]@{
                Path = $Path
                Status = "EXTRA"
            }
        }
    }
)

# ------------------------------------------------------------
# Direct comparison: Source vs UnZip
# ------------------------------------------------------------

Write-Host "`nComparing original source with extracted destination..." -ForegroundColor Cyan

Write-Host "Indexing original source files..."
$SourceFiles = Get-FileMap -Root $SourcePath

Write-Host "Indexing extracted destination files..."
$DestinationFiles = $ExtractedFiles

Write-Host "Indexing original source directories..."
$SourceDirectories = Get-DirectoryMap -Root $SourcePath

Write-Host "Indexing extracted directories..."
$DestinationDirectories = $ExtractedDirectories

# Intentional skips from manifest
$SkippedPaths = @{}

foreach ($Skipped in $SkippedFiles) {
    $Relative = Normalize-RelativePath (
        Get-ObjectValue $Skipped @("RelativePath", "Path", "FilePath")
    )

    if ($Relative) {
        $SkippedPaths[$Relative] = $true
    }
}

$SourceFileReport = @()

foreach ($Path in $SourceFiles.Keys) {

    $SourceFile = $SourceFiles[$Path]
    $DestinationFile = $DestinationFiles[$Path]

    if ($null -eq $DestinationFile) {

        if ($SkippedPaths.ContainsKey($Path)) {
            $Status = "INTENTIONALLY_SKIPPED"
        }
        else {
            $Status = "MISSING"
        }

        $DestinationHash = ""
        $DestinationSize = ""
    }
    elseif ($SourceFile.SHA256 -ne $DestinationFile.SHA256) {
        $Status = "HASH_MISMATCH"
        $DestinationHash = $DestinationFile.SHA256
        $DestinationSize = $DestinationFile.Size
    }
    else {
        $Status = "PASS"
        $DestinationHash = $DestinationFile.SHA256
        $DestinationSize = $DestinationFile.Size
    }

    $SourceFileReport += [PSCustomObject]@{
        Path              = $Path
        Status            = $Status
        SourceSize        = $SourceFile.Size
        DestinationSize   = $DestinationSize
        SourceSHA256      = $SourceFile.SHA256
        DestinationSHA256 = $DestinationHash
    }
}

$SourcePathMap = @{}

foreach ($Path in $SourceFiles.Keys) {
    $SourcePathMap[$Path] = $true
}

$ExtraSourceComparisonFiles = @(
    foreach ($Path in $DestinationFiles.Keys) {
        if (!$SourcePathMap.ContainsKey($Path)) {
            [PSCustomObject]@{
                Path = $Path
                Status = "EXTRA_IN_DESTINATION"
            }
        }
    }
)

# ------------------------------------------------------------
# Direct directory comparison
# ------------------------------------------------------------

$SourceDirectoryReport = @()

foreach ($Path in $SourceDirectories.Keys) {

    if ($DestinationDirectories.ContainsKey($Path)) {
        $Status = "PASS"
    }
    else {
        $Status = "MISSING"
    }

    $SourceDirectoryReport += [PSCustomObject]@{
        Path = $Path
        Status = $Status
    }
}

$SourceDirectoryMap = @{}

foreach ($Path in $SourceDirectories.Keys) {
    $SourceDirectoryMap[$Path] = $true
}

$ExtraSourceDirectories = @(
    foreach ($Path in $DestinationDirectories.Keys) {
        if (!$SourceDirectoryMap.ContainsKey($Path)) {
            [PSCustomObject]@{
                Path = $Path
                Status = "EXTRA_IN_DESTINATION"
            }
        }
    }
)

# ------------------------------------------------------------
# Export reports
# ------------------------------------------------------------

Write-Host "`nExporting reports..." -ForegroundColor Cyan

$ArchiveResults |
    Export-Csv (Join-Path $ReportFolder "archive-integrity.csv") -NoTypeInformation -Encoding UTF8

$ManifestFileReport |
    Export-Csv (Join-Path $ReportFolder "manifest-file-verification.csv") -NoTypeInformation -Encoding UTF8

$ExtraExtractedFiles |
    Export-Csv (Join-Path $ReportFolder "manifest-extra-files.csv") -NoTypeInformation -Encoding UTF8

$ManifestDirectoryReport |
    Export-Csv (Join-Path $ReportFolder "manifest-directory-verification.csv") -NoTypeInformation -Encoding UTF8

$ExtraManifestDirectories |
    Export-Csv (Join-Path $ReportFolder "manifest-extra-directories.csv") -NoTypeInformation -Encoding UTF8

$SourceFileReport |
    Export-Csv (Join-Path $ReportFolder "source-file-comparison.csv") -NoTypeInformation -Encoding UTF8

$ExtraSourceComparisonFiles |
    Export-Csv (Join-Path $ReportFolder "source-extra-files.csv") -NoTypeInformation -Encoding UTF8

$SourceDirectoryReport |
    Export-Csv (Join-Path $ReportFolder "source-directory-comparison.csv") -NoTypeInformation -Encoding UTF8

$ExtraSourceDirectories |
    Export-Csv (Join-Path $ReportFolder "source-extra-directories.csv") -NoTypeInformation -Encoding UTF8

# ------------------------------------------------------------
# Calculate summary
# ------------------------------------------------------------

$ManifestPass = @($ManifestFileReport | Where-Object Status -eq "PASS").Count
$ManifestMissing = @($ManifestFileReport | Where-Object Status -eq "MISSING").Count
$ManifestChanged = @($ManifestFileReport | Where-Object {
    $_.Status -in @("HASH_MISMATCH", "SIZE_MISMATCH")
}).Count

$ManifestDirPass = @($ManifestDirectoryReport | Where-Object Status -eq "PASS").Count
$ManifestDirMissing = @($ManifestDirectoryReport | Where-Object Status -eq "MISSING").Count

$SourcePass = @($SourceFileReport | Where-Object Status -eq "PASS").Count
$SourceMissing = @($SourceFileReport | Where-Object Status -eq "MISSING").Count
$SourceSkipped = @($SourceFileReport | Where-Object Status -eq "INTENTIONALLY_SKIPPED").Count
$SourceChanged = @($SourceFileReport | Where-Object Status -eq "HASH_MISMATCH").Count

$SourceDirPass = @($SourceDirectoryReport | Where-Object Status -eq "PASS").Count
$SourceDirMissing = @($SourceDirectoryReport | Where-Object Status -eq "MISSING").Count

$ManifestPassOverall = (
    $ManifestMissing -eq 0 -and
    $ManifestChanged -eq 0 -and
    $ExtraExtractedFiles.Count -eq 0 -and
    $ManifestDirMissing -eq 0 -and
    $ExtraManifestDirectories.Count -eq 0
)

$SourcePassOverall = (
    $SourceMissing -eq 0 -and
    $SourceChanged -eq 0 -and
    $ExtraSourceComparisonFiles.Count -eq 0 -and
    $SourceDirMissing -eq 0 -and
    $ExtraSourceDirectories.Count -eq 0
)

$OverallStatus = if ($ManifestPassOverall -and $SourcePassOverall) {
    "PASS"
}
else {
    "FAIL"
}

$Summary = [PSCustomObject]@{
    Timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    OverallStatus = $OverallStatus

    Paths = [PSCustomObject]@{
        ZipPath = $ZipPath
        UnZipPath = $UnZipPath
        SourcePath = $SourcePath
    }

    Archives = [PSCustomObject]@{
        Total = $AllArchives.Count
        Passed = @($ArchiveResults | Where-Object Status -eq "PASS").Count
        Failed = @($ArchiveResults | Where-Object Status -eq "FAIL").Count
    }

    ManifestVerification = [PSCustomObject]@{
        ExpectedFiles = $ExpectedFiles.Count
        PassedFiles = $ManifestPass
        MissingFiles = $ManifestMissing
        ChangedFiles = $ManifestChanged
        ExtraFiles = $ExtraExtractedFiles.Count
        ExpectedDirectories = $ManifestDirectories.Count
        PassedDirectories = $ManifestDirPass
        MissingDirectories = $ManifestDirMissing
        ExtraDirectories = $ExtraManifestDirectories.Count
    }

    SourceComparison = [PSCustomObject]@{
        SourceFiles = $SourceFiles.Count
        DestinationFiles = $DestinationFiles.Count
        PassedFiles = $SourcePass
        MissingFiles = $SourceMissing
        IntentionallySkippedFiles = $SourceSkipped
        ChangedFiles = $SourceChanged
        ExtraFiles = $ExtraSourceComparisonFiles.Count
        SourceDirectories = $SourceDirectories.Count
        DestinationDirectories = $DestinationDirectories.Count
        PassedDirectories = $SourceDirPass
        MissingDirectories = $SourceDirMissing
        ExtraDirectories = $ExtraSourceDirectories.Count
    }

    SkippedFiles = $SkippedFiles
}

$Summary |
    ConvertTo-Json -Depth 8 |
    Set-Content -LiteralPath (Join-Path $ReportFolder "verification-summary.json") -Encoding UTF8

# ------------------------------------------------------------
# Final report
# ------------------------------------------------------------

Write-Host "`n"
Write-Host "==================================================" -ForegroundColor Cyan
Write-Host "          VERIFICATION COMPLETED" -ForegroundColor Cyan
Write-Host "==================================================" -ForegroundColor Cyan

Write-Host "`nMANIFEST VERIFICATION" -ForegroundColor Yellow
Write-Host "Expected files       : $($ExpectedFiles.Count)"
Write-Host "PASS                 : $ManifestPass"
Write-Host "Missing              : $ManifestMissing"
Write-Host "Changed              : $ManifestChanged"
Write-Host "Extra                : $($ExtraExtractedFiles.Count)"
Write-Host "Expected directories : $($ManifestDirectories.Count)"
Write-Host "Directory PASS       : $ManifestDirPass"
Write-Host "Missing directories  : $ManifestDirMissing"
Write-Host "Extra directories    : $($ExtraManifestDirectories.Count)"

Write-Host "`nSOURCE COMPARISON" -ForegroundColor Yellow
Write-Host "Source files         : $($SourceFiles.Count)"
Write-Host "Destination files    : $($DestinationFiles.Count)"
Write-Host "PASS                 : $SourcePass"
Write-Host "Missing              : $SourceMissing"
Write-Host "Intentionally skipped: $SourceSkipped"
Write-Host "Changed              : $SourceChanged"
Write-Host "Extra                : $($ExtraSourceComparisonFiles.Count)"
Write-Host "Source directories   : $($SourceDirectories.Count)"
Write-Host "Destination dirs     : $($DestinationDirectories.Count)"
Write-Host "Directory PASS       : $SourceDirPass"
Write-Host "Missing directories  : $SourceDirMissing"
Write-Host "Extra directories    : $($ExtraSourceDirectories.Count)"

Write-Host "`nOVERALL STATUS: $OverallStatus" -ForegroundColor $(
    if ($OverallStatus -eq "PASS") { "Green" } else { "Red" }
)

Write-Host "`nReport folder:"
Write-Host $ReportFolder -ForegroundColor Cyan

if ($OverallStatus -eq "PASS") {
    Write-Host "`nALL CHECKS PASSED!" -ForegroundColor Green
}
else {
    Write-Host "`nCHECK THE CSV REPORTS FOR DETAILS." -ForegroundColor Red
}

Write-Host "`nOriginal source files were not modified." -ForegroundColor Green
