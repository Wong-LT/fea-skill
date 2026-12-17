# Observe one local Abaqus job. No stop, submit, retry or ODB mutation.
[CmdletBinding(DefaultParameterSetName='Journal')]
param(
    [Parameter(Mandatory,ParameterSetName='Journal')][string]$Journal,
    [Parameter(Mandatory,ParameterSetName='Existing')][string]$WorkingDirectory,
    [Parameter(Mandatory,ParameterSetName='Existing')][string]$JobName,
    [Parameter(ParameterSetName='Existing')][string]$Scratch,
    [Parameter(ParameterSetName='Existing')][switch]$DataCheck,
    [Parameter(ParameterSetName='Journal')][switch]$Persist,
    [Parameter(ParameterSetName='Journal')][switch]$CheckInputs,
    [Parameter(ParameterSetName='Journal')][switch]$ReviewStop,
    [Parameter(ParameterSetName='Journal')][ValidatePattern('^[A-Fa-f0-9]{64}$')][string]$ExpectedPlanSha256,
    [ValidateRange(0,100000000)][double]$WarnBelowGiB,
    [ValidateRange(0,1440)][double]$WarnWithinMinutes=10,
    [ValidateRange(0,2147483647)][int]$WarnBelowMemoryMiB,
    [ValidateRange(1,100000)][int]$Samples=1,
    [ValidateRange(1,86400)][int]$IntervalSeconds=60
)
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'Abaqus.Common.ps1')
function Read-FeaRecord {
    param([string]$Name)
    $path=Join-Path $Journal $Name
    if([IO.File]::Exists($path)){
        $raw=[IO.File]::ReadAllText($path,[Text.Encoding]::UTF8)
        if((Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind')){return ConvertFrom-Json -InputObject $raw -DateKind String}
        return ConvertFrom-Json -InputObject $raw
    }
}
function Get-FeaStopReview {
    # Read-only evidence for the operator. Never signal a port, invoke Abaqus or decide authorization.
    $blocks=[Collections.Generic.List[string]]::new()
    $cid=Join-Path $WorkingDirectory "$JobName.cid"
    $preview=$null; $cidHash=$null; $listener=$null; $endpoint=$null
    if(!$ExpectedPlanSha256 -or $ExpectedPlanSha256 -ine $saved.PlanSha256){$blocks.Add('Independent reviewed plan digest missing or different.')}
    if($phase -ne 'Analysis' -or $saved.Plan.Schema -ne 2 -or !$receipt.ComparedToReview){$blocks.Add('Only a reviewed local analysis with a version 2 receipt can be matched.')}
    if(!$start -or !$receipt -or $alive -ne $true -or $null -ne $code -or $uncertainExit -or
        $o.Status -notin @('AwaitingSolverEvidence','SolverStatusAvailable')){$blocks.Add('A live, unfinished launcher and analysis must be identified.')}
    if($initialWarnings.Count -or $receipt.LauncherPID -ne $pidOfLauncher -or $receipt.LauncherStartedUtc -ne $start.LauncherStartedUtc -or
        $receipt.Journal -ine $Journal -or $receipt.WorkingDirectory -ine $WorkingDirectory -or
        $receipt.InputSha256 -ine $saved.Plan.InputSha256 -or $receipt.Launcher -ine $saved.Plan.Launcher -or
        $saved.Plan.Machine -ine [Environment]::MachineName){$blocks.Add('Machine, attempt or input identity is unverified.')}
    if(!$blocks.Count){
        try {
            $digest=Get-FeaStringHash (ConvertTo-Json -InputObject $saved.Plan -Depth 10 -Compress)
            if($digest -ine $ExpectedPlanSha256){throw 'Stored plan no longer matches its reviewed digest.'}
            $launchTime=([DateTimeOffset]::Parse([string]$start.LauncherStartedUtc)).UtcDateTime
            foreach($file in @($WorkingDirectory,$Journal,(Split-Path $Journal -Parent),$cid)){
                if((Get-Item -LiteralPath $file -Force -ErrorAction Stop).Attributes -band [IO.FileAttributes]::ReparsePoint){
                    throw 'Redirected control or journal path.'
                }
            }
            $f=Get-Item -LiteralPath $cid -Force
            if($f.CreationTimeUtc -lt $launchTime -or $f.LastWriteTimeUtc -lt $launchTime -or $f.Length -gt 65536){throw 'Stale or unexpected control file.'}
            $cidHash=(Get-FileHash -LiteralPath $cid -Algorithm SHA256).Hash
            $endpoint=([string](Get-Content -LiteralPath $cid -Tail 1)).Trim()
            if($endpoint -notmatch '^([A-Za-z0-9_.-]+):([1-9]\d{0,4})$' -or $Matches[1] -ine [Environment]::MachineName -or
                [int]$Matches[2] -gt 65535){throw 'Local machine and control endpoint cannot be matched safely.'}
            $owners=@(Get-NetTCPConnection -State Listen -LocalPort ([int]$Matches[2]) -ErrorAction Stop |
                Select-Object -ExpandProperty OwningProcess -Unique)
            if($owners.Count -ne 1){throw 'Cannot identify a single local control listener.'}
            $listener=[int]$owners[0]
            $current=$listener; $lastTime=[DateTime]::UtcNow
            for($level=0;$level -lt 24 -and $current -gt 0 -and $current -ne $pidOfLauncher;$level++){
                $p=Get-CimInstance -ClassName Win32_Process -Filter "ProcessId = $current" -Property ProcessId,ParentProcessId,CreationDate -ErrorAction Stop
                if(!$p -or $p.ProcessId -ne $current -or !$p.CreationDate){throw 'Incomplete listener ancestry.'}
                $born=$p.CreationDate.ToUniversalTime()
                if($born -lt $launchTime -or $born -gt $lastTime){throw 'Inconsistent creation times in listener ancestry.'}
                $lastTime=$born; $current=[int]$p.ParentProcessId
            }
            if($listener -eq $pidOfLauncher -or $current -ne $pidOfLauncher){throw 'Listener does not descend from the recorded launcher.'}
            if((Get-FileHash -LiteralPath $cid -Algorithm SHA256).Hash -ine $cidHash -or
                (Get-Process -Id $pidOfLauncher -ErrorAction Stop).StartTime.ToUniversalTime().Ticks -ne $launchTime.Ticks){
                throw 'Control file or launcher changed while reviewing.'
            }
            $preview=[ordered]@{Directory=$WorkingDirectory; Launcher=$saved.Plan.Launcher; Arguments=@('terminate',"job=$JobName")}
        }catch{$blocks.Add($_.Exception.Message)}
    }
    [pscustomobject][ordered]@{
        ObservedAt=[DateTimeOffset]::UtcNow.ToString('o'); IdentityMatched=(!$blocks.Count)
        Blockers=$blocks.ToArray(); ControlFile=$cid; ControlSha256=$cidHash; Endpoint=$endpoint; ListenerPID=$listener
        AuthorizationAssessed=$false; SignalSent=$false; Preview=$preview
    }
}
function Read-FeaSettings {
    # .com is inspected as text only. A missing field is unknown.
    param([string]$Path)
    $values=[ordered]@{}
    if([IO.File]::Exists($Path)){
        try {
            foreach($line in @(Get-Content -LiteralPath $Path -TotalCount 1200 -ErrorAction Stop)){
                if ($line -match '^\s*[''"](cpus|memory|gpus|mp_mode|threads_per_mpi_process|standard_parallel|scratch|parallel|domains|oldjob|datacheck)[''"]\s*:\s*(.{1,350}?)\s*,?\s*$') {
                    $values[$Matches[1]]=$Matches[2].Trim().Trim([char[]]@([char]34,[char]39)).Replace('\\','\')
                }
            }
        } catch { $values['ReadError']=$true }
    }
    [pscustomobject]$values
}
$fromPlan=$PSCmdlet.ParameterSetName -eq 'Journal'
$initialWarnings=[Collections.Generic.List[string]]::new()
if($ReviewStop){
    if($Samples -ne 1){throw 'Use one fresh sample for each stop review.'}
    $CheckInputs=$true
} elseif($ExpectedPlanSha256){throw 'The reviewed digest is for -ReviewStop only.'}
$phase=if($DataCheck){'DataCheck'}else{'Analysis'}
$solver=$null
if($fromPlan) {
    $Journal=(Get-Item -LiteralPath $Journal).FullName
    $saved=Read-FeaRecord 'plan.json'
    if(!$saved -or $saved.Plan.Schema -notin @(1,2)){throw 'Missing or unsupported plan.json. Reconcile this attempt before considering a retry.'}
    if($saved.Plan.Schema -eq 2){
        $phase=$saved.Plan.Phase
        if($phase -notin @('Analysis','DataCheck') -or $phase -ne $saved.Phase -or
            ($phase -eq 'DataCheck') -ne ($saved.Plan.Arguments -contains 'datacheck')){throw 'Inconsistent execution phase in journal.'}
    }
    $solver=$saved.Plan.Solver
    $WorkingDirectory=$saved.Plan.WorkingDirectory
    $JobName=$saved.Job
    $Scratch=$saved.Plan.Scratch
    if(!$PSBoundParameters.ContainsKey('WarnBelowGiB')) { $WarnBelowGiB=$saved.Plan.ReserveGiB }
    if(!$PSBoundParameters.ContainsKey('WarnBelowMemoryMiB')) {
        $WarnBelowMemoryMiB=if($saved.Plan.Schema -eq 2){$saved.Plan.MemoryReserveMiB}else{$saved.Plan.MinimumAvailableMiB}
    }
    if($JobName -ine $saved.Plan.Job -or $Journal -ine $saved.Journal -or $Journal -ine (Join-Path (Join-Path $WorkingDirectory '.fea-runs') $JobName)){throw 'Journal, job or original working directory mismatch. For a migrated copy inspect by directory.'}
    if($CheckInputs) {
        foreach($item in $saved.Plan.Files) {
            if(![IO.File]::Exists($item.Path) -or (Get-FileHash -LiteralPath $item.Path -Algorithm SHA256).Hash -ine $item.SHA256) {
                $initialWarnings.Add("Input no longer matches plan: $($item.Path)")
            }
            if($item.StagedPath -and (![IO.File]::Exists($item.StagedPath) -or (Get-FileHash -LiteralPath $item.StagedPath -Algorithm SHA256).Hash -ine $item.SHA256)){
                $initialWarnings.Add("Staged input no longer matches plan: $($item.StagedPath)")
            }
        }
    }
} else {
    $WorkingDirectory=(Get-Item -LiteralPath $WorkingDirectory).FullName
    if($JobName -cnotmatch '\A[A-Za-z][A-Za-z0-9_-]*\z'){throw 'Invalid job name.'}
    $Journal=Join-Path (Join-Path $WorkingDirectory '.fea-runs') $JobName
    $hint=Read-FeaRecord 'plan.json'
    if($hint -and ($hint.Plan.Phase -eq 'DataCheck' -or $hint.Plan.Arguments -contains 'datacheck')){
        $phase='DataCheck'
        $initialWarnings.Add('Data Check journal detected. Use -Journal for launcher and exit verification.')
    }
    if(!$Scratch){$Scratch=$WorkingDirectory; $initialWarnings.Add('Scratch location not supplied. Only the work volume is checked until a .com entry is found.')}
    $initialWarnings.Add('Directory-only observation: verify phase, job name, inputs, timestamps and attempt ownership independently.')
}
if($JobName -cnotmatch '\A[A-Za-z][A-Za-z0-9_-]*\z' -or ![IO.Directory]::Exists($WorkingDirectory)){throw 'Invalid job name or working directory.'}
$clock=[Diagnostics.Stopwatch]::StartNew()
$previous=@{}
for($sample=1;$sample -le $Samples;$sample++){
    $warnings=[Collections.Generic.List[string]]::new()
    foreach($msg in $initialWarnings){$warnings.Add($msg)}
    $pidOfLauncher=$null; $alive=$null; $code=$null; $startFail=$null; $uncertainExit=$false
    if ($fromPlan) {
        $receipt=Read-FeaRecord 'receipt.json'
        $start=Read-FeaRecord 'started.json'
        $startFail=Read-FeaRecord 'launch-failed.json'
        foreach($data in @($start,$receipt)){
            if($data -and ($data.Job -ine $JobName -or $data.PlanSha256 -ine $saved.PlanSha256 -or ($data.Phase -and $data.Phase -ne $phase))){throw 'Attempt journal fields disagree.'}
        }
        if($receipt){ $code=$receipt.LauncherExitCode }
        $exitPath=Join-Path $Journal 'exit-code.txt'
        if([IO.File]::Exists($exitPath)){
            try {
                $writtenCode=[IO.File]::ReadAllText($exitPath).Trim()
                if($writtenCode -match '^-?[0-9]+$'){
                    if($null -ne $code -and [int64]$writtenCode -ne $code){throw 'Inconsistent exit codes'}
                    $code=[int]$writtenCode
                }else{ $uncertainExit=$true; $warnings.Add('Exit code file incomplete. Recheck.') }
            }catch{ $uncertainExit=$true; $warnings.Add('Exit code unreadable or inconsistent. Reconcile with terminal logs.') }
        }
        if ($start) {
            $pidOfLauncher=$start.LauncherPID
            $lp=Get-Process -Id $pidOfLauncher -ErrorAction SilentlyContinue
            if(!$lp){$alive=$false}
            elseif($start.LauncherStartedUtc){
                try {
                    $alive=($lp.StartTime.ToUniversalTime().Ticks -eq ([DateTimeOffset]::Parse([string]$start.LauncherStartedUtc)).UtcTicks)
                    if(!$alive){$warnings.Add('Launcher PID has been reused.')}
                }catch{ $warnings.Add('Launcher identity cannot be confirmed.') }
            }
        } elseif (!$startFail) { $warnings.Add('Pending launch without a verified PID. Reconcile log and native processes; do not resubmit.') }
    }
    $actual=Read-FeaSettings (Join-Path $WorkingDirectory "$JobName.com")
    if($phase -ne 'DataCheck' -and $actual.datacheck -match '^(?:ON|1|True)$'){
        if($fromPlan){throw 'Observed Data Check differs from the planned analysis. Reconcile this attempt.'}
        $phase='DataCheck'
        $warnings.Add('Data Check setting detected. Check the original run records.')
    }
    $o=Get-FeaOutcome $WorkingDirectory $JobName $code $alive $phase $solver
    if($uncertainExit -and $o.Status -in @('Completed','DataCheckCompleted')){
        $o.Status=if($phase -eq 'DataCheck'){'DataCheckEndUnverified'}else{'FinishedUnverified'}
        $o.MemoryEstimate=$null
    }
    if($o.MemoryEstimate -and $CheckInputs -and $initialWarnings.Count){
        $warnings.Add('Do not reuse Data Check estimates after input drift.')
        $o.MemoryEstimate=$null
    }
    if($startFail){
        $o.Status=if($phase -eq 'DataCheck'){'DataCheckLaunchFailed'}else{'LaunchFailed'}
        $o.Evidence=$startFail.Error; $o.EvidenceFile=Join-Path $Journal 'launch-failed.json'; $o.MemoryEstimate=$null
    }
    if($o.MemoryEstimate -and $o.MemoryEstimate.Status -ne 'Available'){$warnings.Add('No unambiguous Standard memory estimate. Review the original .dat table.')}
    $effectiveScratch=$Scratch
    if ($actual.PSObject.Properties['scratch'] -and $actual.scratch -match '^[a-zA-Z]:[\\/]') {
        $effectiveScratch=$actual.scratch
        if ($fromPlan -and $effectiveScratch.TrimEnd([char[]]'\/') -ine $Scratch.TrimEnd([char[]]'\/')) {$warnings.Add('Observed scratch path differs from the reviewed plan. Monitoring the observed path.')}
    }
    if ($fromPlan -and $actual.PSObject.Properties['cpus'] -and [string]$actual.cpus -ne [string]$saved.Plan.Cpus){$warnings.Add('Observed CPU count differs from the reviewed plan.')}
    $volumes=@()
    try {
        $volumes=@(Get-FeaVolumeSnapshot $WorkingDirectory $effectiveScratch 0 0 $WarnBelowGiB)
    } catch {
        $warnings.Add("Cannot inspect every volume: $($_.Exception.Message)")
        $volumes=@(Get-FeaVolumeSnapshot $WorkingDirectory $WorkingDirectory 0 0 $WarnBelowGiB)
    }
    $machine=$null
    try {
        $machine=Get-FeaResourceSnapshot
        if($machine.AvailableMemoryMiB -le $WarnBelowMemoryMiB){$warnings.Add('Available host memory reached the observation floor.')}
    } catch { $warnings.Add('Cannot read the host CPU/memory snapshot. Verify on the execution machine.') }
    $seconds=$clock.Elapsed.TotalSeconds
    foreach ($v in $volumes){
        $id=$v.Volume; $rate=$null; $minutes=$null
        if($v.BelowReserve){$warnings.Add("Free space reached reserve on $id")}
        if($previous.ContainsKey($id)){
            $delta=$seconds-$previous[$id].Seconds
            if($delta -gt 0){
                $rate=($previous[$id].Bytes-$v.FreeBytes)/$delta
                if($rate -gt 0){
                    $minutes=[math]::Round([math]::Max(0,($v.FreeBytes-$WarnBelowGiB*1GB)/$rate/60),2)
                    if ($minutes -le $WarnWithinMinutes){$warnings.Add("Volume $id may reach reserve within $minutes min at the observed net rate.")}
                }
            }
        }
        $v|Add-Member -NotePropertyName NetVolumeBytesPerSecondUsed -NotePropertyValue $rate
        $v|Add-Member -NotePropertyName TrendMinutesToReserve -NotePropertyValue $minutes
        $previous[$id]=@{Seconds=$seconds;Bytes=$v.FreeBytes}
    }
    if($o.Status -in @('Finalizing','FinishedUnverified','SolverEndReported')) { $warnings.Add('Terminal text alone is insufficient. Check result availability and file lock.') }
    $ageMinutes=$null; $remaining=$null
    if($fromPlan -and $start.LauncherStartedUtc -and $alive -eq $true){
        $ageMinutes=[math]::Round(([DateTimeOffset]::UtcNow - [DateTimeOffset]::Parse([string]$start.LauncherStartedUtc)).TotalMinutes,3)
        if($saved.Plan.RemainingBudgetMinutes){
            $remaining=$saved.Plan.RemainingBudgetMinutes-$ageMinutes
            if($remaining -le 0){$warnings.Add('Elapsed launcher time reached the reviewed remaining budget. Reconcile actual cumulative cost.')}
        }
    }
    $row=[ordered]@{
        Sample=$sample; Job=$JobName; WorkingDirectory=$WorkingDirectory; LauncherPID=$pidOfLauncher
        LauncherAlive=$alive; LauncherExitCode=$code; Scratch=$effectiveScratch; ObservedSettings=$actual
        Machine=$machine; Volumes=$volumes; Warnings=$warnings.ToArray()
        LauncherAgeMinutes=$ageMinutes; RemainingBudgetMinutes=$remaining
    }
    foreach($p in $o.PSObject.Properties){ $row[$p.Name]=$p.Value }
    $row.ExplicitStepMemory=@()
    if($solver -eq 'Explicit' -and $phase -eq 'Analysis' -and $alive -eq $false){
        try {$row.ExplicitStepMemory=@(Read-FeaExplicitStepMemory $o.StatusFile)}
        catch {$row.Warnings+=@('Cannot read Explicit step memory.')}
    }
    if($fromPlan){$row.PlanSha256=$saved.PlanSha256}
    if($ReviewStop){$row.StopReview=Get-FeaStopReview}
    if($Persist){
        $dir=Join-Path $Journal 'observations'
        [void][IO.Directory]::CreateDirectory($dir)
        if((Get-Item -LiteralPath $dir -Force).Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'Redirected observation directory.'}
        $file=([DateTimeOffset]::UtcNow.ToString('yyyyMMddTHHmmssfffZ')+'-'+[guid]::NewGuid().ToString('N').Substring(0,8)+'.json')
        Write-FeaRecord (Join-Path $dir $file) $row
    }
    [pscustomobject]$row
    if($o.Status -in @('Failed','LaunchFailed','Completed','DataCheckFailed','DataCheckLaunchFailed','DataCheckCompleted') -or $sample -eq $Samples){break}
    Start-Sleep -Seconds $IntervalSeconds
}
