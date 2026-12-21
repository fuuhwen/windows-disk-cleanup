#requires -Version 5.1
<#
execute.ps1 - run the selected actions of a plan.

  powershell -NoProfile -ExecutionPolicy Bypass -File execute.ps1 -Plan <plan.json> -Select default -Yes
  powershell -NoProfile -ExecutionPolicy Bypass -File execute.ps1 -Plan <plan.json> -Select clean:temp_user,migrate:folder:Downloads -DryRun

Non-admin actions run in this process. Actions that need administrator rights are written to
elevated-request.json and run in ONE elevated hidden worker (one UAC prompt). The worker is fully
non-interactive ($ConfirmPreference='None', robocopy/cmd/takeown/icacls only) and reports back
through elevated-result.json. Results are merged into result.json in the run directory.

Internal: -ElevatedWorker -WorkerRequest <request.json>
#>
[CmdletBinding()]
param(
    [string]$Plan,
    [string[]]$Select,
    [switch]$DryRun,
    [switch]$Yes,
    [switch]$ElevatedWorker,
    [string]$WorkerRequest
)

$ErrorActionPreference = 'Continue'
$ConfirmPreference = 'None'
. (Join-Path $PSScriptRoot 'common.ps1')
. (Join-Path $PSScriptRoot 'actions.ps1')

# ===========================================================================
# elevated worker
# ===========================================================================
if ($ElevatedWorker) {
    if (-not $WorkerRequest -or -not (Test-Path -LiteralPath $WorkerRequest)) { exit 2 }
    try { $req = Read-WdcJson -Path $WorkerRequest } catch { exit 3 }
    $runDir = [string]$req.runDir
    $logFile = [string]$req.logFile
    if (-not $logFile) { $logFile = Join-Path $runDir 'elevated.log' }
    $isAdmin = Test-WdcAdmin
    Write-WdcLog ("elevated worker start: admin={0} actions={1}" -f $isAdmin, @($req.actions).Count) $logFile
    $results = @()
    foreach ($a in @($req.actions)) {
        $r = $null
        if ($a.kind -notin @('recyclebin', 'storage_sense') -and -not (Test-Path -LiteralPath $a.source)) {
            $r = [pscustomobject]@{
                id = [string]$a.id; module = [string]$a.module; kind = [string]$a.kind; title = [string]$a.title
                status = 'skipped'; freedBytes = [long]0; movedBytes = [long]0; message = 'source path no longer exists'
                details = $null; startedAt = (Get-Date).ToString('o'); endedAt = (Get-Date).ToString('o'); durationSec = 0
            }
        } else {
            $r = Invoke-WdcPlanAction -Action $a -LogFile $logFile
        }
        $results += $r
        Write-WdcLog ("worker action {0} -> {1}" -f $a.id, $r.status) $logFile
    }
    $payload = [ordered]@{ schema = 1; admin = $isAdmin; finishedAt = (Get-Date).ToString('o'); actions = @($results) }
    $tmp = Join-Path $runDir 'elevated-result.tmp'
    $out = Join-Path $runDir 'elevated-result.json'
    try { Write-WdcJson -InputObject $payload -Path $tmp; Move-Item -LiteralPath $tmp -Destination $out -Force } catch { Write-WdcLog ("failed to write elevated result: " + $_.Exception.Message) $logFile }
    Write-WdcLog 'elevated worker done' $logFile
    exit 0
}

# ===========================================================================
# main (current user)
# ===========================================================================
if (-not $Plan) {
    $latest = Get-WdcLatestRunDir
    if (-not $latest) { Write-Host 'No plan found. Run diagnose.ps1 and plan.ps1 first.'; exit 2 }
    $Plan = Join-Path $latest 'plan.json'
}
if (-not (Test-Path -LiteralPath $Plan)) { Write-Host ("Plan file not found: {0}" -f $Plan); exit 2 }
$PlanFull = (Resolve-Path -LiteralPath $Plan).Path
$runDir = Split-Path -Parent $PlanFull
try { $planObj = Read-WdcJson -Path $PlanFull } catch { Write-Host ("Cannot read plan: " + $_.Exception.Message); exit 2 }
$actions = @($planObj.actions)

$sel = Resolve-WdcSelection -Actions $actions -Tokens $Select
if ($sel.Errors.Count -gt 0) {
    Write-Host 'Selection errors:'
    foreach ($e in $sel.Errors) { Write-Host ("  - " + $e) }
    exit 2
}
$chosen = @($actions | Where-Object { $sel.Ids -contains $_.id })
if ($chosen.Count -eq 0) { Write-Host 'Nothing selected.'; exit 0 }

Write-Host ("Plan   : {0}" -f $PlanFull)
Write-Host ("Selected {0} action(s):" -f $chosen.Count)
foreach ($a in $chosen) {
    $tag = ''
    if ($a.requiresAdmin) { $tag = ' [admin]' }
    if ($a.risk -eq 'medium') { $tag = $tag + ' [medium risk]' }
    Write-Host ("  - {0}{1}: {2}" -f $a.id, $tag, $a.title)
}

$logFile = Join-Path $runDir 'execute.log'
$startedAt = (Get-Date).ToString('o')
Write-WdcLog ("execute start: dryRun={0} admin={1} selected={2}" -f $DryRun, (Test-WdcAdmin), ($sel.Ids -join ',')) $logFile

# ---- dry run ---------------------------------------------------------------
if ($DryRun) {
    $dryResults = @()
    foreach ($a in $chosen) {
        $r = $null
        if ($a.kind -notin @('recyclebin', 'storage_sense') -and -not (Test-Path -LiteralPath $a.source)) {
            $r = [pscustomobject]@{ id = $a.id; module = $a.module; kind = $a.kind; title = $a.title; status = 'skipped'; freedBytes = [long]0; movedBytes = [long]0; message = 'source path no longer exists'; details = $null; startedAt = (Get-Date).ToString('o'); endedAt = (Get-Date).ToString('o'); durationSec = 0 }
        } else {
            $r = Invoke-WdcPlanAction -Action $a -LogFile $logFile -DryRun
        }
        $dryResults += $r
        Write-Host ("  [dry-run] {0}: {1} - {2}" -f $r.id, $r.status, $r.message)
    }
    $dry = [ordered]@{ schema = 1; version = $script:WdcVersion; planPath = $PlanFull; startedAt = $startedAt; finishedAt = (Get-Date).ToString('o'); dryRun = $true; selected = @($sel.Ids); actions = @($dryResults) }
    Write-WdcJson -InputObject $dry -Path (Join-Path $runDir 'dryrun-result.json')
    Write-Host ("Dry run only. Nothing was changed. Details: {0}" -f (Join-Path $runDir 'dryrun-result.json'))
    exit 0
}

# ---- confirmation ----------------------------------------------------------
if (-not $Yes) {
    $ans = Read-Host ("Proceed with {0} action(s)? Deletions are permanent. [y/N]" -f $chosen.Count)
    if ($ans -notmatch '^(y|yes)$') { Write-Host 'Cancelled. Nothing was changed.'; exit 0 }
}

$results = @()
$local = @($chosen | Where-Object { -not $_.requiresAdmin })
$admin = @($chosen | Where-Object { $_.requiresAdmin })

# ---- local (non-admin) actions ---------------------------------------------
foreach ($a in $local) {
    $r = $null
    if ($a.kind -notin @('recyclebin', 'storage_sense') -and -not (Test-Path -LiteralPath $a.source)) {
        $r = [pscustomobject]@{ id = $a.id; module = $a.module; kind = $a.kind; title = $a.title; status = 'skipped'; freedBytes = [long]0; movedBytes = [long]0; message = 'source path no longer exists'; details = $null; startedAt = (Get-Date).ToString('o'); endedAt = (Get-Date).ToString('o'); durationSec = 0 }
    } else {
        $r = Invoke-WdcPlanAction -Action $a -LogFile $logFile
    }
    $results += $r
    Write-Host ("  {0}: {1} - {2}" -f $r.id, $r.status, $r.message)
}

# ---- elevated actions: ONE UAC prompt ---------------------------------------
$elevatedError = $null
if ($admin.Count -gt 0) {
    $reqPath = Join-Path $runDir 'elevated-request.json'
    $elevatedResultPath = Join-Path $runDir 'elevated-result.json'
    $reqPayload = [ordered]@{ schema = 1; createdAt = (Get-Date).ToString('o'); runDir = $runDir; logFile = (Join-Path $runDir 'elevated.log'); actions = @($admin) }
    Write-WdcJson -InputObject $reqPayload -Path $reqPath
    if (Test-Path -LiteralPath $elevatedResultPath) { try { Remove-Item -LiteralPath $elevatedResultPath -Force -Confirm:$false } catch { } }
    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $argLine = ('-NoProfile -ExecutionPolicy Bypass -File "{0}" -ElevatedWorker -WorkerRequest "{1}"' -f (Join-Path $PSScriptRoot 'execute.ps1'), $reqPath)
    Write-Host ("Requesting administrator rights once for {0} action(s). Approve the UAC prompt..." -f $admin.Count)
    $p = $null
    try {
        $p = Start-Process -FilePath $psExe -ArgumentList $argLine -Verb RunAs -WindowStyle Hidden -PassThru -ErrorAction Stop
    } catch {
        $elevatedError = $_.Exception.Message
    }
    if ($p) {
        try { $p.WaitForExit(900000) | Out-Null } catch { }
        Write-WdcLog ("elevated worker process exited (id={0})" -f $p.Id) $logFile
    }
    if (Test-Path -LiteralPath $elevatedResultPath) {
        try {
            $er = Read-WdcJson -Path $elevatedResultPath
            $byId = @{}
            foreach ($x in @($er.actions)) { $byId[[string]$x.id] = $x }
            foreach ($a in $admin) {
                if ($byId.ContainsKey([string]$a.id)) { $results += $byId[[string]$a.id] }
                else {
                    $results += [pscustomobject]@{ id = $a.id; module = $a.module; kind = $a.kind; title = $a.title; status = 'failed'; freedBytes = [long]0; movedBytes = [long]0; message = 'elevated worker did not report this action'; details = $null; startedAt = $null; endedAt = (Get-Date).ToString('o'); durationSec = 0 }
                }
            }
        } catch {
            $elevatedError = ("cannot read elevated-result.json: " + $_.Exception.Message)
        }
    }
    if ($elevatedError -or -not (Test-Path -LiteralPath $elevatedResultPath)) {
        foreach ($a in $admin) {
            if (@($results | Where-Object { $_.id -eq $a.id }).Count -gt 0) { continue }
            $msg = 'administrator step did not run (UAC prompt cancelled or failed)'
            if ($elevatedError) { $msg = $msg + ': ' + $elevatedError }
            $results += [pscustomobject]@{ id = $a.id; module = $a.module; kind = $a.kind; title = $a.title; status = 'failed'; freedBytes = [long]0; movedBytes = [long]0; message = $msg; details = $null; startedAt = $null; endedAt = (Get-Date).ToString('o'); durationSec = 0 }
        }
    }
}

# ---- order results like the selection, fill gaps ------------------------------
$ordered = @()
foreach ($a in $chosen) {
    $hit = @($results | Where-Object { $_.id -eq $a.id })
    if ($hit.Count -gt 0) { $ordered += $hit[0] }
    else {
        $ordered += [pscustomobject]@{ id = $a.id; module = $a.module; kind = $a.kind; title = $a.title; status = 'failed'; freedBytes = [long]0; movedBytes = [long]0; message = 'no result was produced for this action'; details = $null; startedAt = $null; endedAt = (Get-Date).ToString('o'); durationSec = 0 }
    }
}

$freed = [long]0; $moved = [long]0; $done = 0; $failed = 0; $partial = 0; $skipped = 0
foreach ($r in $ordered) {
    $freed += [long]$r.freedBytes; $moved += [long]$r.movedBytes
    switch ([string]$r.status) {
        'done' { $done++ }
        'failed' { $failed++ }
        'partial' { $partial++ }
        'skipped' { $skipped++ }
        default { $failed++ }
    }
}
$resultPayload = [ordered]@{
    schema = 1; version = $script:WdcVersion; planPath = $PlanFull; startedAt = $startedAt; endedAt = (Get-Date).ToString('o')
    dryRun = $false; selected = @($sel.Ids); actions = @($ordered)
    summary = [ordered]@{ done = $done; partial = $partial; failed = $failed; skipped = $skipped; freedBytes = $freed; movedBytes = $moved }
}
$resultPath = Join-Path $runDir 'result.json'
Write-WdcJson -InputObject $resultPayload -Path $resultPath
Write-WdcLog ("execute end: done={0} partial={1} failed={2} skipped={3} freed={4} moved={5}" -f $done, $partial, $failed, $skipped, $freed, $moved) $logFile

# ---- update the local profile ------------------------------------------------
try {
    $prof = Get-WdcProfile
    $prof.preferences.targetDrive = $planObj.targetDrive
    $prof.preferences.lastSelected = @($sel.Ids)
    $prof.preferences.lastModules = @($chosen | ForEach-Object { $_.module } | Sort-Object -Unique)
    foreach ($r in $ordered) {
        if ([string]$r.status -ne 'done') { continue }
        if (@('folder', 'appdata', 'program', 'path') -notcontains [string]$r.kind) { continue }
        $a = @($chosen | Where-Object { $_.id -eq $r.id })[0]
        $exists = @($prof.migrations | Where-Object { $_.source -eq $a.source }).Count -gt 0
        if (-not $exists) {
            $rec = [pscustomobject]@{ source = $a.source; target = $a.target; kind = $a.kind; actionId = $a.actionId; label = $a.title; createdAt = (Get-Date).ToString('o') }
            $prof.migrations = @($prof.migrations) + $rec
        }
    }
    $hist = [pscustomobject]@{ at = (Get-Date).ToString('o'); runDir = $runDir; selected = @($sel.Ids); done = $done; failed = $failed; freedBytes = $freed; movedBytes = $moved }
    $prof.history = @($prof.history) + $hist
    Save-WdcProfile -Profile $prof
} catch {
    Write-WdcLog ("profile update failed: " + $_.Exception.Message) $logFile
}

Write-Host ("Done: {0} done, {1} partial, {2} failed, {3} skipped. Freed {4}; moved {5}." -f $done, $partial, $failed, $skipped, (Format-WdcBytes $freed), (Format-WdcBytes $moved))
Write-Host ("Result : {0}" -f $resultPath)
exit 0
