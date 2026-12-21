#requires -Version 5.1
# common.ps1 - shared helpers for windows-disk-cleanup.
# Source is ASCII-only on purpose: Windows PowerShell 5.1 mis-reads BOM-less UTF-8 scripts.

$ErrorActionPreference = 'Continue'
$script:WdcVersion = '1.0.0'
$script:WdcStateDir = Join-Path $env:LOCALAPPDATA 'WindowsDiskCleanup'

$script:WdcKnownFolders = @(
    @{ Id = 'Documents'; RegValue = 'Personal'; Guid = 'FDD39AD0-238F-46AF-ADB4-6C85480369C7'; Recommended = $true },
    @{ Id = 'Downloads'; RegValue = '{374DE290-123F-4565-9164-39C4925E467B}'; Guid = '374DE290-123F-4565-9164-39C4925E467B'; Recommended = $true },
    @{ Id = 'Pictures';  RegValue = 'My Pictures'; Guid = '33E28130-4E1E-4676-835A-98395C3BC3BB'; Recommended = $false },
    @{ Id = 'Videos';    RegValue = 'My Video';    Guid = '18989B1D-99B5-455B-841C-AB7C74E4DDFC'; Recommended = $false },
    @{ Id = 'Music';     RegValue = 'My Music';    Guid = '4BD8D571-6D19-48D3-BE97-422220080E43'; Recommended = $false },
    @{ Id = 'Desktop';   RegValue = 'Desktop';     Guid = 'B4BFCC3A-DB2C-424C-B029-7FE99A87C641'; Recommended = $false }
)

# ---------------------------------------------------------------------------
# state directory / run directories / JSON
# ---------------------------------------------------------------------------

function Get-WdcStateDir {
    if (-not (Test-Path -LiteralPath $script:WdcStateDir)) {
        New-Item -ItemType Directory -Path $script:WdcStateDir -Force | Out-Null
    }
    return $script:WdcStateDir
}

function New-WdcRunDir {
    $base = Join-Path (Get-WdcStateDir) 'runs'
    if (-not (Test-Path -LiteralPath $base)) { New-Item -ItemType Directory -Path $base -Force | Out-Null }
    $name = Get-Date -Format 'yyyyMMdd-HHmmss'
    $dir = Join-Path $base $name
    $i = 1
    while (Test-Path -LiteralPath $dir) { $dir = Join-Path $base ("{0}-{1}" -f $name, $i); $i++ }
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path (Get-WdcStateDir) 'latest.txt'), $dir)
    return $dir
}

function Get-WdcLatestRunDir {
    $ptr = Join-Path (Get-WdcStateDir) 'latest.txt'
    if (Test-Path -LiteralPath $ptr) {
        $p = (Get-Content -LiteralPath $ptr -Raw).Trim()
        if ($p -and (Test-Path -LiteralPath $p)) { return $p }
    }
    $base = Join-Path (Get-WdcStateDir) 'runs'
    if (Test-Path -LiteralPath $base) {
        $d = Get-ChildItem -LiteralPath $base -Directory | Sort-Object Name -Descending | Select-Object -First 1
        if ($d) { return $d.FullName }
    }
    return $null
}

function Write-WdcJson {
    param($InputObject, [string]$Path)
    $json = ConvertTo-Json -InputObject $InputObject -Depth 14
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [System.IO.File]::WriteAllText($Path, $json, (New-Object System.Text.UTF8Encoding($false)))
}

function Read-WdcJson {
    param([string]$Path)
    $txt = [System.IO.File]::ReadAllText($Path)
    return (ConvertFrom-Json -InputObject $txt)
}

function Write-WdcLog {
    param([string]$Message, [string]$LogFile, [switch]$Echo)
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    if ($LogFile) {
        try { Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8 -ErrorAction Stop } catch { }
    }
    if ($Echo) { Write-Host $line }
}

# ---------------------------------------------------------------------------
# formatting / measuring
# ---------------------------------------------------------------------------

function Format-WdcBytes {
    param([double]$Bytes)
    if ($Bytes -ge 1TB) { return ('{0:N2} TB' -f ($Bytes / 1TB)) }
    if ($Bytes -ge 1GB) { return ('{0:N2} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N1} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N0} KB' -f ($Bytes / 1KB)) }
    return ('{0:N0} B' -f $Bytes)
}

# Recursive size/count. Does not follow junctions or symlinks. Never throws.
function Measure-WdcTree {
    param([string]$Path)
    $bytes = [long]0
    $files = 0
    $dirs = 0
    if (-not (Test-Path -LiteralPath $Path)) {
        return [pscustomobject]@{ Bytes = $bytes; Files = $files; Dirs = $dirs }
    }
    $stack = New-Object System.Collections.Stack
    $stack.Push($Path)
    while ($stack.Count -gt 0) {
        $d = [string]$stack.Pop()
        try { $entries = [System.IO.Directory]::EnumerateFileSystemEntries($d) } catch { continue }
        foreach ($e in $entries) {
            try { $attr = [System.IO.File]::GetAttributes($e) } catch { continue }
            if (($attr -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
            if (($attr -band [System.IO.FileAttributes]::Directory) -ne 0) {
                $dirs++
                $stack.Push($e)
            } else {
                $files++
                try { $bytes += (New-Object System.IO.FileInfo($e)).Length } catch { }
            }
        }
    }
    return [pscustomobject]@{ Bytes = $bytes; Files = $files; Dirs = $dirs }
}

function Test-WdcReparse {
    param([string]$Path)
    try {
        $a = [System.IO.File]::GetAttributes($Path)
        return (($a -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
    } catch { return $false }
}

function Get-WdcLinkTarget {
    param([string]$Path)
    try {
        $i = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        if ($i.LinkType -and $i.Target) { return [string]@($i.Target)[0] }
    } catch { }
    return $null
}

function Test-WdcLinkPointsTo {
    param([string]$Link, [string]$Target)
    try {
        $i = Get-Item -LiteralPath $Link -Force -ErrorAction Stop
        if (-not $i.LinkType) { return $false }
        $t = [string]@($i.Target)[0]
        if (-not $t) { return $false }
        return $t.TrimEnd('\').Equals($Target.TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase)
    } catch { return $false }
}

# All reparse points below $Path (not following them).
function Find-WdcReparsePoints {
    param([string]$Path)
    $found = @()
    $stack = New-Object System.Collections.Stack
    $stack.Push($Path)
    while ($stack.Count -gt 0) {
        $d = [string]$stack.Pop()
        try { $entries = [System.IO.Directory]::EnumerateFileSystemEntries($d) } catch { continue }
        foreach ($e in $entries) {
            try { $attr = [System.IO.File]::GetAttributes($e) } catch { continue }
            if (($attr -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                $li = $null
                try { $li = Get-Item -LiteralPath $e -Force -ErrorAction Stop } catch { }
                $lt = ''; $tg = ''
                if ($li) {
                    if ($li.LinkType) { $lt = [string]$li.LinkType }
                    if ($li.Target) { $tg = [string]@($li.Target)[0] }
                }
                $rel = $e
                if ($e.Length -gt ($Path.Length + 1)) { $rel = $e.Substring($Path.Length + 1) }
                $found += [pscustomobject]@{ Rel = $rel; Target = $tg; LinkType = $lt }
            } elseif (($attr -band [System.IO.FileAttributes]::Directory) -ne 0) {
                $stack.Push($e)
            }
        }
    }
    return $found
}

function Get-WdcDriveFreeBytes {
    param([string]$Letter)
    try {
        $l = $Letter.TrimEnd(':').TrimEnd('\')
        $d = New-Object System.IO.DriveInfo($l)
        if ($d.IsReady) { return [long]$d.AvailableFreeSpace }
    } catch { }
    return $null
}

function Test-WdcAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p = New-Object Security.Principal.WindowsPrincipal($id)
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-WdcProcessesUsingPath {
    param([string]$Path)
    $hits = @()
    if (-not $Path) { return @() }
    $prefix = $Path.TrimEnd('\') + '\'
    foreach ($pr in (Get-Process -ErrorAction SilentlyContinue)) {
        try {
            if ($pr.Path -and $pr.Path.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { $hits += $pr.ProcessName }
        } catch { }
    }
    return @($hits | Sort-Object -Unique)
}

# ---------------------------------------------------------------------------
# known folders
# ---------------------------------------------------------------------------

function Get-WdcKnownFolderRawValue {
    param([string]$RegValue)
    $key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders'
    try { return [string](Get-ItemProperty -LiteralPath $key -Name $RegValue -ErrorAction Stop).$RegValue } catch { return $null }
}

function Get-WdcKnownFolderPath {
    param([string]$RegValue)
    $raw = Get-WdcKnownFolderRawValue -RegValue $RegValue
    if ($null -eq $raw) { return $null }
    return [Environment]::ExpandEnvironmentVariables($raw)
}

function Initialize-WdcNative {
    if ('WdcNative' -as [type]) { return }
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class WdcNative {
    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    public static extern int SHSetKnownFolderPath(ref Guid rfid, uint dwFlags, IntPtr hToken, string pszPath);
    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    public static extern int SHGetKnownFolderPath(ref Guid rfid, uint dwFlags, IntPtr hToken, out IntPtr ppszPath);
}
"@
}

function Set-WdcKnownFolderApi {
    param([string]$Guid, [string]$Path)
    Initialize-WdcNative
    $g = [Guid]$Guid
    return [WdcNative]::SHSetKnownFolderPath([ref]$g, 0, [IntPtr]::Zero, $Path)
}

function Get-WdcKnownFolderActual {
    param([string]$Guid)
    Initialize-WdcNative
    $g = [Guid]$Guid
    $ptr = [IntPtr]::Zero
    $hr = [WdcNative]::SHGetKnownFolderPath([ref]$g, 0, [IntPtr]::Zero, [ref]$ptr)
    if ($hr -ne 0 -or $ptr -eq [IntPtr]::Zero) { return $null }
    try { return [System.Runtime.InteropServices.Marshal]::PtrToStringUni($ptr) }
    finally { [System.Runtime.InteropServices.Marshal]::FreeCoTaskMem($ptr) }
}

function Set-WdcKnownFolderRegistry {
    param([string]$RegValue, [string]$Path)
    $k1 = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders'
    $k2 = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Shell Folders'
    New-ItemProperty -LiteralPath $k1 -Name $RegValue -Value $Path -PropertyType ExpandString -Force -ErrorAction Stop | Out-Null
    try { New-ItemProperty -LiteralPath $k2 -Name $RegValue -Value $Path -PropertyType String -Force -ErrorAction SilentlyContinue | Out-Null } catch { }
}

# ---------------------------------------------------------------------------
# machine profile (local only, never published)
# ---------------------------------------------------------------------------

function Get-WdcProfilePath { return (Join-Path (Get-WdcStateDir) 'profile.json') }

function New-WdcEmptyProfile {
    return [pscustomobject]@{
        version = 1
        updatedAt = $null
        preferences = [pscustomobject]@{ targetDrive = $null; lastSelected = @(); lastModules = @() }
        migrations = @()
        history = @()
    }
}

function Get-WdcProfile {
    $p = Get-WdcProfilePath
    if (Test-Path -LiteralPath $p) {
        try {
            $o = Read-WdcJson -Path $p
            if ($o) {
                if (-not $o.preferences) { $o | Add-Member -NotePropertyName preferences -NotePropertyValue ([pscustomobject]@{ targetDrive = $null; lastSelected = @(); lastModules = @() }) -Force }
                if (-not $o.migrations) { $o | Add-Member -NotePropertyName migrations -NotePropertyValue @() -Force }
                if (-not $o.history) { $o | Add-Member -NotePropertyName history -NotePropertyValue @() -Force }
                return $o
            }
        } catch { }
    }
    return (New-WdcEmptyProfile)
}

function Save-WdcProfile {
    param($Profile)
    $Profile.updatedAt = (Get-Date).ToString('o')
    if ($null -eq $Profile.migrations) { $Profile.migrations = @() }
    if ($null -eq $Profile.history) { $Profile.history = @() }
    Write-WdcJson -InputObject $Profile -Path (Get-WdcProfilePath)
}

# ---------------------------------------------------------------------------
# cleanup catalog (what the "clean" module can remove)
# ---------------------------------------------------------------------------

function Get-WdcCleanCatalog {
    $sys = $env:SystemDrive
    $local = $env:LOCALAPPDATA
    $win = Join-Path $sys 'Windows'
    return @(
        [pscustomobject]@{ Id = 'windows_old'; Title = 'Old Windows installation (Windows.old)'; Kind = 'dir_tree'; Path = (Join-Path $sys 'Windows.old'); Filter = $null; RequiresAdmin = $true; Risk = 'medium'; Recommended = $true; Note = 'Leftover from a Windows upgrade. Deleting it removes the option to roll back to the previous Windows version.' }
        [pscustomobject]@{ Id = 'windows_bt'; Title = 'Windows upgrade staging ($WINDOWS.~BT)'; Kind = 'dir_tree'; Path = (Join-Path $sys '$WINDOWS.~BT'); Filter = $null; RequiresAdmin = $true; Risk = 'low'; Recommended = $false; Note = 'Leftover Windows setup files, if present.' }
        [pscustomobject]@{ Id = 'windows_ws'; Title = 'Windows upgrade staging ($WINDOWS.~WS)'; Kind = 'dir_tree'; Path = (Join-Path $sys '$WINDOWS.~WS'); Filter = $null; RequiresAdmin = $true; Risk = 'low'; Recommended = $false; Note = 'Leftover Windows setup files, if present.' }
        [pscustomobject]@{ Id = 'temp_user'; Title = 'User TEMP folder contents'; Kind = 'contents'; Path = $env:TEMP; Filter = $null; RequiresAdmin = $false; Risk = 'low'; Recommended = $true; Note = 'Files in use are skipped. The folder itself is kept.' }
        [pscustomobject]@{ Id = 'temp_windows'; Title = 'Windows\Temp contents'; Kind = 'contents'; Path = (Join-Path $win 'Temp'); Filter = $null; RequiresAdmin = $true; Risk = 'low'; Recommended = $true; Note = 'Files in use are skipped. The folder itself is kept.' }
        [pscustomobject]@{ Id = 'update_download'; Title = 'Windows Update download cache'; Kind = 'contents'; Path = (Join-Path $win 'SoftwareDistribution\Download'); Filter = $null; RequiresAdmin = $true; Risk = 'low'; Recommended = $true; Note = 'Windows re-downloads whatever an update still needs.' }
        [pscustomobject]@{ Id = 'delivery_optimization'; Title = 'Delivery Optimization cache'; Kind = 'contents'; Path = (Join-Path $win 'SoftwareDistribution\DeliveryOptimization'); Filter = $null; RequiresAdmin = $true; Risk = 'low'; Recommended = $true; Note = 'Windows rebuilds this cache when needed.' }
        [pscustomobject]@{ Id = 'nvidia_dxcache'; Title = 'NVIDIA DirectX shader cache (DXCache)'; Kind = 'contents'; Path = (Join-Path $local 'NVIDIA\DXCache'); Filter = $null; RequiresAdmin = $false; Risk = 'low'; Recommended = $true; Note = 'Rebuilt automatically. A few files may be in use by the driver and are skipped.' }
        [pscustomobject]@{ Id = 'nvidia_glcache'; Title = 'NVIDIA OpenGL shader cache (GLCache)'; Kind = 'contents'; Path = (Join-Path $local 'NVIDIA\GLCache'); Filter = $null; RequiresAdmin = $false; Risk = 'low'; Recommended = $true; Note = 'Rebuilt automatically.' }
        [pscustomobject]@{ Id = 'crash_dumps'; Title = 'Application crash dumps'; Kind = 'contents'; Path = (Join-Path $local 'CrashDumps'); Filter = $null; RequiresAdmin = $false; Risk = 'low'; Recommended = $true; Note = 'Crash dumps used for debugging; Windows writes new ones when needed.' }
        [pscustomobject]@{ Id = 'thumbcache'; Title = 'Explorer thumbnail cache'; Kind = 'files_glob'; Path = (Join-Path $local 'Microsoft\Windows\Explorer'); Filter = 'thumbcache_*.db'; RequiresAdmin = $false; Risk = 'low'; Recommended = $false; Note = 'Rebuilt by Explorer. Files in use are skipped.' }
        [pscustomobject]@{ Id = 'recycle_bin'; Title = 'Recycle Bin (all users items of this account)'; Kind = 'recyclebin'; Path = $null; Filter = $null; RequiresAdmin = $false; Risk = 'low'; Recommended = $false; Note = 'Permanently removes the files currently in the Recycle Bin.' }
    )
}

function Get-WdcRecycleBinInfo {
    $info = @{ Bytes = [long]0; Items = -1 }
    try {
        $shell = New-Object -ComObject Shell.Application
        $bin = $shell.NameSpace(10)
        if ($bin) {
            $b = [long]0; $n = 0
            foreach ($it in $bin.Items()) { $b += [long]$it.Size; $n++ }
            $info.Bytes = $b; $info.Items = $n
        }
        [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($shell)
    } catch { }
    return $info
}

# ---------------------------------------------------------------------------
# plan selection tokens
#   default | recommended | all | none | module:<name> | <action id>[,<id>...]
# ---------------------------------------------------------------------------
function Resolve-WdcSelection {
    param($Actions, [string[]]$Tokens)
    $avail = @($Actions | Where-Object { $_.available -ne $false })
    $out = New-Object System.Collections.ArrayList
    $errors = @()
    if (-not $Tokens -or $Tokens.Count -eq 0) { $Tokens = @('default') }
    foreach ($t in $Tokens) {
        if ($null -eq $t) { continue }
        foreach ($tok in ([string]$t -split '[,\s]+' | Where-Object { $_ })) {
            if ($tok -eq 'default') { $pick = @($avail | Where-Object { $_.default -eq $true }) }
            elseif ($tok -eq 'recommended') { $pick = @($avail | Where-Object { $_.recommended -eq $true }) }
            elseif ($tok -eq 'all') { $pick = $avail }
            elseif ($tok -eq 'none') { $pick = @() }
            elseif ($tok.StartsWith('module:')) {
                $m = $tok.Substring(7)
                $pick = @($avail | Where-Object { $_.module -eq $m })
                if ($pick.Count -eq 0) { $errors += "no available actions in module: $m" }
            } else {
                $hit = @($Actions | Where-Object { $_.id -eq $tok })
                if ($hit.Count -eq 0) { $errors += "unknown selection id: $tok"; continue }
                if ($hit[0].available -eq $false) { $errors += ("not available: {0} ({1})" -f $tok, $hit[0].reason); continue }
                $pick = $hit
            }
            foreach ($p in $pick) { if (-not $out.Contains([string]$p.id)) { [void]$out.Add([string]$p.id) } }
        }
    }
    return [pscustomobject]@{ Ids = @($out); Errors = @($errors) }
}
