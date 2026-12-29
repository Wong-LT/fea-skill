#Requires -Version 7.2
# Record verified work in a stable comparison group. No solver is started.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Journal,
    [Parameter(Mandatory)][ValidatePattern('^[A-Fa-f0-9]{64}$')][string]$ExpectedPlanSha256,
    [string]$StudyKey,
    [string]$TargetEvidence,
    [ValidateNotNullOrEmpty()][string[]]$IncrementRanges,
    [ValidateRange(1,2147483647)][int]$IntervalStep=1,
    [string]$IntervalEvidence,
    [ValidateRange(0,315360000)][double]$ElapsedSeconds,
    [ValidateRange(0,1e15)][double]$WorkUnits=1,
    [ValidateSet('Compute','IO','Memory','Other','Unknown')][string]$Bottleneck='Unknown',
    [switch]$Preview
)
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'Abaqus.Common.ps1')
. (Join-Path $PSScriptRoot 'AdaptiveResources.ps1')
$intervalMode=$PSBoundParameters.ContainsKey('IncrementRanges')
if ($intervalMode) {
    if (!$IncrementRanges.Count -or [string]::IsNullOrWhiteSpace($IntervalEvidence) -or
        $PSBoundParameters.ContainsKey('TargetEvidence') -or $PSBoundParameters.ContainsKey('ElapsedSeconds') -or
        $PSBoundParameters.ContainsKey('WorkUnits')) {
        throw 'Supply interval evidence only. Rates are calculated from recorded endpoints.'
    }
    . (Join-Path $PSScriptRoot 'Measure-FeaInterval.ps1')
} elseif ($PSBoundParameters.ContainsKey('IntervalStep') -or $PSBoundParameters.ContainsKey('IntervalEvidence')) {
    throw 'Specify the matching increment ranges.'
}
$Journal=(Get-Item -LiteralPath $Journal).FullName
function Read-FeaSampleFile([string]$Name) {
    $file=Get-Item -LiteralPath (Join-Path $Journal $Name)
    if ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Redirected record.' }
    $raw=[IO.File]::ReadAllText($file.FullName)
    if ((Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind')) {
        return ConvertFrom-Json -InputObject $raw -DateKind String
    }
    ConvertFrom-Json -InputObject $raw
}
$saved=Read-FeaSampleFile 'plan.json'
$plan=$saved.Plan
$receipt=Read-FeaSampleFile 'receipt.json'
$started=Read-FeaSampleFile 'started.json'
$job=$plan.Job
if ((Split-Path $Journal -Leaf) -cne $job -or (Split-Path (Split-Path $Journal -Parent) -Leaf) -ne '.fea-runs' -or
    $saved.Job -cne $job -or $plan.Schema -ne 2 -or $plan.Phase -ne 'Analysis' -or $plan.Machine -ine [Environment]::MachineName -or
    $job -cnotmatch '\A[A-Za-z][A-Za-z0-9_-]*\z' -or $receipt.Job -cne $job -or
    $receipt.LauncherPID -ne $started.LauncherPID -or $receipt.InputSha256 -ine $plan.InputSha256 -or
    $receipt.PlanSha256 -ine $ExpectedPlanSha256 -or $started.PlanSha256 -ine $ExpectedPlanSha256 -or
    $saved.PlanSha256 -ine $ExpectedPlanSha256 -or
    (Get-FeaStringHash (ConvertTo-Json $plan -Compress -Depth 10)) -ine $ExpectedPlanSha256) {
    throw 'Expected a matching local analysis plan, launcher and receipt.'
}
if (!$StudyKey) { $StudyKey=$plan.StudyKey }
if ([string]::IsNullOrWhiteSpace($StudyKey) -or ($plan.StudyKey -and $StudyKey -cne $plan.StudyKey)) { throw 'Check the comparison key.' }
$machine=$saved.Resources.Machine
if (!$machine.ProcessorName) {
    $machine | Add-Member -NotePropertyName ProcessorName -NotePropertyValue ((Get-CimInstance Win32_Processor).Name -join ', ') -Force
}
$root=Split-Path (Split-Path $Journal -Parent) -Parent
$folder=Get-FeaHistoryFolder $machine $plan.Solver $StudyKey
$id=Get-FeaStringHash "$ExpectedPlanSha256|$($started.LauncherStartedUtc)"
$path=Join-Path $folder "$id.json"
$exitPath=Join-Path $Journal 'exit-code.txt'
$exitCode=$null
if (Test-Path -LiteralPath $exitPath) {
    $rawExit=[IO.File]::ReadAllText($exitPath).Trim()
    if ($rawExit -match '^-?[0-9]+$') { $exitCode=[int]$rawExit }
}
$outcome=Get-FeaOutcome $root $job $exitCode ($null -eq $exitCode) Analysis $plan.Solver
$com=Join-Path $root "$job.com"
$actualCpus=$null
$actualDomains=$null
$parallel=@{}
if (Test-Path -LiteralPath $com) {
    foreach ($line in Get-Content -LiteralPath $com -TotalCount 1200) {
        if ($line -match '^\s*[''"](mp_mode|double_precision|parallel|gpus|standard_parallel)[''"]\s*:\s*([^,]+)') {
            $parallel[$Matches[1]]=$Matches[2].Trim()
        }
        if ($line -match '^\s*[''"]cpus[''"]\s*:\s*(\d+)\s*,?\s*$') { $actualCpus=[int]$Matches[1] }
        if ($line -match '^\s*[''"]domains[''"]\s*:\s*(\d+)\s*,?\s*$') { $actualDomains=[int]$Matches[1] }
    }
}
$plannedDomains=$plan.Arguments | Where-Object { $_ -match '^domains=' }
$standardClock=@{}
if ($intervalMode) {
    if (!$receipt.ComparedToReview -or $actualCpus -ne $plan.Cpus -or
        ($plannedDomains -and "domains=$actualDomains" -ne $plannedDomains) -or $plan.RestartRead) {
        throw 'Use a reviewed analysis with matching observed CPU and domain settings.'
    }
    if ($null -ne $exitCode -and $outcome.LockFilePresent) { throw 'Reconcile the solver lock before recording.' }
    $inputFile=Join-Path $root (Split-Path $plan.InputFile -Leaf)
    if ((Get-FileHash -LiteralPath $inputFile -Algorithm SHA256).Hash -ine $plan.InputSha256) {
        throw 'The input beside the results differs from the reviewed input.'
    }
}
$peak=$null
$free=$null
$scratch=$null
$ioBytes=0.0
$ioSeconds=0.0
$cpuSeconds=0.0
$wall=0.0
$busySeconds=0.0
$pressure=$false
$lastTime=$null
# A restarted watcher has a separate session. Do not bridge missing intervals or PID changes.
foreach ($log in Get-ChildItem -LiteralPath $Journal -Filter 'guard-*.jsonl' -File | Sort-Object CreationTimeUtc) {
    if ($log.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Redirected guard log.' }
    $policy=Read-FeaSampleFile ($log.BaseName+'.json')
    if ($policy.Plan -ine $ExpectedPlanSha256 -or $policy.Job -cne $job) { throw 'Mismatched guard policy.' }
    $interval=if ($policy.StableSeconds) { $policy.StableSeconds } else { 5 }
    $prev=$null
    foreach ($line in [IO.File]::ReadLines($log.FullName)) {
        $sample=ConvertFrom-Json -InputObject $line
        $r=$sample.Reading
        if ($sample.Job -cne $job -or !$r.Verified -or !$r.Group) { $prev=$null; continue }
        if ($null -ne $lastTime -and $r.AgeSeconds -le $lastTime) { continue }
        $lastTime=$r.AgeSeconds
        if ($intervalMode -and $plan.Solver -eq 'Standard' -and
            $r.Accepted -match '^\s*(\d+)\s+(\d+)\s+\d+\s+' -and [int]$Matches[1] -eq $IntervalStep) {
            $accepted=[long]$Matches[2]
            if (!$standardClock.ContainsKey($accepted)) { $standardClock[$accepted]=[double]$r.AgeSeconds }
        }
        if ($null -ne $r.Group.WorkingSetMiB -and $r.Group.WorkingSetMiB -gt $peak) { $peak=$r.Group.WorkingSetMiB }
        if ($null -ne $r.FreeMiB -and ($null -eq $free -or $r.FreeMiB -lt $free)) { $free=$r.FreeMiB }
        if ($null -ne $r.ScratchGiB -and $r.ScratchGiB -gt $scratch) { $scratch=$r.ScratchGiB }
        if ($sample.Decision.Pressure.Count -or ($null -ne $free -and $free -lt $plan.MemoryReserveMiB)) { $pressure=$true }
        if ($prev -and $prev.Progress -and $r.Progress -and
            $null -ne $prev.Group.LiveCpuSeconds -and $null -ne $r.Group.LiveCpuSeconds -and
            ($prev.Group.Pids -join ',') -eq ($r.Group.Pids -join ',')) {
            $dt=$r.AgeSeconds-$prev.AgeSeconds
            $dc=$r.Group.LiveCpuSeconds-$prev.Group.LiveCpuSeconds
            if ($dt -gt 0 -and $dt -le (5+$interval) -and $dc -ge 0) {
                $cpuSeconds+=$dc
                $wall+=$dt
                if ($dc -ge 0.85*$dt*$plan.Cpus) { $busySeconds+=$dt }
                if ($null -ne $r.Group.LiveIOBytes -and $null -ne $prev.Group.LiveIOBytes) {
                    $delta=$r.Group.LiveIOBytes-$prev.Group.LiveIOBytes
                    if ($delta -ge 0) { $ioBytes+=$delta; $ioSeconds+=$dt }
                }
            }
        }
        $prev=$r
    }
}
if ($intervalMode) {
    $window=Measure-FeaInterval $outcome.StatusFile $plan.Solver $IntervalStep $IncrementRanges $standardClock ($null -eq $exitCode)
    $parallelKey=foreach ($key in ($parallel.Keys | Sort-Object)) { "$key=$($parallel[$key])" }
    $window.Key+="|$($parallelKey -join ',')"
    $sampleId=Get-FeaStringHash "$id|$($window.Key)"
    $path=Join-Path $folder "interval-$sampleId.json"
}
# For a single Explicit step, use native wall time rather than launcher age.
$increments=$null
$physicalTime=$null
$solverSeconds=$null
if ($plan.Solver -eq 'Explicit' -and $plan.StepCount -eq 1 -and $outcome.LastStatusLine -match
    '^([0-9]+)\s+\S+\s+([0-9.Ee+-]+)\s+(\d+):(\d\d):(\d\d)\s') {
    $increments=[long]$Matches[1]
    $physicalTime=[double]$Matches[2]
    $solverSeconds=3600*[int]$Matches[3]+60*[int]$Matches[4]+[int]$Matches[5]
}
if ($solverSeconds -and !$ElapsedSeconds) { $ElapsedSeconds=$solverSeconds }
if ($saved.Resources.MemoryBudget -and $peak -gt $saved.Resources.MemoryBudget.EffectiveMiB) {
    $pressure=$true
}
$verified=$false
if ($TargetEvidence) {
    if ($outcome.Status -ne 'Completed' -or $outcome.LockFilePresent -or $actualCpus -ne $plan.Cpus -or
        !$receipt.ComparedToReview -or $ElapsedSeconds -le 0 -or $WorkUnits -le 0 -or [string]::IsNullOrWhiteSpace($TargetEvidence)) {
        throw 'Learning needs a successful terminal state, matching CPU count, verified target and positive work/time.'
    }
    if ($plannedDomains -and "domains=$actualDomains" -ne $plannedDomains) {
        throw 'Observed Explicit domain count differs or is unavailable.'
    }
    if ($PSBoundParameters.ContainsKey('WorkUnits') -and !$PSBoundParameters.ContainsKey('ElapsedSeconds')) {
        throw 'Specify the measured duration for the selected work interval.'
    }
    if ($plan.RestartRead) { throw 'Keep restart performance separate from complete-run history.' }
    $verified=$true
}
$diagnosis=$Bottleneck
if ($diagnosis -eq 'Unknown') {
    if ($null -ne $free -and $free -lt $plan.MemoryReserveMiB) { $diagnosis='Memory' }
    elseif ($wall -ge 30 -and $busySeconds -ge 0.8*$wall -and !$pressure) { $diagnosis='ComputeLikely' }
}
$result=[ordered]@{
    Schema=1; PlanSha256=$saved.PlanSha256; Solver=$plan.Solver; Status=$outcome.Status
    CompletedUtc=if ($null -ne $exitCode) { [IO.File]::GetLastWriteTimeUtc($exitPath).ToString('o') }
    Workload=$StudyKey; InputSha256=$plan.InputSha256; Job=$job; Domains=$actualDomains
    LaunchTime=$started.LauncherStartedUtc; HostAvailableMiB=$machine.AvailableMemoryMiB
    HostLoad=$machine.MeanProcessorLoadPercent; MemoryBudget=$saved.Resources.MemoryBudget
    CoreCount=$machine.Cores; LogicalCount=$machine.Threads; Processor=$machine.ProcessorName
    ParallelSettings=@($plan.Arguments | Where-Object { $_ -match '^(threads_per_mpi_process|domains|parallel|gpus|standard_parallel)=' })
    IncrementsPerSecond=if ($solverSeconds) { $increments/$solverSeconds }
    PhysicalTimePerSecond=if ($solverSeconds) { $physicalTime/$solverSeconds }
    SolverSeconds=$solverSeconds
    Cpus=$plan.Cpus; ObservedCpus=$actualCpus; MemoryMB=$plan.MemoryMB; MemoryAppliesTo=$plan.MemoryAppliesTo
    PeakMiB=$peak; MinimumFreeMiB=$free; ScratchPeakGiB=$scratch; Pressure=$pressure
    ActiveSeconds=$wall; BusyFraction=if ($wall) { $cpuSeconds/$wall/$plan.Cpus }
    SustainedBusy=($wall -ge 30 -and $busySeconds -ge 0.8*$wall)
    ProcessIOMiBps=if ($ioSeconds) { $ioBytes/1MB/$ioSeconds }
    Bottleneck=$diagnosis; Verified=$verified; TargetEvidence=$TargetEvidence
    ElapsedSeconds=$ElapsedSeconds; WorkUnits=$WorkUnits
    Rate=if ($verified) { $WorkUnits/$ElapsedSeconds }
    StepMemoryMB=if ($plan.Solver -eq 'Explicit') {
        @(Read-FeaExplicitStepMemory $outcome.StatusFile | ForEach-Object { $_.ApproximateMB })
    }
}
if ($intervalMode) {
    # Preserve the run status. Verification of a window never promotes the job.
    $result.Schema=2
    $result.SampleKind='Interval'
    $result.IntervalVerified=$true
    $result.IntervalEvidence=$IntervalEvidence
    $result.Interval=$window
    $result.ResourceScope='ObservedRun'
    $result.ElapsedSeconds=$window.ElapsedSeconds
    $result.WorkUnits=$window.WorkUnits
    $result.Rate=$window.Rate
    $result.IncrementsPerSecond=$window.Rate
    $result.PhysicalTimePerSecond=$null
    $result.ObservedUtc=[DateTimeOffset]::UtcNow.ToString('o')
    $result.ExitCode=$exitCode
    $result.Termination=if ($window.ExternalStop) { 'ExternalRequest' } else { $outcome.Status }
    $result.StatusEvidence=$outcome.Evidence
}
if ($verified -and $plan.Solver -eq 'Standard') {
    try {
        $profileData=Read-FeaStandardProfile $root $job
        if ($profileData) { $result.StandardProfile=$profileData }
    } catch { Write-Warning "Optional Standard breakdown unavailable: $($_.Exception.Message)" }
}
if (!$Preview) {
    [void][IO.Directory]::CreateDirectory($folder)
    $temp=Join-Path $folder ([guid]::NewGuid().ToString('N')+'.tmp')
    try {
        Write-FeaRecord $temp $result
        # An automatic summary must never replace a verified measurement.
        if ($verified -or $intervalMode) { [IO.File]::Move($temp,$path,$true) }
        elseif (![IO.File]::Exists($path)) { [IO.File]::Move($temp,$path) }
    } finally {
        if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) }
    }
}
[pscustomobject]$result
