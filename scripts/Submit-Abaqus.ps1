# Windows PowerShell 5.1+ / PowerShell 7. Read the job guide before submitting.
# Normal flow: call with -PlanOnly, review the returned plan, then pass -ExpectedPlanSha256.
# No Abaqus process is started and no files are written by -PlanOnly.
[CmdletBinding()]
param(
    [Parameter(Mandatory,Position=0)][string]$InputPath,
    [ValidateRange(1,1024)][int]$Cpus,
    [string]$Abaqus,
    [ValidateRange(1,2147483647)][int]$MemoryMB,
    [ValidateSet('Low','Medium','High')][string]$ResourceTier='Medium',
    [ValidateLength(1,240)][string]$StudyKey,
    [ValidateRange(1,1024)][int]$CpuLimit,
    [ValidateRange(1,1024)][int]$InitialCpus,
    [ValidateRange(1,2147483647)][int]$DemandMiB,
    [string]$JobName,
    [string]$NumberingRoot,
    [ValidateSet('Auto','Standard','Explicit')][string]$Solver='Auto',
    [string]$Scratch,
    [Alias('MpMode')][ValidateSet('Threads','MPI','Hybrid')][string]$ParallelMode,
    [ValidateRange(1,1024)][int]$ThreadsPerMpiProcess,
    [ValidateSet('All','Solver')][string]$StandardParallel,
    [ValidateSet('Domain')][string]$ExplicitParallel,
    [ValidateRange(1,1048576)][int]$Domains,
    [ValidateRange(0,1024)][int]$Gpus,
    [string]$UserSubroutine,
    [string]$OldJob,
    [string[]]$ExtraInput=@(),
    [ValidateRange(0,100000000)][double]$WorkGiB=0,
    [ValidateRange(0,100000000)][double]$ScratchGiB=0,
    [ValidateRange(0,100000000)][double]$ReserveGiB=0,
    [ValidateRange(0,2147483647)][int]$MinimumAvailableMiB=0,
    [ValidateRange(0,2147483647)][int]$MemoryReserveMiB=0,
    [ValidateRange(1,2147483647)][int]$EstimatedMinimumMB,
    [ValidateRange(1,2147483647)][int]$EstimatedMinimizeIoMB,
    [ValidateRange(1,2147483647)][int]$EstimatedWallMinutes,
    [ValidateRange(1,2147483647)][int]$RemainingBudgetMinutes,
    [switch]$DataCheck,
    [string]$DataCheckDirectory,
    [switch]$PlanOnly,
    [ValidatePattern('^[A-Fa-f0-9]{64}$')][string]$ExpectedPlanSha256,
    [ValidateRange(0,1e15)][double]$TargetWorkUnits,
    [string]$NativeEstimateDat,
    [hashtable]$MeasuredCapacity=@{}
)
$ErrorActionPreference='Stop'
if ($env:OS -ne 'Windows_NT') { throw 'This launcher requires Windows.' }
. (Join-Path $PSScriptRoot 'Abaqus.Common.ps1')
. (Join-Path $PSScriptRoot 'AdaptiveResources.ps1')
$advice=$null
if ((!$Cpus -or !$MemoryMB) -and !($PlanOnly -and $StudyKey)) {
    throw 'Pass reviewed -Cpus and -MemoryMB, or preview with -PlanOnly -StudyKey -CpuLimit.'
}
if ($StudyKey -and (!$CpuLimit -or [string]::IsNullOrWhiteSpace($StudyKey))) {
    throw 'Specify a comparison group and a CPU allowance including license constraints.'
}
if ($CpuLimit -and $Cpus -gt $CpuLimit) { throw 'CPU allowance exceeded.' }
if ($StudyKey -and !$PSBoundParameters.ContainsKey('MemoryReserveMiB')) { $MemoryReserveMiB=4096 }
if ($PlanOnly -and $ExpectedPlanSha256) { throw 'Use -PlanOnly or -ExpectedPlanSha256, not both.' }
$legacy = !$PlanOnly -and !$ExpectedPlanSha256
if ($legacy) {
    $extras=@($PSBoundParameters.Keys|Where-Object {$_ -notin @('InputPath','JobName','Abaqus','Cpus','MemoryMB','Verbose','ErrorAction','WarningAction')})
    if ($extras.Count -or !$JobName -or !$Abaqus) { throw 'Preview with -PlanOnly, then pass the reviewed JobName and -ExpectedPlanSha256.' }
    Write-Warning 'Legacy five-argument wrapper: no earlier plan hash supplied. Only within-call changes can be checked.'
}
$pwdPath=(Get-Location).ProviderPath
$inp=Get-Item -LiteralPath (Resolve-FeaPath ($InputPath.Trim().Trim('"')) $pwdPath)
if ($inp.Extension -ine '.inp' -or $inp.Name -match '[%!"&|<>^()]') { throw 'Expected an INP filename without CMD special characters.' }
$source=$inp.DirectoryName
$work=$source
$phase=if($DataCheck){'DataCheck'}else{'Analysis'}
if($DataCheck){
    if(!$DataCheckDirectory -or !$Scratch){throw 'Data Check requires -DataCheckDirectory (new work folder) and -Scratch (empty dedicated folder).'}
    if($EstimatedMinimumMB -or $EstimatedMinimizeIoMB){throw 'Analysis memory estimates do not describe Data Check preprocessing.'}
    if($DataCheckDirectory -notmatch '^[a-zA-Z]:[\\/]' -or $DataCheckDirectory -match '[\x00-\x1f%!"&|<>^()*?]' -or
        $DataCheckDirectory.Substring(2).Contains(':')){throw 'Use a full local path to a fresh Data Check directory.'}
    $work=[IO.Path]::GetFullPath($DataCheckDirectory).TrimEnd([char[]]'\/')
    if($work -match '[. ]$' -or [IO.Path]::GetFileName($work) -match '^(?:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|$)'){
        throw 'Unsafe Data Check directory name.'
    }
    $parent=Resolve-FeaPath ([IO.Path]::GetDirectoryName($work)) $pwdPath -Directory
    if(Test-Path -LiteralPath $work){throw 'Data Check needs a fresh directory that does not yet exist.'}
    if($work.StartsWith($source.TrimEnd('\')+'\',[StringComparison]::OrdinalIgnoreCase)){
        throw 'Keep the Data Check directory separate from the source input directory.'
    }
} elseif($DataCheckDirectory) {throw '-DataCheckDirectory requires -DataCheck.'}
if (!$Abaqus) {
    $cmd=Get-Command -Name 'abaqus.bat','abq2025.bat','abq2024.bat','abaqus.exe','abq2025.exe','abq2024.exe' -CommandType Application -ErrorAction SilentlyContinue|Select-Object -First 1
    if ($cmd) { $Abaqus=$cmd.Source }
    else {
        foreach($candidate in @('C:\SIMULIA\Commands\abaqus.bat','C:\SIMULIA\Commands\abq2025.bat','C:\SIMULIA\Commands\abq2024.bat')){
            if([IO.File]::Exists($candidate)){ $Abaqus=$candidate;break }
        }
    }
}
if (!$Abaqus) { throw 'Abaqus launcher not found. Specify -Abaqus.' }
$launcher=Resolve-FeaPath $Abaqus $pwdPath -CommandValue
if ([IO.Path]::GetExtension($launcher) -notin @('.bat','.cmd','.exe')) { throw 'Expected a .bat, .cmd or .exe launcher.' }
if (!$JobName) {
    if ($ExpectedPlanSha256) {throw 'Pass the exact JobName returned by -PlanOnly.'}
    if(!$NumberingRoot){$NumberingRoot=$source}
    $JobName=Get-FeaNextJobName -Directory $NumberingRoot
    if($DataCheck){$JobName+='_DC'}
}
if ($JobName -cnotmatch '\A[A-Za-z][A-Za-z0-9_-]*\z' -or $JobName -match '\A(?:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])\z') {
    throw 'Invalid job name. Start with an ASCII letter, then use letters, digits, underscores or hyphens. Avoid reserved device names.'
}
if ((Join-Path $work "$JobName.console.log").Length -gt 256) {throw 'Job output path too long.'}
$gpuSet=$PSBoundParameters.ContainsKey('Gpus')
$warn=[Collections.Generic.List[string]]::new()
$ctx=@{Work=$source; Portable=[bool]$DataCheck; Files=@{}; Open=@{}; Starts=0; Ends=0; Explicit=$false; Standard=$false; InStep=$false; Restart=$false; External=[Collections.Generic.List[string]]::new()}
Read-FeaDeck $ctx $inp.FullName
if($DataCheck -and ($ctx.Restart -or $OldJob)){throw 'Restart sources require a separate reviewed Data Check procedure.'}
if ($ctx.Starts -ne $ctx.Ends -or (!$ctx.Starts -and !$ctx.Restart)) { throw 'No complete analysis step or RESTART, READ directive found. Check deck structure.' }
if ($ctx.Explicit -and ($ctx.Standard -or $Solver -eq 'Standard')) {throw 'Explicit procedure conflicts with Standard.'}
if ($ctx.Standard -and $Solver -eq 'Explicit'){throw 'Standard procedure conflicts with Explicit.'}
if ($Solver -eq 'Auto') {
    if (!$ctx.Explicit -and !$ctx.Standard) {throw 'No unambiguous procedure. Review the deck and choose -Solver explicitly.'}
    $Solver=if($ctx.Explicit){'Explicit'}else{'Standard'}
}
if(($EstimatedMinimumMB -or $EstimatedMinimizeIoMB) -and $Solver -ne 'Standard'){throw 'These memory estimates apply only to Standard analysis.'}
if($EstimatedMinimizeIoMB -and (!$EstimatedMinimumMB -or $EstimatedMinimumMB -gt $EstimatedMinimizeIoMB)){
    throw 'Supply a positive minimum memory estimate no greater than the minimize-I/O estimate.'
}
foreach($item in $ExtraInput){ Add-FeaFile $ctx (Resolve-FeaPath $item $source) 'declared-dependency' }
foreach($ref in $ctx.External){
    $absolute=if([IO.Path]::IsPathRooted($ref)){$ref}else{[IO.Path]::Combine($source,$ref)}
    $absolute=[IO.Path]::GetFullPath($absolute)
    $matchesOnDisk=@(@($absolute,"$absolute.odb","$absolute.fil","$absolute.sim","$absolute.res") | Where-Object { [IO.File]::Exists($_) })
    if(!$matchesOnDisk.Count) {throw "No supported source found for FILE=$ref. Review the solver-specific input."}
    foreach($candidate in $matchesOnDisk){
        if(!$ctx.Files.ContainsKey($candidate) -or $ctx.Files[$candidate].Kind -ne 'declared-dependency') {
            throw "Declare the matching FILE= source using -ExtraInput, including its extension: $candidate"
        }
    }
}
Add-FeaFile $ctx $launcher 'launcher'
$envLocal=Join-Path $source 'abaqus_v6.env'
$envUser=Join-Path $HOME 'abaqus_v6.env'
$inferredScratch=$null
foreach($ep in @($envUser,$envLocal)|Select-Object -Unique){
    if(![IO.File]::Exists($ep)){continue}
    Add-FeaFile $ctx $ep 'environment'
    $warn.Add("Review trusted environment file; its Python code is not evaluated by this check: $ep")
    foreach($line in [IO.File]::ReadLines($ep)){
        if($line -match '^\s*scratch\s*='){
            if ($line -match '^\s*scratch\s*=\s*([rR]?)["'']([^"'']+)["'']\s*(?:#.*)?$') {
                $inferredScratch=$Matches[2]
                if(!$Matches[1]){ $inferredScratch=$inferredScratch.Replace('\\','\') }
            } elseif (!$Scratch) { throw 'Dynamic scratch in environment file. Pass the intended absolute -Scratch path.' }
        }
    }
}
$scratchSource='argument'
if (!$Scratch) {
    if ($inferredScratch) { $Scratch=$inferredScratch; $scratchSource='literal in environment' }
    else { $Scratch=$env:TEMP; $scratchSource='Windows TEMP'; $warn.Add('Scratch inferred from TEMP. Check site defaults and the selected volume.') }
}
$scratchDir=Resolve-FeaPath $Scratch $source -Directory -CommandValue
if($DataCheck){
    $scratchRoot=$scratchDir.TrimEnd('\')+'\'
    if($scratchRoot.StartsWith($source.TrimEnd('\')+'\',[StringComparison]::OrdinalIgnoreCase) -or
        $work.StartsWith($scratchRoot,[StringComparison]::OrdinalIgnoreCase)){
        throw 'Data Check scratch must be separate from source and work directories.'
    }
    foreach($path in @($parent,$scratchDir)){
        $item=[IO.DirectoryInfo]::new($path)
        while($item){
            if($item.Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'Do not redirect Data Check outputs through a reparse point.'}
            $item=$item.Parent
        }
    }
}
if ($scratchDir -match '-') { $warn.Add('Check scratch paths with hyphens against the installed solver. A short simple local path is preferable.') }
if($legacy -and !$inferredScratch) { $warn.Add('Legacy invocation leaves the scratch selection to the solver. The volume check is provisional.') }
if($ctx.Restart -and !$OldJob) {throw 'RESTART, READ requires -OldJob with the previous job prefix.'}
if ($OldJob) {
    if(!$ctx.Restart){ throw 'This helper supports -OldJob for RESTART, READ only. Import and recover need their own procedure.' }
    $prefix=if([IO.Path]::IsPathRooted($OldJob)){$OldJob}else{[IO.Path]::Combine($work,$OldJob)}
    $prefix=[IO.Path]::GetFullPath($prefix)
    $oldName=[IO.Path]::GetFileName($prefix)
    if($prefix -match '[%!"&|<>^()]' -or $oldName -cnotmatch '\A[A-Za-z0-9_-]+\z' -or $oldName -ieq $JobName){throw 'OldJob must be a different job prefix without extension or command metacharacters.'}
    $required=@('res','mdl','stt','prt','odb')
    if($Solver -eq 'Explicit'){
        $required+=@('abq','pac','sel')
        foreach($suffix in @('abq','sel')){
            if(![IO.File]::Exists("$prefix.$suffix") -and [IO.Directory]::Exists([IO.Path]::GetDirectoryName($prefix)) -and
                [IO.Directory]::GetFiles([IO.Path]::GetDirectoryName($prefix),"$oldName.$suffix.*").Length) {
                throw 'Only split Explicit restart files found. Verify the original decomposition and consolidation; no conversion performed.'
            }
        }
    }
    if([IO.File]::Exists("$prefix.sim")){ $required+='sim' }
    foreach($ext in $required){ Add-FeaFile $ctx (Resolve-FeaPath "$prefix.$ext" $work) 'restart-source' }
    $OldJob=$prefix
    $warn.Add('Check the requested saved restart point, original solver/version, matching user routine and optional solver files separately.')
}
if($UserSubroutine){
    $UserSubroutine=Resolve-FeaPath $UserSubroutine $source -CommandValue
    if([IO.Path]::GetExtension($UserSubroutine) -notin @('.for','.f','.f90','.f95','.c','.cpp','.cxx','.obj','.o')){ throw 'Use a reviewed Fortran/C/C++ source or object file.' }
    Add-FeaFile $ctx $UserSubroutine 'user-subroutine'
    $warn.Add('Check compiler, ABI and any include files or libraries. Only submit reviewed, trusted code.')
}
if ($StudyKey -and ($DataCheck -or $ctx.Restart)) {
    throw 'Use independently reviewed settings for diagnostics and restarts.'
}
if (($NativeEstimateDat -or $MeasuredCapacity.Count) -and (!$StudyKey -or $Solver -ne 'Standard')) {
    throw 'Native scaling options require an adaptive Standard analysis.'
}
if ($StudyKey -and $PlanOnly) {
    $estimate=$null
    if ($NativeEstimateDat) {
        $estimate=Get-FeaDatEstimate (Resolve-FeaPath $NativeEstimateDat $pwdPath)
        if (!$estimate) { throw 'Check the target DAT memory table.' }
        if (!$EstimatedMinimumMB) { $EstimatedMinimumMB=$estimate.MinimumMB }
        if (!$EstimatedMinimizeIoMB) { $EstimatedMinimizeIoMB=$estimate.MinimizeIoMB }
    }
    $machine=Get-FeaResourceSnapshot
    $budget=Get-FeaMemoryBudget $machine $ResourceTier $MemoryReserveMiB
    $folder=Get-FeaHistoryFolder $machine $Solver $StudyKey
    $history=@(if (Test-Path -LiteralPath $folder) {
        foreach ($file in Get-ChildItem -LiteralPath $folder -Filter '*.json' -File) {
            try { ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($file.FullName)) }
            catch { Write-Warning "Skipped unreadable local sample: $($file.Name)" }
        }
    })
    if (!$InitialCpus) {
        $share=switch ($ResourceTier) { 'Low' {0.25} 'High' {0.75} default {0.5} }
        $InitialCpus=if ($Cpus) { $Cpus } else { [math]::Max(1.0,[math]::Ceiling($machine.Cores*$share)) }
    }
    if (!$DemandMiB) { $DemandMiB=$MemoryMB }
    $advice=Get-FeaResourceAdvice $machine $budget $CpuLimit $InitialCpus $DemandMiB `
        $EstimatedMinimumMB $EstimatedMinimizeIoMB $history $Solver $TargetWorkUnits $estimate $MeasuredCapacity
    if ($advice.PriorScratchPeakGiB -gt $ScratchGiB) {
        $warn.Add("Previous scratch peak $($advice.PriorScratchPeakGiB) GiB exceeds the current estimate. Recheck the scratch volume and reserve.")
    }
    if (!$Cpus) { $Cpus=$advice.Cpus }
    if (!$MemoryMB) { $MemoryMB=$advice.MemoryMB }
    if (!$MemoryMB) { throw 'No memory available within the selected budget.' }
    if ($advice.StandardMemory -and $MemoryMB -gt $advice.StandardMemory.SafeLimitMiB) {
        $warn.Add('Fixed memory exceeds headroom inferred from previous process and host measurements.')
    }
    foreach ($note in $advice.Review) { $warn.Add("Resource advice: $note") }
}
if ($Solver -eq 'Explicit') {
    if ($StudyKey -and !$Domains) { $Domains=$Cpus }
    if ($StudyKey -and !$ExplicitParallel) { $ExplicitParallel='Domain' }
    if ($StandardParallel -or $gpuSet) {throw 'StandardParallel and Gpus are for Standard. Omit both for Explicit.'}
    if ($Domains -and ($ctx.Restart -or ($Domains % $Cpus))) {throw 'Explicit domains must be a multiple of cpus. On restart omit Domains and verify the original domain settings.'}
} elseif ($ExplicitParallel -or $Domains) { throw 'ExplicitParallel and Domains require Explicit.' }
if($ParallelMode -eq 'Threads') {
    if($ThreadsPerMpiProcess -and $ThreadsPerMpiProcess -ne $Cpus){ throw 'Threads mode requires one MPI process.' }
    $ThreadsPerMpiProcess=$Cpus
} elseif($ParallelMode -eq 'MPI'){
    if($ThreadsPerMpiProcess -and $ThreadsPerMpiProcess -ne 1){throw 'MPI mode needs one thread per process.'}
    $ThreadsPerMpiProcess=1
} elseif($ParallelMode -eq 'Hybrid' -and ($ThreadsPerMpiProcess -le 1 -or $ThreadsPerMpiProcess -ge $Cpus)){
    throw 'Hybrid mode requires 1 < ThreadsPerMpiProcess < Cpus.'
}
if($ThreadsPerMpiProcess -and $Cpus % $ThreadsPerMpiProcess){ throw 'ThreadsPerMpiProcess must divide Cpus.' }
if($Gpus -gt 0){ $warn.Add('Check that the Standard direct solver, license, hardware and driver support the requested GPUs. Adapter inventory does not establish eligibility or availability.') }
$files=@($ctx.Files.Keys | Sort-Object | ForEach-Object {$ctx.Files[$_]})
$effectiveInput=$inp.FullName
$stagedBytes=[long]0
if($DataCheck){
    $base=$source.TrimEnd('\')+'\'
    foreach($f in $files){
        if($f.Path -ieq $launcher -or ($f.Path -ieq $envUser -and $envUser -ine $envLocal)){continue}
        if(!$f.Path.StartsWith($base,[StringComparison]::OrdinalIgnoreCase)){
            throw "Data Check dependencies must be staged under the source directory first: $($f.Path)"
        }
        $relative=$f.Path.Substring($base.Length)
        if($relative -match '^\.fea-runs(?:\\|$)' -or $relative.StartsWith($JobName+'.',[StringComparison]::OrdinalIgnoreCase)){
            throw 'Data Check needs a distinct job name without staged file collisions. Do not stage an attempt journal.'
        }
        $target=[IO.Path]::GetFullPath([IO.Path]::Combine($work,$relative))
        if($target.Length -gt 256 -or !$target.StartsWith($work+'\',[StringComparison]::OrdinalIgnoreCase)){
            throw "Invalid staged path: $target"
        }
        $f | Add-Member -NotePropertyName StagedPath -NotePropertyValue $target
        $stagedBytes+=$f.Bytes
        if($f.Path -ieq $inp.FullName){$effectiveInput=$target}
        if($f.Path -ieq $UserSubroutine){$UserSubroutine=$target}
    }
    $warn.Add('Data Check only. Review environment and user code for external dependencies and side effects. The staged copy contains declared files only.')
}
$tokens=@("job=$JobName",('input="{0}"' -f $inp.Name),'interactive',"cpus=$Cpus",('memory="{0} mb"' -f $MemoryMB))
if($DataCheck){$tokens+='datacheck'}
if(!$legacy -or $PSBoundParameters.ContainsKey('Scratch')){ $tokens+=('scratch="{0}"' -f $scratchDir) }
if($ThreadsPerMpiProcess){ $tokens+="threads_per_mpi_process=$ThreadsPerMpiProcess" }
if($StandardParallel){ $tokens+=('standard_parallel='+$StandardParallel.ToLowerInvariant()) }
if($ExplicitParallel){ $tokens+=('parallel='+$ExplicitParallel.ToLowerInvariant()) }
if($Domains){ $tokens+="domains=$Domains" }
if($gpuSet){ $tokens+="gpus=$Gpus" }
if($UserSubroutine){ $tokens+=('user="{0}"' -f $UserSubroutine) }
if($OldJob){ $tokens+=('oldjob="{0}"' -f $OldJob) }
if(!$WorkGiB -or !$ScratchGiB){$warn.Add('Working or scratch growth is unknown. A zero estimate is not evidence of sufficient space.')}
if(!$ReserveGiB){$warn.Add('No disk reserve specified. Select a project-specific margin and monitor free space.')}
if(!$MemoryReserveMiB){$warn.Add('No RAM reserve specified. Account for other users and programs, solver overhead, and peak demand.')}
if($EstimatedMinimizeIoMB -and $MemoryMB -lt $EstimatedMinimizeIoMB){
    $warn.Add('Memory is below the estimate to minimize I/O. Reassess scratch capacity, speed and elapsed time.')
}
if($RemainingBudgetMinutes -and !$EstimatedWallMinutes){$warn.Add('Wall time estimate unknown. Monitor the remaining budget.')}
$inputDigest=$ctx.Files[$inp.FullName].SHA256
$contract=[ordered]@{
    Schema=2; Machine=[Environment]::MachineName; Job=$JobName; Phase=$phase; WorkingDirectory=$work
    InputFile=$effectiveInput; SourceInputFile=$inp.FullName; StagedInputBytes=$stagedBytes
    InputSha256=$inputDigest; Files=$files; Launcher=$launcher; Solver=$Solver; Arguments=$tokens
    Scratch=$scratchDir; ScratchChoice=$scratchSource; WorkGiB=$WorkGiB; ScratchGiB=$ScratchGiB
    ReserveGiB=$ReserveGiB; MinimumAvailableMiB=$MinimumAvailableMiB; Cpus=$Cpus; MemoryMB=$MemoryMB
    MemoryReserveMiB=$MemoryReserveMiB; EstimatedMinimumMB=$(if($EstimatedMinimumMB){$EstimatedMinimumMB})
    EstimatedMinimizeIoMB=$(if($EstimatedMinimizeIoMB){$EstimatedMinimizeIoMB})
    MemoryAppliesTo=$(if($DataCheck -or $Solver -eq 'Explicit'){'InputProcessing'}else{'InputAndStandardAnalysis'})
    EstimatedWallMinutes=$EstimatedWallMinutes; RemainingBudgetMinutes=$RemainingBudgetMinutes
    RestartRead=$ctx.Restart; StepCount=$ctx.Starts
}
$contract.ResourceTier=$ResourceTier
if ($StudyKey) { $contract.StudyKey=$StudyKey }
if ($CpuLimit) { $contract.CpuLimit=$CpuLimit }
$planDigest=Get-FeaStringHash (ConvertTo-Json -InputObject $contract -Depth 10 -Compress)
$runRoot=Join-Path $work '.fea-runs'
$journal=Join-Path $runRoot $JobName
$reservation=Join-Path $runRoot ("input-"+$inputDigest+'.json')
$console=Join-Path $work "$JobName.console.log"
function Get-FeaReadiness {
    param([switch]$AfterStaging)
    $hostInfo=Get-FeaResourceSnapshot
    $growth=if($AfterStaging){$WorkGiB}else{$WorkGiB+$stagedBytes/1GB}
    $volumes=@(Get-FeaVolumeSnapshot $work $scratchDir $growth $ScratchGiB $ReserveGiB)
    $blocks=[Collections.Generic.List[string]]::new()
    if ($hostInfo.ActiveNative.Count) { $blocks.Add('An Abaqus native process is active. Verify ownership and wait; do not submit again.') }
    if ($Cpus -gt $hostInfo.Threads) { $blocks.Add('Requested CPUs exceed local logical processors.') }
    elseif($hostInfo.Cores -and $Cpus -gt $hostInfo.Cores){$warn.Add('More logical processors than physical cores requested. Check scaling and competing load.')}
    $budget=Get-FeaMemoryBudget $hostInfo $ResourceTier $MemoryReserveMiB
    if ($StudyKey -and $Cpus -gt $hostInfo.Cores) { $blocks.Add('Adaptive CPU count exceeds physical cores.') }
    if ($MemoryMB -gt $budget.TierMiB) { $blocks.Add("Requested memory exceeds $ResourceTier tier ($($budget.TierMiB) MiB).") }
    if ($MemoryMB -gt $hostInfo.TotalMemoryMiB) { $blocks.Add('Requested memory limit exceeds the machine total.') }
    if ($hostInfo.AvailableMemoryMiB -lt $MinimumAvailableMiB) { $blocks.Add('Current available memory is below the planned floor.') }
    if($MemoryMB -lt $EstimatedMinimumMB){$blocks.Add('The planned memory limit is below the estimated minimum for Standard.')}
    if($MemoryMB+$MemoryReserveMiB -gt $hostInfo.AvailableMemoryMiB){
        $blocks.Add('Available RAM does not cover the planned memory limit and reserve.')
    }
    if($RemainingBudgetMinutes -and $EstimatedWallMinutes -gt $RemainingBudgetMinutes){
        $blocks.Add('The estimated wall time exceeds the remaining budget.')
    }
    foreach ($v in $volumes){ if(!$v.Fits){ $blocks.Add("Insufficient space on $($v.Volume) for the estimates and reserve.") } }
    if ([IO.File]::Exists($reservation)) { $blocks.Add('This input is already reserved in the working directory. Inspect the prior attempt.') }
    if (Test-Path -LiteralPath $journal) { $blocks.Add('This job already has an attempt journal. Use a fresh working directory for an authorized retry.') }
    if (Test-Path -LiteralPath $runRoot) {
        $rd=Get-Item -LiteralPath $runRoot -Force
        if(!$rd.PSIsContainer -or ($rd.Attributes -band [IO.FileAttributes]::ReparsePoint)){ $blocks.Add('Invalid or redirected run journal directory.') }
    }
    if($DataCheck){
        if(!$AfterStaging -and (Test-Path -LiteralPath $work)){$blocks.Add('Data Check directory already exists. Reconcile the prior attempt.')}
        if(Get-ChildItem -LiteralPath $scratchDir -Force | Select-Object -First 1){$blocks.Add('Data Check scratch must be empty and dedicated to this check.')}
        if(Get-ChildItem -LiteralPath $source -Filter '*.lck' -Force | Select-Object -First 1){$blocks.Add('Existing solver lock in the source directory.')}
    } else {
        $occupied=@(Get-ChildItem -LiteralPath $work -Force | Where-Object { ($_.Name.StartsWith($JobName+'.',[StringComparison]::OrdinalIgnoreCase) -and $_.FullName -ine $inp.FullName) -or $_.Extension -eq '.lck' })
        if($occupied.Count){$blocks.Add('Conflicting job files or an existing solver lock in the working directory.')}
    }
    [pscustomobject][ordered]@{Ready=($blocks.Count -eq 0); Blockers=$blocks.ToArray(); Machine=$hostInfo; Volumes=$volumes; MemoryBudget=$budget}
}
$ready=Get-FeaReadiness
$plan=[pscustomobject][ordered]@{
    Job=$JobName; Phase=$phase; Ready=$ready.Ready; Blockers=$ready.Blockers; Warnings=@($warn|Select-Object -Unique)
    PlanSha256=$planDigest; InputSha256=$inputDigest; Plan=$contract; Resources=$ready; Journal=$journal; ResourceAdvice=$advice
}
if($PlanOnly){return $plan}
if(!$legacy -and $ExpectedPlanSha256 -ine $planDigest){throw 'Plan hash mismatch. Review the current inputs, dependencies and launch settings before resubmitting.'}
if(!$ready.Ready){throw ($ready.Blockers -join ' ')}
function Assert-FeaUnchanged {
    foreach($f in $files){
        if (![IO.File]::Exists($f.Path) -or (Get-FileHash -LiteralPath $f.Path -Algorithm SHA256).Hash -ine $f.SHA256) {
            throw "File changed after review: $($f.Path)"
        }
    }
    foreach($ep in @($envUser,$envLocal)){
        if([IO.File]::Exists($ep) -ne $ctx.Files.ContainsKey($ep)){throw "Environment changed: $ep"}
    }
}
$psi=[Diagnostics.ProcessStartInfo]::new()
$psi.FileName=Join-Path $env:SystemRoot 'System32\cmd.exe'
$psi.WorkingDirectory=$work
$psi.UseShellExecute=$false
$psi.CreateNoWindow=$true
# The ASCII wrapper uses environment variables to keep non-ASCII job paths out of batch source.
# A fresh sub-shell captures the exit code even if the Abaqus batch file calls "exit".
$wrapper='FEASkill-Abaqus-Launcher.cmd'
$psi.Arguments='/d /v:off /s /c .fea-runs\{0}\{1}' -f $JobName,$wrapper
$nativeCommand='"{0}" {1}' -f $launcher,($tokens -join ' ')
$psi.EnvironmentVariables['FEA_SKILL_COMMAND']=$nativeCommand
$psi.EnvironmentVariables['FEA_SKILL_STDOUT']="$JobName.console.log"
$wrapperText=@(
    '@echo off',
    'setlocal EnableExtensions DisableDelayedExpansion',
    'if not defined FEA_SKILL_COMMAND exit /b 112',
    'set "ERRORLEVEL="',
    '"%SystemRoot%\System32\cmd.exe" /d /v:off /s /c "%FEA_SKILL_COMMAND%" > "%FEA_SKILL_STDOUT%" 2>&1 < NUL',
    'set "feaRC=%errorlevel%"',
    '> "%~dp0exit-code.txt" echo %feaRC%',
    'exit /b %feaRC%'
)
if($nativeCommand.Length -gt 8000){throw 'Launch command is too long. Use a shorter isolated directory.'}
$mutex=[Threading.Mutex]::new($false,'Local\FEASkill-SerialAbaqusSubmit')
$acquired=$false
$proc=$null
try {
    try { $acquired=$mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $acquired=$true; throw 'Another launcher was interrupted. Check native job state first.' }
    if(!$acquired){throw 'Another local submission is in progress.'}
    if($DataCheck){Test-FeaWritable $parent}else{Test-FeaWritable $work}
    Test-FeaWritable $scratchDir
    Assert-FeaUnchanged
    $ready=Get-FeaReadiness
    if(!$ready.Ready){throw ($ready.Blockers -join ' ')}
    $plan.Resources=$ready
    $plan.Warnings=@($warn|Select-Object -Unique)
    if($DataCheck){
        # Never reuse a destination, rewrite the source deck or copy old output files.
        [void](New-Item -ItemType Directory -Path $work -ErrorAction Stop)
        foreach($f in $files){
            if(!$f.PSObject.Properties['StagedPath']){continue}
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($f.StagedPath))
            [IO.File]::Copy($f.Path,$f.StagedPath,$false)
            if((Get-FileHash -LiteralPath $f.StagedPath -Algorithm SHA256).Hash -ine $f.SHA256){
                throw "Staged Data Check input changed: $($f.StagedPath)"
            }
        }
        Assert-FeaUnchanged
        # Large dependencies may take time to stage. Refresh readiness immediately before launch.
        $afterCopy=Get-FeaReadiness -AfterStaging
        if(!$afterCopy.Ready){throw ($afterCopy.Blockers -join ' ')}
        $plan | Add-Member -NotePropertyName ResourcesAfterStaging -NotePropertyValue $afterCopy
    }
    [void][IO.Directory]::CreateDirectory($runRoot)
    Write-FeaRecord $reservation ([ordered]@{Job=$JobName;Phase=$phase;PlanSha256=$planDigest;InputSha256=$inputDigest;Journal=$journal;ReservedAt=[DateTimeOffset]::UtcNow.ToString('o')})
    [void][IO.Directory]::CreateDirectory($journal)
    Write-FeaRecord (Join-Path $journal 'plan.json') $plan
    $wf=[IO.File]::Open((Join-Path $journal $wrapper),'CreateNew','Write','None')
    try {
        $buf=[Text.Encoding]::ASCII.GetBytes(($wrapperText -join [Environment]::NewLine)+[Environment]::NewLine)
        $wf.Write($buf,0,$buf.Length); $wf.Flush($true)
    } finally {$wf.Dispose()}
    [IO.File]::Open($console,'CreateNew','Write','None').Dispose()
    Write-FeaRecord (Join-Path $journal 'pending.json') ([ordered]@{Job=$JobName;Phase=$phase;Status='LaunchPending';ComparedToReview=(!$legacy);PlanSha256=$planDigest;At=[DateTimeOffset]::UtcNow.ToString('o')})
    try {
        $proc=[Diagnostics.Process]::Start($psi)
    } catch {
        Write-FeaRecord (Join-Path $journal 'launch-failed.json') ([ordered]@{Job=$JobName;Phase=$phase;Status='LaunchFailed';At=[DateTimeOffset]::UtcNow.ToString('o');Error=$_.Exception.Message})
        throw
    }
    $started=try { $proc.StartTime.ToUniversalTime().ToString('o') }catch{$null}
    Write-FeaRecord (Join-Path $journal 'started.json') ([ordered]@{Job=$JobName;Phase=$phase;LauncherPID=$proc.Id;LauncherStartedUtc=$started;ObservedAt=[DateTimeOffset]::UtcNow.ToString('o');PlanSha256=$planDigest})
    $exitCode=$null
    $exited=$proc.WaitForExit(2000)
    if($exited){$exitCode=$proc.ExitCode}
    $outcome=Get-FeaOutcome $work $JobName $exitCode (!$exited) $phase $Solver
    $receipt=[ordered]@{
        Job=$JobName;InputFile=$effectiveInput;SourceInputFile=$inp.FullName;WorkingDirectory=$work;LauncherPID=$proc.Id
        LauncherExitCode=$exitCode;LauncherStartedUtc=$started;Journal=$journal
        PlanSha256=$planDigest;InputSha256=$inputDigest;ComparedToReview=(!$legacy)
        Scratch=$scratchDir;Cpus=$Cpus;MemoryMB=$MemoryMB;Launcher=$launcher
    }
    foreach($p in $outcome.PSObject.Properties){$receipt[$p.Name]=$p.Value}
    Write-FeaRecord (Join-Path $journal 'receipt.json') $receipt
    [pscustomobject]$receipt
} finally {
    if($proc){$proc.Dispose()}
    if($acquired){$mutex.ReleaseMutex()}
    $mutex.Dispose()
}
