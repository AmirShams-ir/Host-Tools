# Verify-SQL-ZIP-Parts.ps1
# Verifies numbered SQL ZIP archives, extracts them, and compares the
# reconstructed SQL byte-for-byte with the original source dump.

$ErrorActionPreference = "Stop"

function Get-Sha256 {
    param([Parameter(Mandatory)][string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Test-FolderEmpty {
    param([string]$Path)
    return -not (Get-ChildItem -LiteralPath $Path -Force | Select-Object -First 1)
}

function Test-StreamsEqual {
    param(
        [Parameter(Mandatory)][string[]]$Paths,
        [Parameter(Mandatory)][string]$OriginalPath
    )

    $bufferSize = 1MB
    $original = [System.IO.File]::Open(
        $OriginalPath,
        [System.IO.FileMode]::Open,
        [System.IO.FileAccess]::Read,
        [System.IO.FileShare]::Read
    )
    $parts = @()
    try {
        foreach ($path in $Paths) {
            $parts += [System.IO.File]::Open(
                $path,
                [System.IO.FileMode]::Open,
                [System.IO.FileAccess]::Read,
                [System.IO.FileShare]::Read
            )
        }

        $a = New-Object byte[] $bufferSize
        $b = New-Object byte[] $bufferSize
        $partIndex = 0
        $partBytesRead = 0L
        $totalCompared = 0L

        while ($true) {
            $readA = $original.Read($a, 0, $a.Length)
            if ($readA -eq 0) {
                # Original ended: ensure every part is also exhausted.
                while ($partIndex -lt $parts.Count) {
                    if ($partBytesRead -lt $parts[$partIndex].Length) {
                        return [PSCustomObject]@{ Equal = $false; BytesCompared = $totalCompared; Reason = "Reconstructed SQL contains extra bytes." }
                    }
                    $partIndex++
                    $partBytesRead = 0L
                }
                return [PSCustomObject]@{ Equal = $true; BytesCompared = $totalCompared; Reason = "Exact byte-for-byte match." }
            }

            $offset = 0
            while ($offset -lt $readA) {
                while ($partIndex -lt $parts.Count -and $partBytesRead -ge $parts[$partIndex].Length) {
                    $partIndex++
                    $partBytesRead = 0L
                }

                if ($partIndex -ge $parts.Count) {
                    return [PSCustomObject]@{ Equal = $false; BytesCompared = $totalCompared; Reason = "Reconstructed SQL ended before the original." }
                }

                $remainingInPart = $parts[$partIndex].Length - $partBytesRead
                $take = [int][Math]::Min([long]($readA - $offset), $remainingInPart)
                if ($take -le 0) {
                    $partIndex++
                    $partBytesRead = 0L
                    continue
                }

                $readB = $parts[$partIndex].Read($b, 0, $take)
                if ($readB -ne $take) {
                    return [PSCustomObject]@{ Equal = $false; BytesCompared = $totalCompared; Reason = "Unexpected end while reading an extracted part." }
                }

                for ($i = 0; $i -lt $take; $i++) {
                    if ($a[$offset + $i] -ne $b[$i]) {
                        return [PSCustomObject]@{ Equal = $false; BytesCompared = ($totalCompared + $i); Reason = "Byte mismatch found." }
                    }
                }

                $offset += $take
                $partBytesRead += $take
                $totalCompared += $take
            }
        }
    }
    finally {
        if ($original) { $original.Dispose() }
        foreach ($stream in $parts) {
            if ($stream) { $stream.Dispose() }
        }
    }
}

Clear-Host
Write-Host "==================================================" -ForegroundColor Cyan
Write-Host "          SQL ZIP BACKUP VERIFICATION" -ForegroundColor Cyan
Write-Host "==================================================" -ForegroundColor Cyan
Write-Host ""

$ZipPath = (Read-Host "ZIP Path (folder containing numbered SQL ZIP files)").Trim().Trim('"')
$UnZipPath = (Read-Host "UnZip Path (empty extraction destination folder)").Trim().Trim('"')
$SourcePath = (Read-Host "Source Path (original .sql dump file)").Trim().Trim('"')

if ([string]::IsNullOrWhiteSpace($ZipPath) -or
    -not (Test-Path -LiteralPath $ZipPath -PathType Container)) {
    throw "ZIP Path is invalid or does not exist."
}
if ([string]::IsNullOrWhiteSpace($SourcePath) -or
    -not (Test-Path -LiteralPath $SourcePath -PathType Leaf)) {
    throw "Source SQL file was not found."
}
if ([System.IO.Path]::GetExtension($SourcePath) -ine ".sql") {
    throw "Source Path must point to an original .sql file."
}
if ([string]::IsNullOrWhiteSpace($UnZipPath)) {
    throw "UnZip Path cannot be empty."
}

$ZipPath = (Resolve-Path -LiteralPath $ZipPath).Path
$SourcePath = (Resolve-Path -LiteralPath $SourcePath).Path
$UnZipPath = [System.IO.Path]::GetFullPath($UnZipPath)

if (-not (Test-Path -LiteralPath $UnZipPath)) {
    New-Item -ItemType Directory -Path $UnZipPath -Force | Out-Null
}
$UnZipPath = (Resolve-Path -LiteralPath $UnZipPath).Path

function Normalize-Dir([string]$p) {
    return $p.TrimEnd([char[]]@('\','/'))
}
$z = Normalize-Dir $ZipPath
$u = Normalize-Dir $UnZipPath
$s = $SourcePath

if ($z -ieq $u -or $u.StartsWith($z + [System.IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) -or
    $z.StartsWith($u + [System.IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
    throw "ZIP Path and UnZip Path must be separate folders."
}
if ($s.StartsWith($u + [System.IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) -or
    $u.StartsWith($s + [System.IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) -or
    $s.StartsWith($z + [System.IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
    throw "The source SQL file must not be inside the ZIP or extraction folder."
}
if (-not (Test-FolderEmpty -Path $UnZipPath)) {
    throw "UnZip Path is not empty. Please choose an empty folder to avoid mixing old files with this verification."
}

$archives = @(Get-ChildItem -LiteralPath $ZipPath -File -Filter "*.zip" | Where-Object {
    $_.BaseName -match '^\d+$'
} | Sort-Object { [int]$_.BaseName })

if ($archives.Count -eq 0) {
    throw "No numbered ZIP files such as 1.zip, 2.zip, 3.zip were found."
}

# Require a complete, sequential set: 1.zip ... N.zip.
for ($i = 0; $i -lt $archives.Count; $i++) {
    $expectedName = "$($i + 1).zip"
    if ($archives[$i].Name -ine $expectedName) {
        throw "Missing or incorrectly named archive. Expected $expectedName but found $($archives[$i].Name)."
    }
}

$stamp = Get-Date -Format "yyyyMMdd-HHmmss"
$reportFolder = Join-Path $ZipPath "sql-verification-report-$stamp"
New-Item -ItemType Directory -Path $reportFolder -Force | Out-Null

Add-Type -AssemblyName System.IO.Compression.FileSystem

$archiveReport = @()
$extractedSqlPaths = @()

Write-Host "`nChecking and extracting ZIP archives..." -ForegroundColor Cyan

for ($i = 0; $i -lt $archives.Count; $i++) {
    $archive = $archives[$i]
    $partNumber = $i + 1
    $expectedEntry = "$partNumber.sql"
    $status = "PASS"
    $message = "ZIP readable; expected SQL entry found."

    try {
        $zip = [System.IO.Compression.ZipFile]::OpenRead($archive.FullName)
        try {
            $entries = @($zip.Entries | Where-Object { -not [string]::IsNullOrWhiteSpace($_.Name) })
            if ($entries.Count -ne 1) {
                throw "Archive must contain exactly one file; found $($entries.Count)."
            }
            if ($entries[0].FullName -ine $expectedEntry) {
                throw "Expected entry '$expectedEntry' but found '$($entries[0].FullName)'."
            }
            if ($entries[0].Length -le 0) {
                throw "SQL entry is empty."
            }
            $uncompressedLength = [long]$entries[0].Length
        }
        finally {
            $zip.Dispose()
        }

        Expand-Archive -LiteralPath $archive.FullName -DestinationPath $UnZipPath -ErrorAction Stop
        $sqlPath = Join-Path $UnZipPath $expectedEntry
        if (-not (Test-Path -LiteralPath $sqlPath -PathType Leaf)) {
            throw "Extraction did not produce $expectedEntry."
        }
        if ((Get-Item -LiteralPath $sqlPath).Length -ne $uncompressedLength) {
            throw "Extracted SQL size differs from the ZIP entry size."
        }

        $extractedSqlPaths += $sqlPath
        Write-Host "[PASS] $($archive.Name) -> $expectedEntry" -ForegroundColor Green

        $archiveReport += [PSCustomObject]@{
            Archive = $archive.Name
            SQLFile = $expectedEntry
            ZipSizeBytes = $archive.Length
            SQLSizeBytes = $uncompressedLength
            SHA256 = Get-Sha256 -Path $sqlPath
            Status = "PASS"
            Message = $message
        }
    }
    catch {
        $status = "FAIL"
        $message = $_.Exception.Message
        $archiveReport += [PSCustomObject]@{
            Archive = $archive.Name
            SQLFile = $expectedEntry
            ZipSizeBytes = $archive.Length
            SQLSizeBytes = $null
            SHA256 = ""
            Status = "FAIL"
            Message = $message
        }
        throw "Verification stopped at $($archive.Name): $message"
    }

    Write-Progress -Activity "Verifying SQL ZIP archives" -Status "$($partNumber)/$($archives.Count)" -PercentComplete (($partNumber / $archives.Count) * 100)
}
Write-Progress -Activity "Verifying SQL ZIP archives" -Completed

Write-Host "`nComparing reconstructed SQL with original source..." -ForegroundColor Cyan
$comparison = Test-StreamsEqual -Paths $extractedSqlPaths -OriginalPath $SourcePath
$sourceHash = Get-Sha256 -Path $SourcePath

$reconstructedHash = ""
if ($comparison.Equal) {
    # Hash the reconstructed stream without creating a second full-size SQL file.
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $buffer = New-Object byte[] (1MB)
    try {
        foreach ($partPath in $extractedSqlPaths) {
            $fs = [System.IO.File]::OpenRead($partPath)
            try {
                while (($n = $fs.Read($buffer, 0, $buffer.Length)) -gt 0) {
                    [void]$sha.TransformBlock($buffer, 0, $n, $buffer, 0)
                }
            }
            finally { $fs.Dispose() }
        }
        [void]$sha.TransformFinalBlock((New-Object byte[] 0), 0, 0)
        $reconstructedHash = ([BitConverter]::ToString($sha.Hash)).Replace("-", "").ToLowerInvariant()
    }
    finally { $sha.Dispose() }
}

$sourceSize = (Get-Item -LiteralPath $SourcePath).Length
$reconstructedSize = ($extractedSqlPaths | ForEach-Object { (Get-Item -LiteralPath $_).Length } | Measure-Object -Sum).Sum
$overall = if ($comparison.Equal -and $sourceHash -eq $reconstructedHash) { "PASS" } else { "FAIL" }

$archiveReport | Export-Csv -LiteralPath (Join-Path $reportFolder "archive-verification.csv") -NoTypeInformation -Encoding UTF8

$partReport = @()
for ($i = 0; $i -lt $extractedSqlPaths.Count; $i++) {
    $p = Get-Item -LiteralPath $extractedSqlPaths[$i]
    $partReport += [PSCustomObject]@{
        Part = $i + 1
        File = $p.Name
        SizeBytes = $p.Length
        SHA256 = Get-Sha256 -Path $p.FullName
    }
}
$partReport | Export-Csv -LiteralPath (Join-Path $reportFolder "sql-parts.csv") -NoTypeInformation -Encoding UTF8

$summary = [PSCustomObject]@{
    Timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    OverallStatus = $overall
    ZIPPath = $ZipPath
    UnZipPath = $UnZipPath
    SourcePath = $SourcePath
    ArchiveCount = $archives.Count
    ArchivesPassed = @($archiveReport | Where-Object Status -eq "PASS").Count
    ArchivesFailed = @($archiveReport | Where-Object Status -eq "FAIL").Count
    OriginalSizeBytes = $sourceSize
    ReconstructedSizeBytes = [long]$reconstructedSize
    OriginalSHA256 = $sourceHash
    ReconstructedSHA256 = $reconstructedHash
    BytesCompared = $comparison.BytesCompared
    ComparisonReason = $comparison.Reason
    ExactByteForByteMatch = [bool]$comparison.Equal
}
$summary | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $reportFolder "verification-summary.json") -Encoding UTF8

Write-Host "`n==================================================" -ForegroundColor Cyan
Write-Host "             VERIFICATION COMPLETED" -ForegroundColor Cyan
Write-Host "==================================================" -ForegroundColor Cyan
Write-Host "ZIP archives         : $($archives.Count)"
Write-Host "ZIP archives passed  : $(@($archiveReport | Where-Object Status -eq 'PASS').Count)"
Write-Host "Original SQL size    : $sourceSize bytes"
Write-Host "Reconstructed size   : $reconstructedSize bytes"
Write-Host "Original SHA256      : $sourceHash"
Write-Host "Reconstructed SHA256 : $reconstructedHash"
Write-Host "Byte comparison      : $($comparison.Reason)"
Write-Host ""
Write-Host "OVERALL STATUS: $overall" -ForegroundColor $(if ($overall -eq "PASS") { "Green" } else { "Red" })
Write-Host "Report folder: $reportFolder" -ForegroundColor Cyan
if ($overall -eq "PASS") {
    Write-Host "`nALL SQL PARTS WERE EXTRACTED AND MATCH THE ORIGINAL FILE EXACTLY." -ForegroundColor Green
} else {
    Write-Host "`nVERIFICATION FAILED. Review the report files." -ForegroundColor Red
}
Write-Host "`nOriginal SQL and ZIP archives were not modified." -ForegroundColor Green
