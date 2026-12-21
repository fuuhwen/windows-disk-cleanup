#requires -Version 5.1
<#
plan.ps1 - build an actionable plan from diagnosis.json (read-only).
Writes plan.json and plan.md next to the diagnosis (or into -OutDir).
Nothing on the system is changed here.
#>
[CmdletBinding()]
param(
    [string]$DiagnosisPath,
    [string]$OutDir,
    [string]$TargetDrive,
    [string[]]$Modules = @('clean', 'migrate', 'settings'),
    [string[]]$MigratePaths,
    [switch]$NoAppData,
    [switch]$NoPrograms
)

$ErrorActionPreference = 'Continue'
. (Join-Path $PSScriptRoot 'common.ps1')
. (Join-Path $PSScriptRoot 'actions.ps1')

function Normalize-WdcDriveLetter2 {
    param([string]$Letter)
    if (-not $Letter) { return $null }
    $l = $Letter.Trim().TrimEnd('\').TrimEnd(':').ToUpperInvariant()
    if ($l.Length -ne 1 -or $l -lt 'A' -or $l -gt 'Z') { return $null }
    return ($l + ':')
}

if (-not $DiagnosisPath) {
    $latest = Get-WdcLatestRunDir
    if (-not $latest) { Write-Host 'No diagnosis found. Run diagnose.ps1 first.'; exit 2 }
    $DiagnosisPath = Join-Path $latest 'diagnosis.json'
}
if (-not (Test-Path -LiteralPath $DiagnosisPath)) { Write-Host ("Diagnosis file not found: {0}" -f $DiagnosisPath); exit 2 }
$diag = Read-WdcJson -Path $DiagnosisPath
if ($OutDir) {
    if (-not (Test-Path -LiteralPath $OutDir)) { New-Item -ItemType Directory -Path $OutDir -Force | Out-Null }
    $runDir = (Resolve-Path -LiteralPath $OutDir).Path
} else {
    $runDir = Split-Path -Parent (Resolve-Path -LiteralPath $DiagnosisPath).Path
}

$target = $null
if ($TargetDrive) { $target = Normalize-WdcDriveLetter2 $TargetDrive }
if (-not $target -and $diag.targetDrive) { $target = Normalize-WdcDriveLetter2 $diag.targetDrive }
$targetRoot = $null
if ($target) { $targetRoot = $target + '\' }

$mods = @($Modules | ForEach-Object { ([string]$_ -split '[,\s]+' | Where-Object { $_ }) } | Where-Object { $_ })

$zh = @{
    'windows_old' = '旧版 Windows 安装（Windows.old）'
    'windows_bt' = 'Windows 升级暂存（$WINDOWS.~BT）'
    'windows_ws' = 'Windows 升级暂存（$WINDOWS.~WS）'
    'temp_user' = '用户 TEMP 临时文件'
    'temp_windows' = 'Windows\Temp 临时文件'
    'update_download' = 'Windows 更新下载缓存'
    'delivery_optimization' = '传递优化缓存'
    'nvidia_dxcache' = 'NVIDIA DirectX 着色器缓存（DXCache）'
    'nvidia_glcache' = 'NVIDIA OpenGL 着色器缓存（GLCache）'
    'crash_dumps' = '程序崩溃转储'
    'thumbcache' = '资源管理器缩略图缓存'
    'recycle_bin' = '回收站'
}

function New-WdcPlanAction {
    param([hashtable]$Values)
    $a = [ordered]@{
        id = ''; module = ''; kind = ''; actionId = ''; title = ''; detail = ''
        source = $null; target = $null; filter = $null; guid = $null; regValue = $null
        bytes = [long]0; files = 0; requiresAdmin = $false; risk = 'low'; recommended = $false; default = $false
        available = $true; reason = $null; note = ''
    }
    foreach ($k in $Values.Keys) { $a[$k] = $Values[$k] }
    return [pscustomobject]$a
}

function Test-WdcTargetUsable {
    param([string]$Target)
    if (-not $Target) { return '没有目标路径' }
    $root = [System.IO.Path]::GetPathRoot($Target)
    if (-not (Test-Path -LiteralPath $root)) { return ("目标盘 {0} 不存在" -f $root) }
    if (Test-Path -LiteralPath $Target) {
        if (Test-WdcReparse $Target) { return '目标已存在且是链接' }
        $ti = Get-Item -LiteralPath $Target -Force
        if (-not $ti.PSIsContainer) { return '目标已存在且是文件' }
        $n = @(Get-ChildItem -LiteralPath $Target -Force -ErrorAction SilentlyContinue).Count
        if ($n -gt 0) { return ("目标已存在且非空（{0} 项）" -f $n) }
    }
    return $null
}

function Test-WdcNeedsAdminPath {
    param([string]$Path)
    if (-not $Path) { return $false }
    $p = $Path.TrimEnd('\') + '\'
    foreach ($root in @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData)) {
        if ($root -and $p.StartsWith($root.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

$actions = @()

# ---- clean -------------------------------------------------------------------
if ($mods -contains 'clean') {
    foreach ($c in @($diag.clean)) {
        if (-not $c.exists -or [long]$c.bytes -le 0) { continue }
        $title = $zh[$c.id]
        if (-not $title) { $title = $c.title }
        $a = New-WdcPlanAction @{
            id = ('clean:' + $c.id); module = 'clean'; kind = $c.kind; actionId = $c.id
            title = $title
            detail = ('{0} · {1} 个文件 · {2}' -f (Format-WdcBytes $c.bytes), $c.files, $c.path)
            source = $c.path; filter = $c.filter
            bytes = [long]$c.bytes; files = [int]$c.files
            requiresAdmin = [bool]$c.requiresAdmin; risk = $c.risk
            recommended = [bool]$c.recommended; default = [bool]$c.recommended
            note = $c.note
        }
        $actions += $a
    }
    $i = 0
    foreach ($e in @($diag.emptyDirs)) {
        $i++
        $note = '目标盘根目录下的空文件夹（默认不选）。确认它不是程序预留的目录再选。'
        if ($e.hidden -or $e.system) { $note = '隐藏/系统属性的空文件夹（默认不选）。确认它不是系统保留目录再选。' }
        $a = New-WdcPlanAction @{
            id = ('clean:empty_dir:{0:D2}' -f $i); module = 'clean'; kind = 'empty_dir'; actionId = 'empty_dir'
            title = ('删除空文件夹 {0}' -f $e.path)
            detail = ('0 个文件 · {0}' -f $e.path)
            source = $e.path; bytes = [long]0; files = 0
            requiresAdmin = $false; risk = 'low'; recommended = $false; default = $false
            note = $note
        }
        $actions += $a
    }
}

# ---- migrate -----------------------------------------------------------------
if ($mods -contains 'migrate') {
    $hasTarget = ($target -ne $null) -and (Test-Path -LiteralPath ($target + '\'))
    $sysDrive = $env:SystemDrive
    foreach ($k in @($diag.knownFolders)) {
        if (-not $k.exists) { continue }
        if ($k.isReparse) { continue }
        if ($k.path.StartsWith(($targetRoot), [StringComparison]::OrdinalIgnoreCase)) { continue }
        $tgt = Join-Path $targetRoot $k.id
        $reason = $null
        if (-not $hasTarget) { $reason = '没有可用的目标盘' } else { $reason = Test-WdcTargetUsable -Target $tgt }
        $a = New-WdcPlanAction @{
            id = ('migrate:folder:' + $k.id); module = 'migrate'; kind = 'folder'; actionId = $k.id
            title = ('迁移「{0}」到 {1}' -f $k.id, $tgt)
            detail = ('{0} · {1} 个文件 · {2} → {3}' -f (Format-WdcBytes $k.bytes), $k.files, $k.path, $tgt)
            source = $k.path; target = $tgt; guid = $k.guid; regValue = $k.regValue
            bytes = [long]$k.bytes; files = [int]$k.files
            requiresAdmin = $false; risk = 'low'; recommended = [bool]$k.recommended
            default = [bool]$k.recommended
            available = ($null -eq $reason); reason = $reason
            note = '把文件夹搬到目标盘，并在原位置留下目录联接（junction）。原路径仍然可用，程序不受影响。'
        }
        if (-not $k.recommended) { $a.default = $false }
        if (-not $a.available) { $a.default = $false }
        $actions += $a
    }

    if (-not $NoAppData) {
        $idx = 0
        foreach ($a0 in @($diag.appData)) {
            if (-not $a0.suggested) { continue }
            # Skip folders that overlap a program install location (handled as program actions instead).
            $overlap = $false
            foreach ($pg in @($diag.programs)) {
                if (-not $pg.installLocation) { continue }
                if ($pg.installLocation.Equals($a0.path, [StringComparison]::OrdinalIgnoreCase) -or
                    $pg.installLocation.StartsWith($a0.path + '\', [StringComparison]::OrdinalIgnoreCase) -or
                    $a0.path.StartsWith($pg.installLocation + '\', [StringComparison]::OrdinalIgnoreCase)) { $overlap = $true; break }
            }
            if ($overlap) { continue }
            $idx++
            $tgt = Join-Path $targetRoot ("MovedAppData\{0}\{1}" -f $a0.scope, $a0.name)
            $reason = $null
            if (-not $hasTarget) { $reason = '没有可用的目标盘' } else { $reason = Test-WdcTargetUsable -Target $tgt }
            $a = New-WdcPlanAction @{
                id = ('migrate:appdata:{0:D2}' -f $idx); module = 'migrate'; kind = 'appdata'; actionId = ('{0}:{1}' -f $a0.scope, $a0.name)
                title = ('迁移 AppData\{0}\{1} 到 {2}' -f $a0.scope, $a0.name, $tgt)
                detail = ('{0} · {1} 个文件 · {2} → {3}' -f (Format-WdcBytes $a0.bytes), $a0.files, $a0.path, $tgt)
                source = $a0.path; target = $tgt
                bytes = [long]$a0.bytes; files = [int]$a0.files
                requiresAdmin = $false; risk = 'low'; recommended = $false; default = $false
                available = ($null -eq $reason); reason = $reason
                note = '可选迁移（默认不选）。先完全退出相关程序；搬走后原路径留下目录联接，程序仍从原路径访问数据。'
            }
            $actions += $a
        }
    }

    if (-not $NoPrograms) {
        $idx = 0
        foreach ($p in @($diag.programs)) {
            if (-not $p.suggested) { continue }
            $idx++
            $safe = ([string]$p.name) -replace '[\\/:*?"<>|]', '_'
            $safe = $safe.Trim().TrimEnd('.')
            if (-not $safe) { $safe = Split-Path -Leaf $p.installLocation }
            if ($safe.Length -gt 60) { $safe = $safe.Substring(0, 60).Trim() }
            $tgt = Join-Path $targetRoot ("MovedAppData\Programs\{0}" -f $safe)
            $reason = $null
            if (-not $hasTarget) { $reason = '没有可用的目标盘' } else { $reason = Test-WdcTargetUsable -Target $tgt }
            $a = New-WdcPlanAction @{
                id = ('migrate:program:{0:D2}' -f $idx); module = 'migrate'; kind = 'program'; actionId = $p.installLocation
                title = ('迁移程序「{0}」到 {1}' -f $p.name, $tgt)
                detail = ('{0} · {1} 个文件 · {2} → {3}' -f (Format-WdcBytes $p.bytes), $p.files, $p.installLocation, $tgt)
                source = $p.installLocation; target = $tgt
                bytes = [long]$p.bytes; files = [int]$p.files
                requiresAdmin = (Test-WdcNeedsAdminPath -Path $p.installLocation)
                risk = 'medium'; recommended = $false; default = $false
                available = ($null -eq $reason); reason = $reason
                note = '可选迁移（默认不选）。把安装目录整体搬到目标盘，原路径留下目录联接；先完全退出该程序。个别程序可能需要重新安装或修复。'
            }
            $actions += $a
        }
    }

    $i = 0
    foreach ($mp in @($MigratePaths)) {
        if (-not $mp) { continue }
        $i++
        $src = $null
        try { $src = [System.IO.Path]::GetFullPath($mp).TrimEnd('\') } catch { continue }
        if (-not (Test-Path -LiteralPath $src -PathType Container)) { continue }
        $leaf = Split-Path -Leaf $src
        $tgt = Join-Path $targetRoot ("MovedAppData\Extra\{0}" -f $leaf)
        $m = Measure-WdcTree -Path $src
        $reason = $null
        if (-not $hasTarget) { $reason = '没有可用的目标盘' }
        elseif ($src.StartsWith($targetRoot, [StringComparison]::OrdinalIgnoreCase)) { $reason = '源路径已经在目标盘上' }
        else { $reason = Test-WdcTargetUsable -Target $tgt }
        $a = New-WdcPlanAction @{
            id = ('migrate:path:{0:D2}' -f $i); module = 'migrate'; kind = 'path'; actionId = $src
            title = ('迁移文件夹 {0} 到 {1}' -f $src, $tgt)
            detail = ('{0} · {1} 个文件 · {2} → {3}' -f (Format-WdcBytes $m.Bytes), $m.Files, $src, $tgt)
            source = $src; target = $tgt; bytes = [long]$m.Bytes; files = [int]$m.Files
            requiresAdmin = (Test-WdcNeedsAdminPath -Path $src); risk = 'low'; recommended = $false; default = $false
            available = ($null -eq $reason); reason = $reason
            note = '按你指定的路径迁移（-MigratePaths）。搬走后原路径留下目录联接。'
        }
        $actions += $a
    }
}

# ---- settings ----------------------------------------------------------------
if ($mods -contains 'settings') {
    $ss = Get-WdcStorageSenseValues
    $cur = ('01={0} 04={1} 08={2} 16={3} 256={4}' -f $ss['01'], $ss['04'], $ss['08'], $ss['16'], $ss['256'])
    $a = New-WdcPlanAction @{
        id = 'settings:storage_sense'; module = 'settings'; kind = 'storage_sense'; actionId = 'storage_sense'
        title = '开启存储感知（每月自动清理临时文件 + 回收站）'
        detail = ('当前注册表值：{0}；将写入 01=1 04=1 08=1 16=0 256=30（保留下载文件夹，不自动删除）' -f $cur)
        requiresAdmin = $false; risk = 'low'; recommended = $true; default = $true
        note = '对应 设置 → 系统 → 存储 → 存储感知。只影响当前用户。'
    }
    $actions += $a
}

# ---- summary -----------------------------------------------------------------
$avail = @($actions | Where-Object { $_.available -ne $false })
$defSel = @($avail | Where-Object { $_.default -eq $true })
$defBytes = [long]0
foreach ($a in $defSel) { $defBytes += [long]$a.bytes }
$sum = [ordered]@{
    actions = $actions.Count; available = $avail.Count; defaultSelected = $defSel.Count
    defaultReclaimBytes = $defBytes
    cleanBytes = [long](($avail | Where-Object { $_.module -eq 'clean' } | Measure-Object -Property bytes -Sum).Sum)
    migrateBytes = [long](($avail | Where-Object { $_.module -eq 'migrate' } | Measure-Object -Property bytes -Sum).Sum)
}

$plan = [ordered]@{
    schema = 1
    version = $script:WdcVersion
    createdAt = (Get-Date).ToString('o')
    diagnosisPath = (Resolve-Path -LiteralPath $DiagnosisPath).Path
    targetDrive = $target
    modules = $mods
    actions = $actions
    summary = $sum
}
$planJson = Join-Path $runDir 'plan.json'
$planMd = Join-Path $runDir 'plan.md'
Write-WdcJson -InputObject $plan -Path $planJson

# ---- markdown ----------------------------------------------------------------
$L = New-Object System.Collections.Generic.List[string]
$L.Add('# 清理与迁移计划（尚未执行）')
$L.Add('')
$L.Add(('生成时间：{0}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')))
$L.Add(('目标盘：{0}　诊断文件：{1}' -f $target, $plan.diagnosisPath))
$L.Add('')
$L.Add('> 这份计划只是清单，还没有删除或移动任何东西。确认后由 `execute.ps1` 执行。')
$L.Add('')
$L.Add(('默认勾选 **{0}** 项，预计释放 **{1}**。' -f $sum.defaultSelected, (Format-WdcBytes $sum.defaultReclaimBytes)))
$L.Add('')

function Add-PlanSection {
    param([string]$Title, $Items)
    $items = @($Items)
    if ($items.Count -eq 0) { return }
    $L.Add(('## {0}' -f $Title))
    $L.Add('')
    foreach ($a in $items) {
        $mark = ' '
        if ($a.available -ne $false -and $a.default -eq $true) { $mark = 'x' }
        $tag = ''
        if ($a.default -eq $true -and $a.available -ne $false) { $tag = '（默认勾选）' }
        if ($a.recommended -eq $true -and $a.default -ne $true) { $tag = '（建议，但默认不勾选）' }
        if ($a.risk -eq 'medium') { $tag = $tag + '（中等风险）' }
        if ($a.requiresAdmin) { $tag = $tag + '（需要管理员）' }
        $L.Add(('- [{0}] `{1}` {2}{3}' -f $mark, $a.id, $a.title, $tag))
        $L.Add(('      {0}' -f $a.detail))
        if ($a.note) { $L.Add(('      说明：{0}' -f $a.note)) }
        if ($a.available -eq $false) { $L.Add(('      不可用：{0}' -f $a.reason)) }
    }
    $L.Add('')
}

Add-PlanSection -Title '清理（永久删除，不进回收站）' -Items @($actions | Where-Object { $_.module -eq 'clean' })
Add-PlanSection -Title '迁移（搬到目标盘，原路径留下目录联接 junction）' -Items @($actions | Where-Object { $_.module -eq 'migrate' })
Add-PlanSection -Title '系统设置' -Items @($actions | Where-Object { $_.module -eq 'settings' })

if ($diag.migrations -and @($diag.migrations).Count -gt 0) {
    $L.Add('## 已经做过的迁移（本机档案记录）')
    $L.Add('')
    foreach ($m in @($diag.migrations)) { $L.Add(('- {0} → {1}（链接有效：{2}）' -f $m.source, $m.target, $m.pointsToTarget)) }
    $L.Add('')
}

$L.Add('## 怎么执行')
$L.Add('')
$L.Add('```powershell')
$L.Add('$run = (Get-Content "$env:LOCALAPPDATA\WindowsDiskCleanup\latest.txt" -Raw).Trim()')
$L.Add('# 默认勾选项：')
$L.Add('powershell -NoProfile -ExecutionPolicy Bypass -File scripts\execute.ps1 -Plan "$run\plan.json" -Select default -Yes')
$L.Add('# 只选某几项（逗号分隔 action id）：')
$L.Add('powershell -NoProfile -ExecutionPolicy Bypass -File scripts\execute.ps1 -Plan "$run\plan.json" -Select clean:nvidia_dxcache,migrate:folder:Downloads -Yes')
$L.Add('# 只预览不执行：加 -DryRun')
$L.Add('# 撤销一次迁移（搬回原处）：')
$L.Add('powershell -NoProfile -ExecutionPolicy Bypass -File scripts\undo.ps1 -RunDir $run -Yes')
$L.Add('```')
$L.Add('')
$L.Add('选择词：`default` 默认勾选；`recommended` 所有建议项；`all` 所有可用项；`none` 什么都不选；`module:clean` / `module:migrate` / `module:settings` 按模块；或直接写 action id。')
$L.Add('')
[System.IO.File]::WriteAllLines($planMd, $L, (New-Object System.Text.UTF8Encoding($false)))

Write-Host ("Plan dir : {0}" -f $runDir)
Write-Host ("Actions  : {0} total, {1} available, {2} default-selected, default reclaim {3}" -f $sum.actions, $sum.available, $sum.defaultSelected, (Format-WdcBytes $sum.defaultReclaimBytes))
Write-Host ("Files    : {0}" -f $planJson)
Write-Host ("Summary  : {0}" -f $planMd)
