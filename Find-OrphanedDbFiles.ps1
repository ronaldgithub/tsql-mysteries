#Requires -Version 5.0
<#
.SYNOPSIS
    Finds SQL Server database files on disk that are not attached to the instance.

.DESCRIPTION
    Connects to a SQL Server instance, reads its default data/log locations and the list
    of files in sys.master_files, then scans disk for database files and classifies each:

        Orphan          - on disk, but not known to the instance (e.g. a database that was
                          set OFFLINE and then dropped: SQL Server does not delete those files)
        InUse-OFFLINE   - attached to a database that is currently offline
        InUse-ONLINE    - attached to a database in any other state (ONLINE, RESTORING, ...)
        System          - not attached, but shipped by SQL Server itself and needed (e.g. the
                          model_msdb / model_replicatedmaster templates of SQL Server 2022+,
                          distmdl, the Resource database, Binn\Templates). Never deleted.

    By default it scans (non-recursively) the instance default data and log folders, plus
    every folder that currently holds one of the instance's files.

.PARAMETER SqlInstance
    SQL Server instance to connect to (Windows authentication). Default: WIN10

.PARAMETER Orphans
    Only output files that are not attached to the instance.

.PARAMETER ShowSystem
    Also list the System files (hidden by default; only counted in the summary).

.PARAMETER WideSearch
    Recursively scan every local fixed drive (or, for a remote instance, every drive that
    the instance uses, via the administrative shares \\server\X$).

.PARAMETER Extensions
    File extensions to look for. Default: .mdf .ndf .ldf
    Add .trn if you want transaction log backups listed too (they are never attached,
    so they will always show as Orphan).

.PARAMETER DeleteScriptPath
    Where to write the generated delete script when orphans are found.
    Default: next to this script, Remove-OrphanedDbFiles_<instance>_<timestamp>.ps1

.PARAMETER NoDeleteScript
    Do not generate a delete script.

.PARAMETER PassThru
    Also output the result objects to the pipeline (for Export-Csv, Where-Object, ...).

.EXAMPLE
    .\Find-OrphanedDbFiles.ps1
.EXAMPLE
    .\Find-OrphanedDbFiles.ps1 -Orphans
.EXAMPLE
    .\Find-OrphanedDbFiles.ps1 -SqlInstance 'WIN10\SQL2019' -Orphans -WideSearch
.EXAMPLE
    .\Find-OrphanedDbFiles.ps1 -Orphans -WideSearch -PassThru | Export-Csv .\orphans.csv -NoTypeInformation
#>
[CmdletBinding()]
param(
    [string]$SqlInstance = 'WIN11',
    [switch]$Orphans,
    [switch]$ShowSystem,
    [switch]$WideSearch,
    [string[]]$Extensions = @('.mdf', '.ndf', '.ldf'),
    [string]$DeleteScriptPath,
    [switch]$NoDeleteScript,
    [switch]$PassThru
)

$ErrorActionPreference = 'Stop'

function Invoke-SqlQuery {
    param([string]$Query)
    $connString = "Server=$SqlInstance;Database=master;Integrated Security=SSPI;Application Name=OfflineDBFileCheck;Connect Timeout=15"
    $conn = New-Object System.Data.SqlClient.SqlConnection $connString
    try {
        $conn.Open()
        $cmd = $conn.CreateCommand()
        $cmd.CommandText = $Query
        $table = New-Object System.Data.DataTable
        $table.Load($cmd.ExecuteReader())
        return , $table
    }
    finally {
        $conn.Dispose()
    }
}

# Turns a server-side path (D:\Data\x.mdf) into a path this machine can read.
function ConvertTo-AccessPath {
    param([string]$Path)
    if ($script:IsLocal -or [string]::IsNullOrWhiteSpace($Path)) { return $Path }
    if ($Path -match '^([A-Za-z]):\\?(.*)$') { return "\\$script:MachineName\$($Matches[1])`$\$($Matches[2])" }
    return $Path   # already UNC
}

function Get-DbFilesOnDisk {
    param([string[]]$Roots, [switch]$Recurse)

    $ext = $Extensions | ForEach-Object { $e = $_.Trim().ToLowerInvariant(); if ($e.StartsWith('.')) { $e } else { ".$e" } }
    $stack = New-Object 'System.Collections.Generic.Stack[string]'
    foreach ($r in $Roots) {
        if (Test-Path -LiteralPath $r -PathType Container) { $stack.Push($r) }
        else { Write-Warning "Folder not reachable: $r" }
    }

    while ($stack.Count -gt 0) {
        $dir = $stack.Pop()
        Write-Verbose "Scanning $dir"
        try {
            foreach ($f in [System.IO.Directory]::EnumerateFiles($dir)) {
                if ($ext -contains [System.IO.Path]::GetExtension($f).ToLowerInvariant()) {
                    New-Object System.IO.FileInfo $f
                }
            }
            if ($Recurse) {
                foreach ($d in [System.IO.Directory]::EnumerateDirectories($dir)) {
                    $di = New-Object System.IO.DirectoryInfo $d
                    # skip junctions/symlinks to avoid loops and double counting
                    if (-not ($di.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) { $stack.Push($d) }
                }
            }
        }
        catch {
            # in a wide search access-denied folders are normal noise; in a targeted scan they matter
            if ($Recurse) { Write-Verbose "Skipped $dir : $($_.Exception.Message)" }
            else { Write-Warning "Could not read $dir : $($_.Exception.Message) (run elevated?)" }
        }
    }
}

# --- 1. Ask the instance -----------------------------------------------------------------
Write-Host "Connecting to $SqlInstance ..." -ForegroundColor Cyan

$info = (Invoke-SqlQuery @"
SELECT CAST(SERVERPROPERTY('MachineName')             AS nvarchar(128)) AS MachineName,
       CAST(SERVERPROPERTY('InstanceDefaultDataPath') AS nvarchar(260)) AS DataPath,
       CAST(SERVERPROPERTY('InstanceDefaultLogPath')  AS nvarchar(260)) AS LogPath;
"@).Rows[0]

$dbFiles = Invoke-SqlQuery @"
SELECT d.name AS DatabaseName, d.state_desc AS DbState, mf.type_desc AS FileType, mf.physical_name AS PhysicalName
FROM sys.master_files AS mf
JOIN sys.databases    AS d ON d.database_id = mf.database_id;
"@

$script:MachineName = [string]$info.MachineName
$script:IsLocal     = $script:MachineName -eq $env:COMPUTERNAME

# Fallback for older versions (pre-2012) where the SERVERPROPERTY values are NULL: use master's folders
$masterData = ($dbFiles.Rows | Where-Object { $_.DatabaseName -eq 'master' -and $_.FileType -eq 'ROWS' } | Select-Object -First 1).PhysicalName
$masterLog  = ($dbFiles.Rows | Where-Object { $_.DatabaseName -eq 'master' -and $_.FileType -eq 'LOG'  } | Select-Object -First 1).PhysicalName
$dataPath = if ($info.DataPath -isnot [DBNull] -and $info.DataPath) { $info.DataPath } else { Split-Path $masterData }
$logPath  = if ($info.LogPath  -isnot [DBNull] -and $info.LogPath)  { $info.LogPath }  else { Split-Path $masterLog }

Write-Host "  Machine      : $($script:MachineName) $(if (-not $script:IsLocal) { '(remote - using admin shares)' })"
Write-Host "  Default data : $dataPath"
Write-Host "  Default log  : $logPath"
Write-Host "  Known files  : $($dbFiles.Rows.Count)"

# Lookup: access path (lower case) -> owning database row
$known = @{}
foreach ($row in $dbFiles.Rows) {
    $known[(ConvertTo-AccessPath $row.PhysicalName).ToLowerInvariant()] = $row
}

# --- 2. Decide where to look -------------------------------------------------------------
if ($WideSearch) {
    if ($script:IsLocal) {
        $roots = [System.IO.DriveInfo]::GetDrives() |
            Where-Object { $_.DriveType -eq 'Fixed' -and $_.IsReady } |
            ForEach-Object { $_.RootDirectory.FullName }
    }
    else {
        $roots = @($dataPath, $logPath) + @($dbFiles.Rows | ForEach-Object { $_.PhysicalName }) |
            Where-Object { $_ -match '^[A-Za-z]:' } |
            ForEach-Object { ConvertTo-AccessPath ($_.Substring(0, 2) + '\') } |
            Sort-Object -Unique
    }
    Write-Host "Wide search (recursive) on: $($roots -join ', ')" -ForegroundColor Cyan
    $found = Get-DbFilesOnDisk -Roots $roots -Recurse
}
else {
    $roots = @($dataPath, $logPath) + @($dbFiles.Rows | ForEach-Object { Split-Path $_.PhysicalName }) |
        Where-Object { $_ } |
        ForEach-Object { (ConvertTo-AccessPath $_).TrimEnd('\') } |
        Sort-Object -Unique
    Write-Host "Scanning folders: $($roots -join ', ')" -ForegroundColor Cyan
    $found = Get-DbFilesOnDisk -Roots $roots
}

# --- 3. Classify -------------------------------------------------------------------------
# Files SQL Server ships on disk without ever attaching them (so they are not in sys.master_files).
# Deleting them breaks features (contained AGs, replication) or system database rebuilds.
$systemFileNames = @(
    'model_msdbdata.mdf', 'model_msdblog.ldf',                    # 2022+: template for contained AG msdb
    'model_replicatedmaster.mdf', 'model_replicatedmaster.ldf',   # 2022+: template for contained AG master
    'distmdl.mdf', 'distmdl.ldf',                                 # replication: distribution database template
    'mssqlsystemresource.mdf', 'mssqlsystemresource.ldf'         # Resource database (Binn folder)
)
function Test-SystemFile([System.IO.FileInfo]$File) {
    ($systemFileNames -contains $File.Name.ToLowerInvariant()) -or
    ($File.FullName -match '\\MSSQL\\Binn\\')   # Binn\Templates holds the rebuild copies of master/model/msdb
}

$result = foreach ($f in $found) {
    $owner = $known[$f.FullName.ToLowerInvariant()]
    [PSCustomObject]@{
        Status        = if ($owner) { if ($owner.DbState -eq 'OFFLINE') { 'InUse-OFFLINE' } else { 'InUse-ONLINE' } }
                        elseif (Test-SystemFile $f) { 'System' }
                        else { 'Orphan' }
        Database      = if ($owner) { $owner.DatabaseName } else { $null }
        SizeMB        = [math]::Round($f.Length / 1MB, 1)
        LastWriteTime = $f.LastWriteTime
        Path          = $f.FullName
    }
}
function Format-Size([double]$MB) {
    if ($MB -ge 1024) { '{0:N1} GB' -f ($MB / 1024) } else { '{0:N1} MB' -f $MB }
}

$order  = @{ 'Orphan' = 0; 'InUse-OFFLINE' = 1; 'InUse-ONLINE' = 2; 'System' = 3 }
$colors = @{ 'Orphan' = 'Yellow'; 'InUse-OFFLINE' = 'DarkYellow'; 'InUse-ONLINE' = 'Gray'; 'System' = 'DarkGray' }

$result     = @($result | Sort-Object Path -Unique | Sort-Object @{ Expression = { $order[$_.Status] } }, Path)
$orphanList = @($result | Where-Object Status -eq 'Orphan')
$shown      = if ($Orphans) { $orphanList }
              elseif ($ShowSystem) { $result }
              else { @($result | Where-Object Status -ne 'System') }

# --- 4. Report ---------------------------------------------------------------------------
if ($shown.Count) {
    $dbWidth = [math]::Max(8, [int]($shown | ForEach-Object { "$($_.Database)".Length } | Measure-Object -Maximum).Maximum)
    $fmt = "{0,-13}  {1,-$dbWidth}  {2,10}  {3,-16}  {4}"
    Write-Host ''
    Write-Host ($fmt -f 'Status', 'Database', 'Size', 'Last write', 'Path') -ForegroundColor Cyan
    Write-Host ($fmt -f '------', '--------', '----', '----------', '----') -ForegroundColor Cyan
    foreach ($r in $shown) {
        $db = if ($r.Database) { $r.Database } else { '-' }
        Write-Host ($fmt -f $r.Status, $db, (Format-Size $r.SizeMB), $r.LastWriteTime.ToString('yyyy-MM-dd HH:mm'), $r.Path) `
            -ForegroundColor $colors[$r.Status]
    }
}

Write-Host ''
Write-Host 'Summary' -ForegroundColor Cyan
if ($result.Count -eq 0) { Write-Host '  No database files found.' }
foreach ($g in ($result | Group-Object Status | Sort-Object @{ Expression = { $order[$_.Name] } })) {
    $note = if ($g.Name -eq 'System' -and -not $ShowSystem) { '  (hidden, use -ShowSystem to list)' } else { '' }
    Write-Host ('  {0,-13} {1,5} file(s) {2,12}{3}' -f $g.Name, $g.Count, (Format-Size ($g.Group | Measure-Object SizeMB -Sum).Sum), $note) `
        -ForegroundColor $colors[$g.Name]
}
if ($orphanList.Count -eq 0) { Write-Host '  No orphaned files found.' -ForegroundColor Green }

# --- 5. Delete script --------------------------------------------------------------------
if ($orphanList.Count -and -not $NoDeleteScript) {
    if (-not $DeleteScriptPath) {
        $folder   = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
        $safeName = $SqlInstance -replace '[\\/:*?"<>|]', '_'
        $DeleteScriptPath = Join-Path $folder ('Remove-OrphanedDbFiles_{0}_{1:yyyyMMdd_HHmmss}.ps1' -f $safeName, (Get-Date))
    }
    function ConvertTo-Quoted([string]$s) { "'" + ($s -replace "'", "''") + "'" }

    $fileLines = foreach ($o in $orphanList) {
        '    {0}   # {1}, last write {2:yyyy-MM-dd HH:mm}' -f (ConvertTo-Quoted $o.Path), (Format-Size $o.SizeMB), $o.LastWriteTime
    }

    $template = @'
<#
    Delete script for orphaned SQL Server database files.
    Generated : {{DATE}} by Find-OrphanedDbFiles.ps1
    Instance  : {{INSTANCE}}
    Files     : {{COUNT}} ({{TOTAL}})

    REVIEW THE LIST BELOW FIRST. An "orphan" can also be a detached database that someone
    still wants to re-attach. Deleted files do NOT go to the Recycle Bin.
    Remove (or comment out) any line you want to keep.

    Dry run (default) : .\{{NAME}}
    Really delete     : .\{{NAME}} -Execute
#>
[CmdletBinding()]
param([switch]$Execute)

$ErrorActionPreference = 'Stop'
$SqlInstance = {{INSTANCE_Q}}
$MachineName = {{MACHINE_Q}}

$Files = @(
{{FILES}}
)

# Safety check: re-read the instance's file list now, so a file attached since the scan is never deleted.
$attached = @{}
$conn = New-Object System.Data.SqlClient.SqlConnection "Server=$SqlInstance;Database=master;Integrated Security=SSPI;Application Name=OfflineDBFileCheck;Connect Timeout=15"
try {
    $conn.Open()
    $cmd = $conn.CreateCommand()
    $cmd.CommandText = 'SELECT physical_name FROM sys.master_files'
    $reader = $cmd.ExecuteReader()
    while ($reader.Read()) {
        $p = $reader.GetString(0)
        if ($MachineName -ne $env:COMPUTERNAME -and $p -match '^([A-Za-z]):\\?(.*)$') { $p = "\\$MachineName\$($Matches[1])`$\$($Matches[2])" }
        $attached[$p.ToLowerInvariant()] = $true
    }
}
finally { $conn.Dispose() }

$deleted = 0; $freed = 0; $failed = 0
foreach ($f in $Files) {
    if ($attached.ContainsKey($f.ToLowerInvariant())) { Write-Warning "SKIPPED (attached to the instance again): $f"; continue }
    if (-not (Test-Path -LiteralPath $f)) { Write-Host "GONE          $f" -ForegroundColor DarkGray; continue }
    $size = (Get-Item -LiteralPath $f).Length
    if (-not $Execute) { Write-Host ('WOULD DELETE  {0}  ({1:N1} MB)' -f $f, ($size / 1MB)) -ForegroundColor Yellow; continue }
    try {
        Remove-Item -LiteralPath $f -Force
        $deleted++; $freed += $size
        Write-Host "DELETED       $f" -ForegroundColor Green
    }
    catch {
        $failed++
        Write-Host "FAILED        $f : $($_.Exception.Message)" -ForegroundColor Red
    }
}

Write-Host ''
if ($Execute) { Write-Host ('Deleted {0} file(s), freed {1:N1} MB, {2} failed.' -f $deleted, ($freed / 1MB), $failed) -ForegroundColor Cyan }
else { Write-Host 'Dry run - nothing was deleted. Run again with -Execute to delete.' -ForegroundColor Cyan }
'@

    $content = $template.
        Replace('{{DATE}}', (Get-Date).ToString('yyyy-MM-dd HH:mm')).
        Replace('{{INSTANCE}}', $SqlInstance).
        Replace('{{COUNT}}', [string]$orphanList.Count).
        Replace('{{TOTAL}}', (Format-Size ($orphanList | Measure-Object SizeMB -Sum).Sum)).
        Replace('{{NAME}}', (Split-Path $DeleteScriptPath -Leaf)).
        Replace('{{INSTANCE_Q}}', (ConvertTo-Quoted $SqlInstance)).
        Replace('{{MACHINE_Q}}', (ConvertTo-Quoted $script:MachineName)).
        Replace('{{FILES}}', ($fileLines -join "`r`n"))

    Set-Content -LiteralPath $DeleteScriptPath -Value $content -Encoding UTF8
    Write-Host ''
    Write-Host "Delete script written: $DeleteScriptPath" -ForegroundColor Cyan
    Write-Host '  Review it, run it once as a dry run, then run it with -Execute.' -ForegroundColor Cyan
}

if ($PassThru) { $shown }
