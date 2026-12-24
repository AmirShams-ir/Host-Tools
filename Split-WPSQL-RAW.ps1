# ============================================================
# MySQL SQL Dump Splitter - UNCOMPRESSED diagnostic version
# Splits at SQL statement boundaries; does NOT compress.
# Prompts for Source Path and Output Path.
# ============================================================

$ErrorActionPreference = "Stop"

# Keep each output comfortably below common 10 MB upload limits.
$MaxPartBytes = 8MB

Clear-Host
Write-Host "==================================================" -ForegroundColor Cyan
Write-Host "       MYSQL SQL DUMP SPLITTER (NO COMPRESSION)" -ForegroundColor Cyan
Write-Host "==================================================" -ForegroundColor Cyan
Write-Host ""

$SourcePath = (Read-Host "Source Path (original .sql file)").Trim().Trim('"')
$OutputPath = (Read-Host "Split Path (output folder for numbered .sql files)").Trim().Trim('"')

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
Write-Host "Limit  : $([math]::Round($MaxPartBytes / 1MB, 2)) MB per uncompressed part"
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

$Parts = [SqlDumpSplitter]::Split(
    $SourcePath,
    $OutputPath,
    [long]$MaxPartBytes,
    $ProgressCallback
)

Write-Progress -Activity "Splitting SQL dump (no compression)" -Completed

# Hash every generated part and export a manifest.
$PartReport = @()
foreach ($Part in $Parts) {
    $Full = Join-Path $OutputPath $Part.File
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

$PartReport | Export-Csv -LiteralPath (Join-Path $OutputPath "parts-manifest.csv") -NoTypeInformation -Encoding UTF8

$Summary = [PSCustomObject]@{
    CreatedAt = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    SourceFile = $SourcePath
    SourceSizeBytes = $SourceInfo.Length
    SourceSHA256 = $SourceHash
    OutputFolder = $OutputPath
    Compression = "NONE"
    MaxPartBytes = $MaxPartBytes
    Parts = $PartReport.Count
    Statements = ($PartReport | Measure-Object -Property Statements -Sum).Sum
    PartsOverLimit = @($PartReport | Where-Object Status -ne "PASS").Count
    PartDetails = $PartReport
}

$Summary | ConvertTo-Json -Depth 6 |
    Set-Content -LiteralPath (Join-Path $OutputPath "summary.json") -Encoding UTF8

Write-Host "`n==================================================" -ForegroundColor Cyan
Write-Host "          SQL SPLITTING COMPLETED" -ForegroundColor Cyan
Write-Host "==================================================" -ForegroundColor Cyan
Write-Host "Source size      : $([math]::Round($SourceInfo.Length / 1MB, 2)) MB"
Write-Host "Output parts     : $($PartReport.Count)"
Write-Host "Total statements : $($Summary.Statements)"
Write-Host "Parts over limit : $($Summary.PartsOverLimit)"
Write-Host "Output folder    : $OutputPath" -ForegroundColor Cyan
Write-Host "`nNo compression was performed." -ForegroundColor Green
Write-Host "Original SQL file was not modified." -ForegroundColor Green
