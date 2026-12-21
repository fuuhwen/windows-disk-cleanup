#requires -Version 5.1
# actions.ps1 - mutating operations used by execute.ps1 / undo.ps1.
# Source is ASCII-only on purpose (Windows PowerShell 5.1).

$ErrorActionPreference = 'Continue'

# ---------------------------------------------------------------------------
# cleanup: delete the contents of a directory, best effort (files in use are skipped)
# ---------------------------------------------------------------------------
function Clear-WdcDirectoryContents {
    param([string]$Path, [string]$LogFile, [switch]$DryRun)
    $r = [ordered]@{ Status = 'failed'; FreedBytes = [long]0; LeftoverBytes = [long]0; Removed = 0; Message = ''; Errors = @() }
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        $r.Status = 'skipped'; $r.Message = 'path not found'; return [pscustomobject]$r
    }
    $before = Measure-WdcTree -Path $Path
    if ($DryRun) {
        $r.Status = 'dry-run'; $r.FreedBytes = $before.Bytes
        $r.Message = ("would delete contents of {0} ({1} files, {2})" -f $Path, $before.Files, (Format-WdcBytes $before.Bytes))
        return [pscustomobject]$r
    }
    $items = @(Get-ChildItem -LiteralPath $Path -Force -ErrorAction SilentlyContinue)
    foreach ($it in $items) {
        try {
            if ($it.PSIsContainer -and (Test-WdcReparse $it.FullName)) {
                # never recurse into a junction/symlink: delete the link itself
                [System.IO.Directory]::Delete($it.FullName)
            } else {
                Remove-Item -LiteralPath $it.FullName -Recurse -Force -Confirm:$false -ErrorAction Stop
            }
            $r.Removed++
        } catch {
            if ($r.Errors.Count -lt 8) { $r.Errors += ("{0}: {1}" -f $it.Name, $_.Exception.Message) }
        }
    }
    $after = Measure-WdcTree -Path $Path
    $r.FreedBytes = [long][Math]::Max(0, ($before.Bytes - $after.Bytes))
    $r.LeftoverBytes = [long]$after.Bytes
    if ($after.Files -eq 0 -and $after.Bytes -eq 0) {
        $r.Status = 'done'; $r.Message = ("deleted {0} file(s), freed {1}" -f $before.Files, (Format-WdcBytes $r.FreedBytes))
    } elseif ($r.FreedBytes -gt 0) {
        $r.Status = 'partial'
        $r.Message = ("freed {0}; {1} file(s) ({2}) remain (in use or access denied)" -f (Format-WdcBytes $r.FreedBytes), $after.Files, (Format-WdcBytes $after.Bytes))
    } else {
        $r.Status = 'failed'; $r.Message = 'nothing could be deleted (files in use or access denied)'
    }
    return [pscustomobject]$r
}

# ---------------------------------------------------------------------------
# cleanup: delete files matching a glob inside one directory (thumbcache_*.db)
# ---------------------------------------------------------------------------
function Clear-WdcGlobFiles {
    param([string]$Path, [string]$Filter, [string]$LogFile, [switch]$DryRun)
    $r = [ordered]@{ Status = 'failed'; FreedBytes = [long]0; LeftoverBytes = [long]0; Removed = 0; Message = ''; Errors = @() }
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        $r.Status = 'skipped'; $r.Message = 'path not found'; return [pscustomobject]$r
    }
    $files = @(Get-ChildItem -LiteralPath $Path -Filter $Filter -File -Force -ErrorAction SilentlyContinue)
    $total = [long]0
    foreach ($f in $files) { $total += $f.Length }
    if ($files.Count -eq 0) { $r.Status = 'skipped'; $r.Message = 'no matching files'; return [pscustomobject]$r }
    if ($DryRun) {
        $r.Status = 'dry-run'; $r.FreedBytes = $total
        $r.Message = ("would delete {0} matching file(s) ({1})" -f $files.Count, (Format-WdcBytes $total))
        return [pscustomobject]$r
    }
    $freed = [long]0
    foreach ($f in $files) {
        try { Remove-Item -LiteralPath $f.FullName -Force -Confirm:$false -ErrorAction Stop; $freed += $f.Length; $r.Removed++ }
        catch { if ($r.Errors.Count -lt 8) { $r.Errors += ("{0}: {1}" -f $f.Name, $_.Exception.Message) } }
    }
    $r.FreedBytes = $freed
    $r.LeftoverBytes = [long][Math]::Max(0, ($total - $freed))
    if ($r.Removed -eq $files.Count) { $r.Status = 'done'; $r.Message = ("deleted {0} file(s), freed {1}" -f $r.Removed, (Format-WdcBytes $freed)) }
    elseif ($r.Removed -gt 0) { $r.Status = 'partial'; $r.Message = ("freed {0}; {1} file(s) remain (in use)" -f (Format-WdcBytes $freed), ($files.Count - $r.Removed)) }
    else { $r.Status = 'failed'; $r.Message = 'nothing could be deleted (files in use)' }
    return [pscustomobject]$r
}

# ---------------------------------------------------------------------------
# cleanup: empty the Recycle Bin
# ---------------------------------------------------------------------------
function Clear-WdcRecycleBin {
    param([string]$LogFile, [switch]$DryRun)
    $r = [ordered]@{ Status = 'failed'; FreedBytes = [long]0; LeftoverBytes = [long]0; Removed = 0; Message = ''; Errors = @() }
    $before = Get-WdcRecycleBinInfo
    if ($before.Items -le 0) { $r.Status = 'skipped'; $r.Message = 'Recycle Bin is already empty'; return [pscustomobject]$r }
    if ($DryRun) {
        $r.Status = 'dry-run'; $r.FreedBytes = [long]$before.Bytes
        $r.Message = ("would permanently remove {0} item(s) ({1}) from the Recycle Bin" -f $before.Items, (Format-WdcBytes $before.Bytes))
        return [pscustomobject]$r
    }
    try {
        Clear-RecycleBin -Force -Confirm:$false -ErrorAction Stop
    } catch {
        $r.Errors += $_.Exception.Message
    }
    $after = Get-WdcRecycleBinInfo
    $r.FreedBytes = [long][Math]::Max(0, ($before.Bytes - $after.Bytes))
    $r.LeftoverBytes = [long]$after.Bytes
    if ($after.Items -le 0) { $r.Status = 'done'; $r.Message = ("emptied the Recycle Bin, freed {0}" -f (Format-WdcBytes $r.FreedBytes)) }
    elseif ($r.FreedBytes -gt 0) { $r.Status = 'partial'; $r.Message = ("freed {0}; {1} item(s) remain" -f (Format-WdcBytes $r.FreedBytes), $after.Items) }
    else { $r.Status = 'failed'; $r.Message = 'could not empty the Recycle Bin' }
    return [pscustomobject]$r
}

# ---------------------------------------------------------------------------
# cleanup: delete a protected system tree (Windows.old and friends) as admin.
# Recipe learned from real runs:
#   takeown -> icacls grant Administrators -> clear attributes ->
#   robocopy empty dir /MIR -> rd empty root (PowerShell attribute edits can
#   fail on files with protected ACLs even after a bulk icacls grant).
# ---------------------------------------------------------------------------
function Remove-WdcProtectedTree {
    param([string]$Path, [string]$LogFile, [switch]$DryRun)
    $r = [ordered]@{ Status = 'failed'; FreedBytes = [long]0; LeftoverBytes = [long]0; Message = ''; Errors = @() }
    if (-not (Test-Path -LiteralPath $Path)) { $r.Status = 'skipped'; $r.Message = 'path not found'; return [pscustomobject]$r }
    if (Test-WdcReparse $Path) { $r.Status = 'failed'; $r.Message = 'path is a reparse point; refusing to delete'; return [pscustomobject]$r }
    $before = Measure-WdcTree -Path $Path
    if ($DryRun) {
        $r.Status = 'dry-run'; $r.FreedBytes = $before.Bytes
        $r.Message = ("would delete {0} ({1} files, {2}) with takeown/icacls/robocopy purge" -f $Path, $before.Files, (Format-WdcBytes $before.Bytes))
        return [pscustomobject]$r
    }
    Write-WdcLog ("protected tree delete start: {0} (files={1}, bytes={2})" -f $Path, $before.Files, $before.Bytes) $LogFile
    try { & takeown.exe /F $Path /R /A /D Y 2>&1 | Out-Null; Write-WdcLog ("takeown rc=$LASTEXITCODE") $LogFile } catch { Write-WdcLog ("takeown exception: " + $_.Exception.Message) $LogFile }
    try { & icacls.exe $Path /grant '*S-1-5-32-544:(OI)(CI)F' /T /C /Q 2>&1 | Out-Null; Write-WdcLog ("icacls bulk grant rc=$LASTEXITCODE") $LogFile } catch { Write-WdcLog ("icacls exception: " + $_.Exception.Message) $LogFile }
    $ok = 0; $fail = 0
    Get-ChildItem -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue | ForEach-Object {
        try { $_.Attributes = [System.IO.FileAttributes]::Normal; $ok++ } catch { $fail++ }
    }
    Write-WdcLog ("attributes cleared ok=$ok fail=$fail") $LogFile

    $purge = {
        param([string]$Target)
        $empty = Join-Path $env:TEMP ('wdc-empty-' + [guid]::NewGuid().ToString('N'))
        try {
            New-Item -ItemType Directory -Path $empty -Force | Out-Null
            $o = & robocopy.exe $empty $Target /MIR /R:1 /W:1 /NFL /NDL /NP /NJH /NJS /MT:8 2>&1
            $rc = $LASTEXITCODE
            Write-WdcLog ("robocopy purge rc=$rc") $LogFile
            return $rc
        } finally {
            try { Remove-Item -LiteralPath $empty -Recurse -Force -ErrorAction SilentlyContinue } catch { }
        }
    }
    try { & $purge $Path } catch { Write-WdcLog ("purge exception: " + $_.Exception.Message) $LogFile }

    if (Test-Path -LiteralPath $Path) {
        $left = @(Get-ChildItem -LiteralPath $Path -Force -ErrorAction SilentlyContinue)
        if ($left.Count -eq 0) {
            & cmd.exe /c ('rd "{0}"' -f $Path) 2>&1 | Out-Null
            Write-WdcLog ("rd empty root rc=$LASTEXITCODE") $LogFile
        }
    }
    # Second chance: explicit per-item grant on a sample, attrib, purge again.
    if (Test-Path -LiteralPath $Path) {
        $left2 = @(Get-ChildItem -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue)
        if ($left2.Count -gt 0) {
            Write-WdcLog ("second chance on {0} leftover item(s)" -f $left2.Count) $LogFile
            foreach ($it in @($left2 | Select-Object -First 100)) {
                try { & icacls.exe $it.FullName /grant '*S-1-5-32-544:F' /C /Q 2>&1 | Out-Null } catch { }
            }
            try { & attrib.exe -R -S -H ($Path + '\*') /S /D 2>&1 | Out-Null } catch { }
            try { & $purge $Path } catch { }
            if (Test-Path -LiteralPath $Path) {
                $left3 = @(Get-ChildItem -LiteralPath $Path -Force -ErrorAction SilentlyContinue)
                if ($left3.Count -eq 0) { & cmd.exe /c ('rd "{0}"' -f $Path) 2>&1 | Out-Null; Write-WdcLog ("rd empty root rc=$LASTEXITCODE") $LogFile }
            }
        }
    }
    $after = Measure-WdcTree -Path $Path
    $r.LeftoverBytes = [long]$after.Bytes
    if (-not (Test-Path -LiteralPath $Path)) {
        $r.Status = 'done'; $r.FreedBytes = $before.Bytes; $r.Message = ("deleted {0}, freed {1}" -f $Path, (Format-WdcBytes $before.Bytes))
    } elseif ($after.Files -eq 0 -and $after.Bytes -eq 0) {
        $r.Status = 'partial'; $r.FreedBytes = $before.Bytes; $r.Message = 'all files deleted but the empty root folder remains (access denied)'
    } elseif ($after.Bytes -lt $before.Bytes) {
        $r.Status = 'partial'; $r.FreedBytes = [long][Math]::Max(0, ($before.Bytes - $after.Bytes))
        $r.Message = ("freed {0}; {1} file(s) ({2}) remain" -f (Format-WdcBytes $r.FreedBytes), $after.Files, (Format-WdcBytes $after.Bytes))
    } else {
        $r.Status = 'failed'; $r.Message = 'could not delete the tree (access denied or files in use)'
    }
    Write-WdcLog ("protected tree delete end: status={0} freed={1} msg={2}" -f $r.Status, $r.FreedBytes, $r.Message) $LogFile
    return [pscustomobject]$r
}

# ---------------------------------------------------------------------------
# migration: move a directory to another volume and leave a junction behind.
# All-or-nothing: on failure it tries to move the files back.
# ---------------------------------------------------------------------------
function Invoke-WdcMigrateDir {
    param([string]$Source, [string]$Target, [string]$LogFile, [switch]$DryRun)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $r = [ordered]@{ Success = $false; Status = 'failed'; Message = ''; BytesMoved = [long]0; FilesMoved = 0; Reparse = @(); RobocopyExit = $null; DurationSec = 0 }
    $finish = { $r.DurationSec = [math]::Round($sw.Elapsed.TotalSeconds, 1); return [pscustomobject]$r }

    try {
        $Source = [System.IO.Path]::GetFullPath($Source).TrimEnd('\')
        $Target = [System.IO.Path]::GetFullPath($Target).TrimEnd('\')
        if (-not (Test-Path -LiteralPath $Source -PathType Container)) { $r.Message = 'source directory not found'; return (& $finish) }
        $srcItem = Get-Item -LiteralPath $Source -Force -ErrorAction Stop
        if ($srcItem.LinkType -or (Test-WdcReparse $Source)) {
            $r.Status = 'skipped'
            $r.Message = ("source is already a link ({0}) -> {1}" -f $srcItem.LinkType, (Get-WdcLinkTarget $Source))
            return (& $finish)
        }
        if ($Target.Length -lt 3) { $r.Message = 'invalid target path'; return (& $finish) }
        if ($Target.Equals($Source, [StringComparison]::OrdinalIgnoreCase)) { $r.Message = 'target equals source'; return (& $finish) }
        if ($Target.StartsWith($Source + '\', [StringComparison]::OrdinalIgnoreCase)) { $r.Message = 'target is inside source'; return (& $finish) }
        if (($Source + '\').StartsWith($Target + '\', [StringComparison]::OrdinalIgnoreCase)) { $r.Message = 'source is inside target'; return (& $finish) }
        $tgtRoot = [System.IO.Path]::GetPathRoot($Target)
        if (-not (Test-Path -LiteralPath $tgtRoot)) { $r.Message = "target drive $tgtRoot not found"; return (& $finish) }
        if (Test-Path -LiteralPath $Target) {
            if (Test-WdcReparse $Target) { $r.Message = 'target exists and is a link'; return (& $finish) }
            $ti = Get-Item -LiteralPath $Target -Force
            if (-not $ti.PSIsContainer) { $r.Message = 'target exists and is a file'; return (& $finish) }
            $existing = @(Get-ChildItem -LiteralPath $Target -Force -ErrorAction SilentlyContinue)
            if ($existing.Count -gt 0) { $r.Message = ("target exists and is not empty ({0} items)" -f $existing.Count); return (& $finish) }
        }
        $reparse = @(Find-WdcReparsePoints -Path $Source)
        $bad = @($reparse | Where-Object { $_.LinkType -ne 'Junction' })
        if ($bad.Count -gt 0) {
            $names = ($bad | Select-Object -First 3 | ForEach-Object { $_.Rel }) -join ', '
            $r.Message = ("source contains {0} symlink/reparse entries that are not directory junctions: {1}" -f $bad.Count, $names)
            return (& $finish)
        }
        $before = Measure-WdcTree -Path $Source
        $di = New-Object System.IO.DriveInfo($tgtRoot)
        $need = $before.Bytes + 268435456
        if ($di.AvailableFreeSpace -lt $need) {
            $r.Message = ("not enough free space on {0}: need {1}, available {2}" -f $tgtRoot, (Format-WdcBytes $need), (Format-WdcBytes $di.AvailableFreeSpace))
            return (& $finish)
        }
        if ($DryRun) {
            $r.Success = $true; $r.Status = 'dry-run'; $r.BytesMoved = $before.Bytes; $r.FilesMoved = $before.Files
            $r.Message = ("would move {0} files ({1}) to {2} and create a junction" -f $before.Files, (Format-WdcBytes $before.Bytes), $Target)
            return (& $finish)
        }
        Write-WdcLog ("migrate start: {0} -> {1} (files={2} bytes={3})" -f $Source, $Target, $before.Files, $before.Bytes) $LogFile
        $parent = Split-Path -Parent $Target
        if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
        $out = & robocopy.exe $Source $Target /E /MOVE /XJ /R:1 /W:1 /NFL /NDL /NP /NJH /NJS /MT:8 2>&1
        $rc = $LASTEXITCODE
        $r.RobocopyExit = $rc
        Write-WdcLog ("robocopy /MOVE rc=$rc") $LogFile

        # Drop leftover junctions that /XJ deliberately skipped, then retry any locked leftovers.
        $leftover = @()
        if (Test-Path -LiteralPath $Source) { $leftover = @(Get-ChildItem -LiteralPath $Source -Force -ErrorAction SilentlyContinue) }
        if ($leftover.Count -gt 0) {
            foreach ($rp in $reparse) {
                $sp = Join-Path $Source $rp.Rel
                if (Test-Path -LiteralPath $sp) {
                    $li = $null
                    try { $li = Get-Item -LiteralPath $sp -Force -ErrorAction Stop } catch { }
                    if ($li -and $li.LinkType) { try { & cmd.exe /c ('rmdir "{0}"' -f $sp) 2>&1 | Out-Null } catch { } }
                }
            }
            if (Test-Path -LiteralPath $Source) {
                $leftover = @(Get-ChildItem -LiteralPath $Source -Force -ErrorAction SilentlyContinue)
                if ($leftover.Count -gt 0) {
                    foreach ($li in $leftover) {
                        try { Remove-Item -LiteralPath $li.FullName -Recurse -Force -Confirm:$false -ErrorAction Stop } catch { }
                    }
                    $leftover = @(Get-ChildItem -LiteralPath $Source -Force -ErrorAction SilentlyContinue)
                }
            }
        }

        $moved = $false
        if ($rc -lt 8 -and $leftover.Count -eq 0) {
            if (Test-Path -LiteralPath $Source) {
                try { Remove-Item -LiteralPath $Source -Force -Confirm:$false -ErrorAction Stop } catch { & cmd.exe /c ('rd "{0}"' -f $Source) 2>&1 | Out-Null }
            }
            if (-not (Test-Path -LiteralPath $Source)) {
                foreach ($rp in $reparse) {
                    $tp = Join-Path $Target $rp.Rel
                    if (-not (Test-Path -LiteralPath $tp)) {
                        $tpp = Split-Path -Parent $tp
                        if ($tpp -and -not (Test-Path -LiteralPath $tpp)) { New-Item -ItemType Directory -Path $tpp -Force | Out-Null }
                        & cmd.exe /c ('mklink /J "{0}" "{1}"' -f $tp, $rp.Target) 2>&1 | Out-Null
                    }
                }
                $after = Measure-WdcTree -Path $Target
                $mismatch = ($after.Files -ne $before.Files) -or ($after.Bytes -ne $before.Bytes)
                if (-not $mismatch) {
                    & cmd.exe /c ('mklink /J "{0}" "{1}"' -f $Source, $Target) 2>&1 | Out-Null
                    if (Test-WdcLinkPointsTo -Link $Source -Target $Target) {
                        $r.Success = $true; $r.Status = 'done'; $r.BytesMoved = $before.Bytes; $r.FilesMoved = $before.Files
                        $r.Reparse = $reparse
                        $r.Message = ("moved {0} files ({1}) and created a junction" -f $before.Files, (Format-WdcBytes $before.Bytes))
                        Write-WdcLog $r.Message $LogFile
                        return (& $finish)
                    } else {
                        $r.Message = 'junction creation failed after the files were moved'
                    }
                } else {
                    $r.Message = ("post-move verification mismatch: source files={0} bytes={1}; target files={2} bytes={3}" -f $before.Files, $before.Bytes, $after.Files, $after.Bytes)
                }
            } else {
                $r.Message = 'source directory could not be removed after moving its contents'
            }
        } else {
            if ($rc -ge 8) { $r.Message = ("robocopy reported errors (exit {0})" -f $rc) }
            else { $r.Message = ("{0} item(s) could not be moved (files in use?)" -f $leftover.Count) }
        }

        if (-not $moved) {
            # Roll back: move whatever reached the target back to the source.
            Write-WdcLog ("migrate failed: {0}; attempting rollback" -f $r.Message) $LogFile
            if (Test-Path -LiteralPath $Target) {
                foreach ($rp in $reparse) {
                    $tp = Join-Path $Target $rp.Rel
                    if (Test-Path -LiteralPath $tp) {
                        $li2 = $null
                        try { $li2 = Get-Item -LiteralPath $tp -Force -ErrorAction Stop } catch { }
                        if ($li2 -and $li2.LinkType) { & cmd.exe /c ('rmdir "{0}"' -f $tp) 2>&1 | Out-Null }
                    }
                }
                if (-not (Test-Path -LiteralPath $Source)) { New-Item -ItemType Directory -Path $Source -Force | Out-Null }
                $rb = & robocopy.exe $Target $Source /E /MOVE /XJ /R:1 /W:1 /NFL /NDL /NP /NJH /NJS /MT:8 2>&1
                $rbrc = $LASTEXITCODE
                foreach ($rp in $reparse) {
                    $sp = Join-Path $Source $rp.Rel
                    if (-not (Test-Path -LiteralPath $sp)) {
                        $spp = Split-Path -Parent $sp
                        if ($spp -and -not (Test-Path -LiteralPath $spp)) { New-Item -ItemType Directory -Path $spp -Force | Out-Null }
                        & cmd.exe /c ('mklink /J "{0}" "{1}"' -f $sp, $rp.Target) 2>&1 | Out-Null
                    }
                }
                $r.Message = $r.Message + ("; rollback robocopy rc={0}" -f $rbrc)
                Write-WdcLog ("rollback rc=$rbrc") $LogFile
            }
            $r.Status = 'failed'
            return (& $finish)
        }
    } catch {
        $r.Status = 'failed'
        $r.Message = $_.Exception.Message
        return (& $finish)
    }
}

# ---------------------------------------------------------------------------
# settings: Storage Sense (current user, no admin needed)
# ---------------------------------------------------------------------------
function Get-WdcStorageSenseValues {
    $key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\StorageSense\Parameters\StoragePolicy'
    $vals = @{}
    if (Test-Path -LiteralPath $key) {
        $p = Get-ItemProperty -LiteralPath $key -ErrorAction SilentlyContinue
        foreach ($n in '01', '04', '08', '16', '256') {
            $v = $null
            try { $v = $p.$n } catch { }
            $vals[$n] = $v
        }
    }
    return $vals
}

function Set-WdcStorageSense {
    param([switch]$DryRun)
    $key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\StorageSense\Parameters\StoragePolicy'
    $want = [ordered]@{ '01' = 1; '04' = 1; '08' = 1; '16' = 0; '256' = 30 }
    $before = Get-WdcStorageSenseValues
    if ($DryRun) {
        return [pscustomobject]@{ Success = $true; Status = 'dry-run'; Message = 'would enable Storage Sense: monthly, delete temp files + recycle bin, never delete Downloads'; Before = $before; After = $before }
    }
    try {
        if (-not (Test-Path -LiteralPath $key)) { New-Item -Path $key -Force | Out-Null }
        foreach ($k in $want.Keys) {
            New-ItemProperty -LiteralPath $key -Name $k -Value $want[$k] -PropertyType DWord -Force -ErrorAction Stop | Out-Null
        }
        $after = Get-WdcStorageSenseValues
        $ok = $true
        foreach ($k in $want.Keys) { if ([int]$after[$k] -ne [int]$want[$k]) { $ok = $false } }
        if ($ok) { return [pscustomobject]@{ Success = $true; Status = 'done'; Message = 'Storage Sense enabled: monthly, temp files + recycle bin, Downloads untouched'; Before = $before; After = $after } }
        return [pscustomobject]@{ Success = $false; Status = 'failed'; Message = 'Storage Sense values did not read back as written'; Before = $before; After = $after }
    } catch {
        return [pscustomobject]@{ Success = $false; Status = 'failed'; Message = $_.Exception.Message; Before = $before; After = $before }
    }
}

# ---------------------------------------------------------------------------
# cleanup: delete one empty top-level directory (only if truly empty)
# ---------------------------------------------------------------------------
function Remove-WdcEmptyDir {
    param([string]$Path, [string]$LogFile, [switch]$DryRun)
    $r = [ordered]@{ Status = 'failed'; FreedBytes = [long]0; Message = ''; Errors = @() }
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { $r.Status = 'skipped'; $r.Message = 'path not found'; return [pscustomobject]$r }
    if (Test-WdcReparse $Path) { $r.Status = 'failed'; $r.Message = 'path is a reparse point; refusing to delete'; return [pscustomobject]$r }
    $m = Measure-WdcTree -Path $Path
    if ($m.Files -ne 0 -or $m.Dirs -ne 0) { $r.Status = 'skipped'; $r.Message = 'directory is not empty; refusing to delete'; return [pscustomobject]$r }
    if ($DryRun) { $r.Status = 'dry-run'; $r.Message = ("would delete empty directory {0}" -f $Path); return [pscustomobject]$r }
    try {
        Remove-Item -LiteralPath $Path -Force -Confirm:$false -ErrorAction Stop
        $r.Status = 'done'; $r.Message = ("deleted empty directory {0}" -f $Path)
    } catch {
        & cmd.exe /c ('rd "{0}"' -f $Path) 2>&1 | Out-Null
        if (-not (Test-Path -LiteralPath $Path)) { $r.Status = 'done'; $r.Message = ("deleted empty directory {0}" -f $Path) }
        else { $r.Status = 'failed'; $r.Message = $_.Exception.Message }
    }
    return [pscustomobject]$r
}

# ---------------------------------------------------------------------------
# runner: execute one plan action object (used by execute.ps1 main and by the
# elevated worker). Returns a result object suitable for result.json.
# ---------------------------------------------------------------------------
function Invoke-WdcPlanAction {
    param($Action, [string]$LogFile, [switch]$DryRun)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $res = [ordered]@{
        id = [string]$Action.id; module = [string]$Action.module; kind = [string]$Action.kind; title = [string]$Action.title
        status = 'failed'; freedBytes = [long]0; movedBytes = [long]0; message = ''; details = $null
        startedAt = (Get-Date).ToString('o'); endedAt = $null; durationSec = 0
    }
    try {
        switch ([string]$Action.kind) {
            'dir_tree' {
                $r = Remove-WdcProtectedTree -Path $Action.source -LogFile $LogFile -DryRun:$DryRun
                $res.status = $r.Status; $res.freedBytes = [long]$r.FreedBytes; $res.message = $r.Message; $res.details = $r
            }
            'contents' {
                $r = Clear-WdcDirectoryContents -Path $Action.source -LogFile $LogFile -DryRun:$DryRun
                $res.status = $r.Status; $res.freedBytes = [long]$r.FreedBytes; $res.message = $r.Message; $res.details = $r
            }
            'files_glob' {
                $r = Clear-WdcGlobFiles -Path $Action.source -Filter $Action.filter -LogFile $LogFile -DryRun:$DryRun
                $res.status = $r.Status; $res.freedBytes = [long]$r.FreedBytes; $res.message = $r.Message; $res.details = $r
            }
            'recyclebin' {
                $r = Clear-WdcRecycleBin -LogFile $LogFile -DryRun:$DryRun
                $res.status = $r.Status; $res.freedBytes = [long]$r.FreedBytes; $res.message = $r.Message; $res.details = $r
            }
            'empty_dir' {
                $r = Remove-WdcEmptyDir -Path $Action.source -LogFile $LogFile -DryRun:$DryRun
                $res.status = $r.Status; $res.message = $r.Message; $res.details = $r
            }
            'folder' {
                $r = Invoke-WdcMigrateDir -Source $Action.source -Target $Action.target -LogFile $LogFile -DryRun:$DryRun
                $res.status = $r.Status; $res.movedBytes = [long]$r.BytesMoved; $res.message = $r.Message; $res.details = $r
                if ($r.Success -and -not $DryRun -and $Action.guid) {
                    $hr = Set-WdcKnownFolderApi -Guid $Action.guid -Path $Action.target
                    if ($Action.regValue) { Set-WdcKnownFolderRegistry -RegValue $Action.regValue -Path $Action.target }
                    $actual = Get-WdcKnownFolderActual -Guid $Action.guid
                    $res.message = $res.message + ("; known folder updated hr={0} actual={1}" -f $hr, $actual)
                }
            }
            'appdata' {
                $r = Invoke-WdcMigrateDir -Source $Action.source -Target $Action.target -LogFile $LogFile -DryRun:$DryRun
                $res.status = $r.Status; $res.movedBytes = [long]$r.BytesMoved; $res.message = $r.Message; $res.details = $r
            }
            'program' {
                $r = Invoke-WdcMigrateDir -Source $Action.source -Target $Action.target -LogFile $LogFile -DryRun:$DryRun
                $res.status = $r.Status; $res.movedBytes = [long]$r.BytesMoved; $res.message = $r.Message; $res.details = $r
            }
            'path' {
                $r = Invoke-WdcMigrateDir -Source $Action.source -Target $Action.target -LogFile $LogFile -DryRun:$DryRun
                $res.status = $r.Status; $res.movedBytes = [long]$r.BytesMoved; $res.message = $r.Message; $res.details = $r
            }
            'storage_sense' {
                $r = Set-WdcStorageSense -DryRun:$DryRun
                $res.status = $r.Status; $res.message = $r.Message; $res.details = $r
            }
            default {
                $res.status = 'failed'; $res.message = ("unknown action kind: {0}" -f $Action.kind)
            }
        }
    } catch {
        $res.status = 'failed'; $res.message = $_.Exception.Message
    }
    $res.endedAt = (Get-Date).ToString('o')
    $res.durationSec = [math]::Round($sw.Elapsed.TotalSeconds, 1)
    if ($LogFile) { Write-WdcLog ("action {0} [{1}] -> {2}: {3}" -f $Action.id, $Action.kind, $res.status, $res.message) $LogFile }
    return [pscustomobject]$res
}
