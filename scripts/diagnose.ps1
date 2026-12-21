#requires -Version 5.1
<#
diagnose.ps1 - READ-ONLY disk cleanup / migration diagnosis.
Writes diagnosis.json (machine readable) and diagnosis.md (Chinese summary) into a run directory
under %LOCALAPPDATA%\WindowsDiskCleanup\runs\<timestamp>. Nothing on the system is changed.
#>
[CmdletBinding()]
param(
    [string]$OutDir,
    [string]$TargetDrive,
    [switch]$SkipAppScan,
    [switch]$SkipProgramScan
)

$ErrorActionPreference = 'Continue'
. (Join-Path $PSScriptRoot 'common.ps1')

if ($OutDir) {
    if (-not (Test-Path -LiteralPath $OutDir)) { New-Item -ItemType Directory -Path $OutDir -Force | Out-Null }
    $runDir = (Resolve-Path -LiteralPath $OutDir).Path
} else {
    $runDir = New-WdcRunDir
}
$profile = Get-WdcProfile

# ---- target drive selection -------------------------------------------------
function Normalize-WdcDriveLetter {
    param([string]$Letter)
    if (-not $Letter) { return $null }
    $l = $Letter.Trim().TrimEnd('\').TrimEnd(':').ToUpperInvariant()
    if ($l.Length -ne 1 -or $l -lt 'A' -or $l -gt 'Z') { return $null }
    return ($l + ':')
}

$fixed = @()
foreach ($d in [System.IO.DriveInfo]::GetDrives()) {
    try {
        if ($d.DriveType -eq [System.IO.DriveType]::Fixed -and $d.IsReady) {
            $fixed += [pscustomobject]@{
                Name = $d.Name.TrimEnd('\'); Root = $d.RootDirectory.FullName; Label = $d.VolumeLabel
                Format = $d.DriveFormat; TotalBytes = [long]$d.TotalSize; FreeBytes = [long]$d.AvailableFreeSpace
                IsSystem = $d.Name.Substring(0, 2).Equals($env:SystemDrive, [StringComparison]::OrdinalIgnoreCase)
            }
        }
    } catch { }
}

$target = $null
if ($TargetDrive) { $target = Normalize-WdcDriveLetter $TargetDrive }
if (-not $target -and $profile.preferences -and $profile.preferences.targetDrive) { $target = Normalize-WdcDriveLetter $profile.preferences.targetDrive }
if (-not $target) {
    $cand = @($fixed | Where-Object { -not $_.IsSystem -and $_.FreeBytes -gt 1073741824 } | Sort-Object FreeBytes -Descending)
    if ($cand.Count -gt 0) { $target = $cand[0].Name }
}

# ---- known folders ----------------------------------------------------------
$kf = @()
foreach ($k in $script:WdcKnownFolders) {
    $regRaw = Get-WdcKnownFolderRawValue -RegValue $k.RegValue
    $regPath = Get-WdcKnownFolderPath -RegValue $k.RegValue
    $actual = $null
    try { $actual = Get-WdcKnownFolderActual -Guid $k.Guid } catch { }
    $path = $regPath
    if (-not $path) { $path = $actual }
    $exists = $false; $isLink = $false; $linkTarget = $null
    if ($path) {
        $exists = Test-Path -LiteralPath $path -PathType Container
        $isLink = Test-WdcReparse $path
        if ($isLink) { $linkTarget = Get-WdcLinkTarget $path }
    }
    $kbytes = [long]0; $kfiles = 0
    if ($exists -and -not $isLink) {
        $km = Measure-WdcTree -Path $path
        $kbytes = [long]$km.Bytes; $kfiles = [int]$km.Files
    }
    $kf += [pscustomobject]@{
        id = $k.Id; regValue = $k.RegValue; guid = $k.Guid; recommended = $k.Recommended
        regRaw = $regRaw; regPath = $regPath; apiPath = $actual; path = $path
        exists = $exists; isReparse = $isLink; linkTarget = $linkTarget
        bytes = $kbytes; files = $kfiles
    }
}

# ---- cleanup catalog ---------------------------------------------------------
$clean = @()
foreach ($c in Get-WdcCleanCatalog) {
    $bytes = [long]0; $files = 0; $exists = $false; $items = 0
    if ($c.Kind -eq 'recyclebin') {
        $info = Get-WdcRecycleBinInfo
        $bytes = [long]$info.Bytes; $files = [int]$info.Items; $items = [int]$info.Items
        $exists = ($info.Items -gt 0)
    } else {
        $exists = Test-Path -LiteralPath $c.Path
        if ($exists) {
            if ($c.Kind -eq 'files_glob') {
                foreach ($f in @(Get-ChildItem -LiteralPath $c.Path -Filter $c.Filter -File -Force -ErrorAction SilentlyContinue)) { $bytes += $f.Length; $files++ }
            } else {
                $m = Measure-WdcTree -Path $c.Path
                $bytes = [long]$m.Bytes; $files = [int]$m.Files
            }
        }
    }
    $clean += [pscustomobject]@{
        id = $c.Id; title = $c.Title; kind = $c.Kind; path = $c.Path; filter = $c.Filter
        requiresAdmin = $c.RequiresAdmin; risk = $c.Risk; recommended = $c.Recommended; note = $c.Note
        exists = $exists; bytes = $bytes; files = $files; items = $items
    }
}

# ---- AppData candidates ------------------------------------------------------
$appData = @()
$appDataExclude = @('Microsoft', 'Packages', 'Temp', 'WindowsDiskCleanup', 'ConnectedDevicesPlatform', 'Programs', 'Comms', 'Publishers', 'VirtualStore', 'Packages')
if (-not $SkipAppScan) {
    foreach ($scope in @(@{ Name = 'Local'; Root = $env:LOCALAPPDATA }, @{ Name = 'Roaming'; Root = $env:APPDATA })) {
        if (-not $scope.Root -or -not (Test-Path -LiteralPath $scope.Root)) { continue }
        $dirs = @()
        try { $dirs = [System.IO.Directory]::GetDirectories($scope.Root) } catch { }
        foreach ($d in $dirs) {
            $name = Split-Path -Leaf $d
            if ($name -eq 'WindowsDiskCleanup') { continue }
            $isLink = Test-WdcReparse $d
            $bytes = [long]0; $files = 0
            if ($isLink) {
                $bytes = [long]0
            } else {
                $m = Measure-WdcTree -Path $d
                $bytes = [long]$m.Bytes; $files = [int]$m.Files
            }
            if (-not $isLink -and $bytes -lt 209715200) { continue }
            $suggested = ($bytes -ge 524288000) -and (-not $isLink) -and ($appDataExclude -notcontains $name)
            $appData += [pscustomobject]@{
                scope = $scope.Name; name = $name; path = $d; bytes = $bytes; files = $files
                isReparse = $isLink; linkTarget = $(if ($isLink) { Get-WdcLinkTarget $d } else { $null })
                suggested = $suggested; excludeReason = $(if ($appDataExclude -contains $name) { 'system or shared folder' } else { $null })
            }
        }
    }
    $appData = @($appData | Sort-Object bytes -Descending)
}

# ---- installed programs ------------------------------------------------------
$programs = @()
if (-not $SkipProgramScan) {
    $roots = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    $seen = @{}
    $sysRoot = $env:SystemRoot.TrimEnd('\') + '\'
    $sysDrive = $env:SystemDrive
    $skipLocs = @()
    foreach ($s in @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData, $env:LOCALAPPDATA, $env:APPDATA, $env:USERPROFILE, ($env:USERPROFILE + '\AppData'), ($sysDrive + '\Users'))) {
        if ($s) { $skipLocs += $s.TrimEnd('\').ToLowerInvariant() }
    }
    $raw = @()
    foreach ($root in $roots) {
        foreach ($item in @(Get-ItemProperty -Path $root -ErrorAction SilentlyContinue)) {
            $loc = [string]$item.InstallLocation
            if (-not $loc) { continue }
            $loc = $loc.Trim().Trim('"').TrimEnd('\')
            if (-not $loc -or -not (Test-Path -LiteralPath $loc -PathType Container)) { continue }
            if ($loc.Length -le 3) { continue }
            if (-not $loc.StartsWith($sysDrive, [StringComparison]::OrdinalIgnoreCase)) { continue }
            if ($loc.StartsWith($sysRoot, [StringComparison]::OrdinalIgnoreCase)) { continue }
            if ($skipLocs -contains $loc.ToLowerInvariant()) { continue }
            $key = $loc.ToLowerInvariant()
            if ($seen.ContainsKey($key)) { continue }
            $seen[$key] = $true
            if (Test-WdcReparse $loc) { continue }
            $raw += [pscustomobject]@{ name = [string]$item.DisplayName; version = [string]$item.DisplayVersion; publisher = [string]$item.Publisher; installLocation = $loc }
        }
    }
    # Drop entries nested inside another candidate folder (same install tree, e.g. parent + sub-product).
    $accepted = @()
    foreach ($c in @($raw | Sort-Object { $_.installLocation.Length })) {
        $nested = $false
        foreach ($a in $accepted) {
            if ($c.installLocation.StartsWith($a.installLocation + '\', [StringComparison]::OrdinalIgnoreCase)) { $nested = $true; break }
        }
        if (-not $nested) { $accepted += $c }
    }
    foreach ($c in $accepted) {
        $m = Measure-WdcTree -Path $c.installLocation
        if ($m.Bytes -lt 104857600) { continue }
        $programs += [pscustomobject]@{
            name = $c.name; version = $c.version; publisher = $c.publisher
            installLocation = $c.installLocation; bytes = [long]$m.Bytes; files = [int]$m.Files
            suggested = ($m.Bytes -ge 314572800)
        }
    }
    $programs = @($programs | Sort-Object bytes -Descending)
}

# ---- empty top-level folders on the target drive ------------------------------
function Test-WdcTreeHasNoFiles {
    param([string]$Root)
    $stack = New-Object System.Collections.Stack
    $stack.Push($Root)
    $subdirs = 0
    while ($stack.Count -gt 0) {
        $d = [string]$stack.Pop()
        try { $entries = [System.IO.Directory]::EnumerateFileSystemEntries($d) } catch { return [pscustomobject]@{ Status = 'unknown'; SubDirs = $subdirs } }
        foreach ($e in $entries) {
            try { $attr = [System.IO.File]::GetAttributes($e) } catch { return [pscustomobject]@{ Status = 'unknown'; SubDirs = $subdirs } }
            if (($attr -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { return [pscustomobject]@{ Status = 'unknown'; SubDirs = $subdirs } }
            if (($attr -band [System.IO.FileAttributes]::Directory) -ne 0) { $subdirs++; $stack.Push($e) }
            else { return [pscustomobject]@{ Status = 'notempty'; SubDirs = $subdirs } }
        }
    }
    return [pscustomobject]@{ Status = 'empty'; SubDirs = $subdirs }
}

$emptyDirs = @()
if ($target) {
    try { $top = [System.IO.Directory]::GetDirectories($target + '\') } catch { $top = @() }
    foreach ($d in $top) {
        $name = Split-Path -Leaf $d
        if ($name -eq '$RECYCLE.BIN' -or $name -eq 'System Volume Information') { continue }
        try { $attr = [System.IO.File]::GetAttributes($d) } catch { continue }
        if (($attr -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
        $chk = Test-WdcTreeHasNoFiles -Root $d
        if ($chk.Status -eq 'empty') {
            $emptyDirs += [pscustomobject]@{
                path = $d; name = $name
                hidden = (($attr -band [System.IO.FileAttributes]::Hidden) -ne 0)
                system = (($attr -band [System.IO.FileAttributes]::System) -ne 0)
                subDirs = $chk.SubDirs
            }
        }
    }
}

# ---- existing migrations from the local profile --------------------------------
$mig = @()
if ($profile.migrations) {
    foreach ($m in @($profile.migrations)) {
        $srcOk = Test-Path -LiteralPath $m.source
        $link = Test-WdcReparse $m.source
        $points = $false
        if ($link -and $m.target) { $points = Test-WdcLinkPointsTo -Link $m.source -Target $m.target }
        $mig += [pscustomobject]@{
            source = $m.source; target = $m.target; kind = $m.kind; actionId = $m.actionId; label = $m.label
            createdAt = $m.createdAt; sourceExists = $srcOk; isReparse = $link; pointsToTarget = $points
            targetExists = (Test-Path -LiteralPath $m.target)
        }
    }
}

$diag = [ordered]@{
    schema = 1
    version = $script:WdcVersion
    generatedAt = (Get-Date).ToString('o')
    computer = [ordered]@{
        name = $env:COMPUTERNAME; user = $env:USERNAME; profile = $env:USERPROFILE
        systemDrive = $env:SystemDrive; localAppData = $env:LOCALAPPDATA; appData = $env:APPDATA
        os = $null; osVersion = $null; isAdmin = (Test-WdcAdmin); psVersion = $PSVersionTable.PSVersion.ToString()
    }
    targetDrive = $target
    drives = $fixed
    knownFolders = $kf
    clean = $clean
    appData = $appData
    programs = $programs
    emptyDirs = $emptyDirs
    migrations = $mig
    profile = $profile
}
try {
    $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
    $diag.computer.os = $os.Caption
    $diag.computer.osVersion = $os.Version
} catch { }

$jsonPath = Join-Path $runDir 'diagnosis.json'
Write-WdcJson -InputObject $diag -Path $jsonPath

# ---- Chinese markdown summary ---------------------------------------------------
$lines = New-Object System.Collections.Generic.List[string]
$lines.Add('# 磁盘体检（只读）')
$lines.Add('')
$lines.Add(('生成时间：{0}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')))
$lines.Add(('目标盘：{0}' -f $target))
$lines.Add('')
$lines.Add('## 磁盘空间')
$lines.Add('')
$lines.Add('| 盘 | 卷标 | 总容量 | 可用 |')
$lines.Add('|---|---|---|---|')
foreach ($d in $fixed) { $lines.Add(('| {0} | {1} | {2} | {3} |' -f $d.Name, $d.Label, (Format-WdcBytes $d.TotalBytes), (Format-WdcBytes $d.FreeBytes))) }
$lines.Add('')
$lines.Add('## 可清理项')
$lines.Add('')
$lines.Add('| 项 | 大小 | 文件数 | 需管理员 | 默认建议 |')
$lines.Add('|---|---|---|---|---|')
foreach ($c in ($clean | Sort-Object bytes -Descending)) {
    if (-not $c.exists -or $c.bytes -le 0) { continue }
    $lines.Add(('| {0} ({1}) | {2} | {3} | {4} | {5} |' -f $c.title, $c.id, (Format-WdcBytes $c.bytes), $c.files, $c.requiresAdmin, $(if ($c.recommended) { '是' } else { '否' })))
}
$lines.Add('')
$lines.Add('## 用户文件夹（Known Folders）')
$lines.Add('')
$lines.Add('| 文件夹 | 当前位置 | 大小 | 是否链接 | 链接目标 |')
$lines.Add('|---|---|---|---|---|')
foreach ($k in $kf) { $lines.Add(('| {0} | {1} | {2} | {3} | {4} |' -f $k.id, $k.path, (Format-WdcBytes $k.bytes), $k.isReparse, $k.linkTarget)) }
$lines.Add('')
if ($appData.Count -gt 0) {
    $lines.Add('## AppData 大目录（>=200MB，可迁移候选）')
    $lines.Add('')
    $lines.Add('| 范围 | 名称 | 大小 | 建议 | 说明 |')
    $lines.Add('|---|---|---|---|---|')
    foreach ($a in $appData) { $lines.Add(('| {0} | {1} | {2} | {3} | {4} |' -f $a.scope, $a.name, (Format-WdcBytes $a.bytes), $(if ($a.suggested) { '可选迁移' } else { '-' }), $(if ($a.excludeReason) { $a.excludeReason } elseif ($a.isReparse) { '已是链接' } else { '' }))) }
    $lines.Add('')
}
if ($programs.Count -gt 0) {
    $lines.Add('## 已安装程序（按安装目录，>=100MB，可迁移候选）')
    $lines.Add('')
    $lines.Add('| 程序 | 版本 | 安装目录 | 大小 |')
    $lines.Add('|---|---|---|---|')
    foreach ($p in $programs) { $lines.Add(('| {0} | {1} | {2} | {3} |' -f $p.name, $p.version, $p.installLocation, (Format-WdcBytes $p.bytes))) }
    $lines.Add('')
}
if ($emptyDirs.Count -gt 0) {
    $lines.Add('## 目标盘根目录下的空文件夹（默认不选）')
    $lines.Add('')
    foreach ($e in $emptyDirs) { $lines.Add(('- `{0}`{1}{2}' -f $e.path, $(if ($e.hidden) { ' (隐藏)' } else { '' }), $(if ($e.system) { ' (系统)' } else { '' }))) }
    $lines.Add('')
}
$lines.Add('## 已做的迁移（本机档案）')
$lines.Add('')
if ($mig.Count -eq 0) { $lines.Add('（无）') } else {
    foreach ($m in $mig) { $lines.Add(('- {0} → {1}（链接有效：{2}）' -f $m.source, $m.target, $m.pointsToTarget)) }
}
$lines.Add('')
$lines.Add('下一步：`plan.ps1` 生成计划，`execute.ps1` 执行。本步骤未改动任何文件。')
$mdPath = Join-Path $runDir 'diagnosis.md'
[System.IO.File]::WriteAllLines($mdPath, $lines, (New-Object System.Text.UTF8Encoding($false)))

# ---- console summary --------------------------------------------------------------
Write-Host ("Run dir : {0}" -f $runDir)
Write-Host ("Target  : {0}" -f $target)
foreach ($d in $fixed) { Write-Host ("Drive {0} free {1} / {2}" -f $d.Name, (Format-WdcBytes $d.FreeBytes), (Format-WdcBytes $d.TotalBytes)) }
$sumClean = [long]0
foreach ($c in $clean) { if ($c.exists -and $c.recommended) { $sumClean += $c.bytes } }
Write-Host ("Clean   : recommended items total {0}" -f (Format-WdcBytes $sumClean))
Write-Host ("AppData : {0} candidate dir(s); Programs: {1}; Empty dirs: {2}; Migrations: {3}" -f $appData.Count, $programs.Count, $emptyDirs.Count, $mig.Count)
Write-Host ("Files   : {0}" -f $jsonPath)
Write-Host ("Summary : {0}" -f $mdPath)
