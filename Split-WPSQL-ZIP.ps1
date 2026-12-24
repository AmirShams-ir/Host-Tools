# ============================================================
# MySQL SQL Dump Splitter - UNCOMPRESSED diagnostic version
# Splits at SQL statement boundaries; does NOT compress.
# Prompts for Source Path and Output Path.
# ============================================================

$ErrorActionPreference = "Stop"

# Use a conservative raw chunk size to keep compressed ZIPs below the 9 MB ceiling.
$MaxPartBytes = 16MB
$MaxZipBytes = 9MB

Clear-Host
Write-Host "==================================================" -ForegroundColor Cyan
Write-Host "       MYSQL SQL DUMP SPLITTER (ZIP COMPRESSION)" -ForegroundColor Cyan
Write-Host "==================================================" -ForegroundColor Cyan
Write-Host ""

$SourcePath = (Read-Host "Source Path (original .sql file)").Trim().Trim('"')
$OutputPath = (Read-Host "ZIP Path (output folder for numbered .zip archives)").Trim().Trim('"')

if (!(Test-Path -LiteralPath $SourcePath -PathType Leaf)) {
    throw "SQL source file not found: $SourcePath"
}

$SourcePath = (Resolve-Path -LiteralPath $SourcePath).Path
if ([IO.Path]::GetExtension($SourcePath) -ine ".sql") {
    throw "Source file must have a .sql extension."
}

$OutputPath = [IO.Path]::GetFullPath($OutputPath)

if (Test-Path -LiteralPath $OutputPath) {

    # Reuse an existing output folder only when it is completely empty.
    $ExistingItems = @(
        Get-ChildItem -LiteralPath $OutputPath -Force
    )

    if ($ExistingItems.Count -gt 0) {
        throw "Output folder already exists and is not empty. Choose an empty folder: $OutputPath"
    }

    Write-Host "Existing output folder is empty. Using it..." -ForegroundColor Green
}
else {
    New-Item -ItemType Directory -Path $OutputPath -Force | Out-Null
}

$SourceInfo = Get-Item -LiteralPath $SourcePath
$SourceHash = (Get-FileHash -LiteralPath $SourcePath -Algorithm SHA256).Hash

Write-Host "`nSource : $SourcePath"
Write-Host "Size   : $([math]::Round($SourceInfo.Length / 1MB, 2)) MB"
Write-Host "Output : $OutputPath"
Write-Host "Raw part target : $([math]::Round($MaxPartBytes / 1MB, 2)) MB"
Write-Host "ZIP size limit  : under $([math]::Round($MaxZipBytes / 1MB, 2)) MB"
Write-Host "`nStarting statement-aware split..." -ForegroundColor Cyan

# The parser is implemented in compiled .NET code to avoid the very slow
# PowerShell per-character / per-statement pipeline for large SQL dumps.
if (-not ("SqlDumpSplitter" -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Text;
using System.Collections.Generic;

public class SqlSplitPartInfo {
    public int Part { get; set; }
    public string File { get; set; }
    public long Bytes { get; set; }
    public long Statements { get; set; }
}

public static class SqlDumpSplitter {
    public static List<SqlSplitPartInfo> Split(
        string source, string output, long maxBytes, Action<long,long,int> progress)
    {
        var results = new List<SqlSplitPartInfo>();
        var utf8 = new UTF8Encoding(false);
        var buffer = new StringBuilder(1024 * 1024);
        long totalBytes = new FileInfo(source).Length;
        long bytesRead = 0;
        long currentPartBytes = 0;
        long statementsInPart = 0;
        long totalStatements = 0;
        int partNumber = 1;

        StreamWriter writer = null;
        string currentPath = null;

        bool single = false, dbl = false, backtick = false;
        bool lineComment = false, blockComment = false;
        bool escaped = false;
        int previous = -1;

        Action openPart = () => {
            currentPath = Path.Combine(output, partNumber.ToString() + ".sql");
            writer = new StreamWriter(currentPath, false, utf8, 1024 * 1024);
            currentPartBytes = 0;
            statementsInPart = 0;
        };

        Action closePart = () => {
            if (writer == null) return;
            writer.Flush();
            writer.Dispose();
            writer = null;
            long actual = new FileInfo(currentPath).Length;
            results.Add(new SqlSplitPartInfo {
                Part = partNumber,
                File = Path.GetFileName(currentPath),
                Bytes = actual,
                Statements = statementsInPart
            });
            partNumber++;
        };

        openPart();

        using (var reader = new StreamReader(source, Encoding.UTF8, true, 1024 * 1024)) {
            int value;
            while ((value = reader.Read()) != -1) {
                char c = (char)value;
                buffer.Append(c);
                bytesRead++; // character-based progress counter; avoids per-character allocations

                if (lineComment) {
                    if (c == '\n' || c == '\r') lineComment = false;
                }
                else if (blockComment) {
                    if (previous == '*' && c == '/') blockComment = false;
                }
                else if (single) {
                    if (escaped) escaped = false;
                    else if (c == '\\') escaped = true;
                    else if (c == '\'') single = false;
                }
                else if (dbl) {
                    if (escaped) escaped = false;
                    else if (c == '\\') escaped = true;
                    else if (c == '"') dbl = false;
                }
                else if (backtick) {
                    if (c == '`') backtick = false;
                }
                else {
                    if (c == '\'' ) single = true;
                    else if (c == '"') dbl = true;
                    else if (c == '`') backtick = true;
                    else if (c == '#' ) lineComment = true;
                    else if (c == '*' && previous == '/') blockComment = true;
                    else if (c == '-' && previous == '-') lineComment = true;
                }

                bool statementEnd = (c == ';' && !single && !dbl && !backtick &&
                                    !lineComment && !blockComment);

                if (statementEnd) {
                    string statement = buffer.ToString();
                    long statementBytes = utf8.GetByteCount(statement);

                    if (currentPartBytes > 0 && currentPartBytes + statementBytes > maxBytes) {
                        closePart();
                        openPart();
                    }

                    writer.Write(statement);
                    currentPartBytes += statementBytes;
                    statementsInPart++;
                    totalStatements++;
                    buffer.Clear();
                }

                previous = c;

                if (progress != null && (bytesRead % (1024 * 1024) < 4)) {
                    progress(bytesRead, totalBytes, (int)totalStatements);
                }
            }
        }

        // Preserve any trailing text, even if the dump does not end in a semicolon.
        if (buffer.Length > 0) {
            string tail = buffer.ToString();
            long tailBytes = utf8.GetByteCount(tail);

            if (currentPartBytes > 0 && currentPartBytes + tailBytes > maxBytes) {
                closePart();
                openPart();
            }

            writer.Write(tail);
            currentPartBytes += tailBytes;
            buffer.Clear();
        }

        closePart();
        return results;
    }
}
'@
}

$ProgressCallback = [Action[long,long,int]]{
    param($Read, $Total, $Statements)
    $percent = if ($Total -gt 0) { [math]::Min(100, [math]::Floor(100 * $Read / $Total)) } else { 0 }
    Write-Progress -Activity "Splitting SQL dump (no compression)" `
        -Status "$percent% | $([math]::Round($Read / 1MB, 1)) / $([math]::Round($Total / 1MB, 1)) MB | $Statements statements" `
        -PercentComplete $percent
}

$TempPath = Join-Path $OutputPath "_sql_parts_temp"
New-Item -ItemType Directory -Path $TempPath -Force | Out-Null

$Parts = [SqlDumpSplitter]::Split(
    $SourcePath,
    $TempPath,
    [long]$MaxPartBytes,
    $ProgressCallback
)

Write-Progress -Activity "Splitting SQL dump (no compression)" -Completed

# Hash every generated part and export a manifest.
$PartReport = @()
foreach ($Part in $Parts) {
    $Full = Join-Path $TempPath $Part.File
    $PartReport += [PSCustomObject]@{
        Part = $Part.Part
        File = $Part.File
        SizeBytes = $Part.Bytes
        SizeMB = [math]::Round($Part.Bytes / 1MB, 3)
        Statements = $Part.Statements
        SHA256 = (Get-FileHash -LiteralPath $Full -Algorithm SHA256).Hash
        Status = if ($Part.Bytes -le $MaxPartBytes) { "PASS" } else { "OVER_LIMIT_SINGLE_STATEMENT" }
    }
}

$PartReport | Export-Csv -LiteralPath (Join-Path $OutputPath "sql-parts-manifest.csv") -NoTypeInformation -Encoding UTF8

# ------------------------------------------------------------
# Compress each SQL part into its own ZIP archive
# ------------------------------------------------------------

Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

Write-Host "`nCompressing SQL parts into independent ZIP archives..." -ForegroundColor Cyan

$ZipReport = @()
$ZipNumber = 0

foreach ($Part in $PartReport) {
    $ZipNumber++
    $SqlPath = Join-Path $TempPath $Part.File
    $ZipName = [IO.Path]::GetFileNameWithoutExtension($Part.File) + ".zip"
    $ZipFullPath = Join-Path $OutputPath $ZipName

    if (Test-Path -LiteralPath $ZipFullPath) {
        Remove-Item -LiteralPath $ZipFullPath -Force
    }

    $Zip = [System.IO.Compression.ZipFile]::Open(
        $ZipFullPath,
        [System.IO.Compression.ZipArchiveMode]::Create
    )

    try {
        [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile(
            $Zip,
            $SqlPath,
            $Part.File,
            [System.IO.Compression.CompressionLevel]::Optimal
        ) | Out-Null
    }
    finally {
        $Zip.Dispose()
    }

    $ZipInfo = Get-Item -LiteralPath $ZipFullPath
    $ZipHash = (Get-FileHash -LiteralPath $ZipFullPath -Algorithm SHA256).Hash
    $ZipStatus = if ($ZipInfo.Length -lt $MaxZipBytes) { "PASS" } else { "OVER_LIMIT" }

    $ZipReport += [PSCustomObject]@{
        Part = $Part.Part
        Archive = $ZipName
        SQLFileInside = $Part.File
        OriginalSQLBytes = $Part.SizeBytes
        CompressedBytes = $ZipInfo.Length
        CompressedMB = [math]::Round($ZipInfo.Length / 1MB, 3)
        SHA256 = $ZipHash
        Status = $ZipStatus
    }

    Write-Progress `
        -Activity "Creating ZIP archives" `
        -Status "$ZipName ($ZipNumber/$($PartReport.Count))" `
        -PercentComplete (($ZipNumber / $PartReport.Count) * 100)

    Write-Host ("[{0}] {1} | {2:N2} MB" -f $ZipStatus, $ZipName, ($ZipInfo.Length / 1MB)) `
        -ForegroundColor $(if ($ZipStatus -eq "PASS") { "Green" } else { "Yellow" })
}

Write-Progress -Activity "Creating ZIP archives" -Completed

$ZipReport |
    Export-Csv -LiteralPath (Join-Path $OutputPath "zip-manifest.csv") `
        -NoTypeInformation -Encoding UTF8

# Validate every ZIP by opening it and checking that the expected SQL entry exists.
$ZipValidation = @()

foreach ($Item in $ZipReport) {
    $ArchivePath = Join-Path $OutputPath $Item.Archive
    $Archive = [System.IO.Compression.ZipFile]::OpenRead($ArchivePath)

    try {
        $Entry = $Archive.GetEntry($Item.SQLFileInside)
        $Valid = ($null -ne $Entry -and $Entry.Length -eq $Item.OriginalSQLBytes)
    }
    finally {
        $Archive.Dispose()
    }

    $ZipValidation += [PSCustomObject]@{
        Archive = $Item.Archive
        Entry = $Item.SQLFileInside
        ExpectedBytes = $Item.OriginalSQLBytes
        Validated = $Valid
        Status = if ($Valid) { "PASS" } else { "FAIL" }
    }
}

$ZipValidation |
    Export-Csv -LiteralPath (Join-Path $OutputPath "zip-validation.csv") `
        -NoTypeInformation -Encoding UTF8

$ZipOverLimit = @($ZipReport | Where-Object Status -ne "PASS").Count
$ZipValidationFailures = @($ZipValidation | Where-Object Status -ne "PASS").Count

$Summary = [PSCustomObject]@{
    CreatedAt = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    SourceFile = $SourcePath
    SourceSizeBytes = $SourceInfo.Length
    SourceSHA256 = $SourceHash
    OutputFolder = $OutputPath
    Compression = "ZIP"
    MaxRawPartBytes = $MaxPartBytes
    MaxZipBytes = $MaxZipBytes
    Parts = $PartReport.Count
    Statements = ($PartReport | Measure-Object -Property Statements -Sum).Sum
    ZIPsUnderLimit = $ZipReport.Count - $ZipOverLimit
    ZIPsOverLimit = $ZipOverLimit
    ZIPValidationFailures = $ZipValidationFailures
    PartDetails = $ZipReport
}

$Summary |
    ConvertTo-Json -Depth 7 |
    Set-Content -LiteralPath (Join-Path $OutputPath "summary.json") -Encoding UTF8

# Remove temporary uncompressed SQL files only after ZIP validation succeeds.
if ($ZipValidationFailures -eq 0) {
    Remove-Item -LiteralPath $TempPath -Recurse -Force
}
else {
    Write-Warning "ZIP validation failed. Temporary SQL parts were retained for recovery."
}

Write-Host "`n==================================================" -ForegroundColor Cyan
Write-Host "          SQL ZIP PACKAGING COMPLETED" -ForegroundColor Cyan
Write-Host "==================================================" -ForegroundColor Cyan
Write-Host "Source size         : $([math]::Round($SourceInfo.Length / 1MB, 2)) MB"
Write-Host "SQL parts           : $($PartReport.Count)"
Write-Host "ZIP archives        : $($ZipReport.Count)"
Write-Host "ZIPs under 9 MB     : $($ZipReport.Count - $ZipOverLimit)"
Write-Host "ZIPs over limit     : $ZipOverLimit"
Write-Host "ZIP validation fail : $ZipValidationFailures"
Write-Host "Output folder       : $OutputPath" -ForegroundColor Cyan

if ($ZipOverLimit -eq 0 -and $ZipValidationFailures -eq 0) {
    Write-Host "`nALL ZIP ARCHIVES VALIDATED AND UNDER 9 MB." -ForegroundColor Green
}
else {
    Write-Host "`nWARNING: REVIEW zip-manifest.csv AND zip-validation.csv." -ForegroundColor Yellow
}

Write-Host "`nImport SQL files in numeric order, one after another."
Write-Host "Original SQL file was not modified." -ForegroundColor Green
