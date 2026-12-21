#requires -Version 5.1
<#
undo.ps1 - undo MIGRATIONS done by execute.ps1 (move the files back and remove the junction).
Deleted files (cleanup actions) cannot be restored by this script: deletions are permanent.
Storage Sense can optionally be restored to the values recorded before execute ran.

  powershell -NoProfile -ExecutionPolicy Bypass -File undo.ps1 -RunDir <run dir> -Yes
  powershell -NoProfile -ExecutionPolicy Bypass -File undo.ps1 -Ids migrate:folder:Downloads -DryRun
  powershell -NoProfile -ExecutionPolicy Bypass -File undo.ps1 -UndoStorageSense -Yes
#>
[CmdletBinding()]
param(
    [string]$RunDir,
    [string[]]$Ids,
    [switch]$Yes,
    [switch]$DryRun,
    [switch]$UndoStorageSense
)

$ErrorActionPreference = 'Continue'
$ConfirmPreference = 'None'
. (Join-Path $PSScriptRoot 'common.ps1')
. (Join-Path $PSScriptRoot 'actions.ps1')

if (-not $RunDir) { $RunDir = Get-WdcLatestRunDir }
if (-not $RunDir -or -not (Test-Path -LiteralPath $RunDir)) { Write-Host 'Run directory not found. Pass -RunDir.'; exit 2 }
$RunDir = (Resolve-Path -LiteralPath $RunDir).Path
$resultPath = Join-Path $RunDir 'result.json'
$planPath = Join-Path $RunDir 'plan.json'
if (-not (Test-Path -LiteralPath $resultPath)) { Write-Host ("result.json not found in {0}" -f $RunDir); exit 2 }
$result = Read-WdcJson -Path $resultPath
$plan = $null
if (Test-Path -LiteralPath $planPath) { try { $plan = Read-WdcJson -Path $planPath } catch { } }

$planById = @{}
if ($plan) { foreach ($a in @($plan.actions)) { $planById[[string]$a.id] = $a } }

$cands = @()
foreach ($r in @($result.actions)) {
    if ([string]$r.status -ne 'done') { continue }
    if (@('folder', 'appdata', 'program', 'path') -notcontains [string]$r.kind) { continue }
    if ($Ids -and $Ids.Count -gt 0) {
        $hit = $false
        foreach ($t in $Ids) { foreach ($tok in ([string]$t -split '[,\s]+' | Where-Object { $_ })) { if ($tok -eq $r.id) { $hit = $true } } }
        if (-not $hit) { continue }
    }
    $cands += $r
}

$undoResults = @()
$logFile = Join-Path $RunDir 'undo.log'

if ($cands.Count -eq 0 -and -not $UndoStorageSense) {
    Write-Host 'No completed migration found in result.json (nothing to undo).'
    exit 0
}

if (-not $DryRun -and -not $Yes) {
    Write-Host ("Will move {0} migrated folder(s) back to their original paths:" -f $cands.Count)
    foreach ($r in $cands) {
        $a = $planById[[string]$r.id]
        if ($a) { Write-Host ("  - {0}: {1} -> {2}" -f $r.id, $a.target, $a.source) }
    }
    $ans = Read-Host 'Proceed? [y/N]'
    if ($ans -notmatch '^(y|yes)$') { Write-Host 'Cancelled.'; exit 0 }
}

$startedAt = (Get-Date).ToString('o')
Write-WdcLog ("undo start: dryRun={0} candidates={1}" -f $DryRun, $cands.Count) $logFile

foreach ($r in $cands) {
    $a = $planById[[string]$r.id]
    $res = [ordered]@{ id = [string]$r.id; kind = [string]$r.kind; title = [string]$r.title; status = 'failed'; movedBytes = [long]0; message = ''; source = $null; target = $null }
    if (-not $a) { $res.message = 'plan action not found'; $undoResults += [pscustomobject]$res; continue }
    $src = [string]$a.source; $tgt = [string]$a.target
    $res.source = $src; $res.target = $tgt
    try {
        if (-not (Test-WdcLinkPointsTo -Link $src -Target $tgt)) {
            $res.status = 'skipped'; $res.message = 'source is not a junction pointing to the recorded target; nothing changed'
            $undoResults += [pscustomobject]$res; continue
        }
        if (-not (Test-Path -LiteralPath $tgt -PathType Container)) {
            $res.status = 'failed'; $res.message = 'target folder no longer exists'
            $undoResults += [pscustomobject]$res; continue
        }
        $tm = Measure-WdcTree -Path $tgt
        $reparse = @(Find-WdcReparsePoints -Path $tgt)
        if ($DryRun) {
            $res.status = 'dry-run'; $res.movedBytes = [long]$tm.Bytes
            $res.message = ("would move {0} files ({1}) from {2} back to {3}" -f $tm.Files, (Format-WdcBytes $tm.Bytes), $tgt, $src)
            $undoResults += [pscustomobject]$res; continue
        }
        # remove the junction only (cmd rmdir does not touch the target)
        & cmd.exe /c ('rmdir "{0}"' -f $src) 2>&1 | Out-Null
        if (Test-Path -LiteralPath $src) {
            $res.status = 'failed'; $res.message = 'could not remove the junction at the original path'
            $undoResults += [pscustomobject]$res; continue
        }
        New-Item -ItemType Directory -Path $src -Force | Out-Null
        $out = & robocopy.exe $tgt $src /E /MOVE /XJ /R:1 /W:1 /NFL /NDL /NP /NJH /NJS /MT:8 2>&1
        $rc = $LASTEXITCODE
        Write-WdcLog ("undo robocopy {0} -> {1} rc={2}" -f $tgt, $src, $rc) $logFile
        $left = Measure-WdcTree -Path $tgt
        $now = Measure-WdcTree -Path $src
        if ($rc -lt 8 -and $left.Files -eq 0) {
            # Recreate the junctions that robocopy /XJ skipped, at their original relative paths.
            foreach ($rp in $reparse) {
                $sp = Join-Path $src $rp.Rel
                if (-not (Test-Path -LiteralPath $sp)) {
                    $spp = Split-Path -Parent $sp
                    if ($spp -and -not (Test-Path -LiteralPath $spp)) { New-Item -ItemType Directory -Path $spp -Force | Out-Null }
                    & cmd.exe /c ('mklink /J "{0}" "{1}"' -f $sp, $rp.Target) 2>&1 | Out-Null
                }
            }
            # target is now empty (or only empty dirs): remove the empty tree
            if (Test-Path -LiteralPath $tgt) {
                & cmd.exe /c ('rd /s /q "{0}"' -f $tgt) 2>&1 | Out-Null
            }
            if ($a.kind -eq 'folder' -and $a.guid) {
                $hr = Set-WdcKnownFolderApi -Guid $a.guid -Path $src
                if ($a.regValue) { Set-WdcKnownFolderRegistry -RegValue $a.regValue -Path $src }
                $res.message = ("moved {0} files ({1}) back; known folder restored hr={2}" -f $now.Files, (Format-WdcBytes $now.Bytes), $hr)
            } else {
                $res.message = ("moved {0} files ({1}) back" -f $now.Files, (Format-WdcBytes $now.Bytes))
            }
            $res.status = 'done'; $res.movedBytes = [long]$now.Bytes
            try {
                $prof = Get-WdcProfile
                $prof.migrations = @($prof.migrations | Where-Object { $_.source -ne $src })
                Save-WdcProfile -Profile $prof
            } catch { }
        } else {
            # partial: try to restore the junction so the data stays reachable at the original path
            $srcEmpty = @(Get-ChildItem -LiteralPath $src -Force -ErrorAction SilentlyContinue).Count
            if ($srcEmpty -eq 0) {
                try { Remove-Item -LiteralPath $src -Force -Confirm:$false -ErrorAction Stop } catch { & cmd.exe /c ('rd "{0}"' -f $src) 2>&1 | Out-Null }
                & cmd.exe /c ('mklink /J "{0}" "{1}"' -f $src, $tgt) 2>&1 | Out-Null
            }
            $res.status = 'failed'
            $res.message = ("rollback incomplete (robocopy rc={0}); {1} file(s) remain in {2}. The junction was restored if possible." -f $rc, $left.Files, $tgt)
        }
    } catch {
        $res.status = 'failed'; $res.message = $_.Exception.Message
    }
    $undoResults += [pscustomobject]$res
    Write-Host ("  {0}: {1} - {2}" -f $res.id, $res.status, $res.message)
}

# ---- optional: restore Storage Sense to the values seen before execute ----------
if ($UndoStorageSense) {
    $ss = @($result.actions | Where-Object { $_.kind -eq 'storage_sense' -and $_.status -eq 'done' })
    if ($ss.Count -gt 0 -and $ss[0].details -and $ss[0].details.Before) {
        $before = $ss[0].details.Before
        $key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\StorageSense\Parameters\StoragePolicy'
        if ($DryRun) {
            Write-Host ("[dry-run] would restore Storage Sense values: 01={0} 04={1} 08={2} 16={3} 256={4}" -f $before.'01', $before.'04', $before.'08', $before.'16', $before.'256')
        } else {
            try {
                if (Test-Path -LiteralPath $key) {
                    foreach ($n in '01', '04', '08', '16', '256') {
                        $v = $before.$n
                        if ($null -ne $v) { New-ItemProperty -LiteralPath $key -Name $n -Value ([int]$v) -PropertyType DWord -Force -ErrorAction Stop | Out-Null }
                    }
                    $after = Get-WdcStorageSenseValues
                    Write-Host ("Storage Sense restored: 01={0} 04={1} 08={2} 16={3} 256={4}" -f $after['01'], $after['04'], $after['08'], $after['16'], $after['256'])
                }
            } catch { Write-Host ("Storage Sense restore failed: " + $_.Exception.Message) }
        }
    } else {
        Write-Host 'No Storage Sense change recorded in this run; nothing to restore.'
    }
}

if (-not $DryRun) {
    $payload = [ordered]@{ schema = 1; version = $script:WdcVersion; runDir = $RunDir; startedAt = $startedAt; finishedAt = (Get-Date).ToString('o'); dryRun = $false; actions = @($undoResults) }
    Write-WdcJson -InputObject $payload -Path (Join-Path $RunDir 'undo-result.json')
    Write-WdcLog ("undo end: actions={0}" -f $undoResults.Count) $logFile
    Write-Host ("Undo result: {0}" -f (Join-Path $RunDir 'undo-result.json'))
}
exit 0
