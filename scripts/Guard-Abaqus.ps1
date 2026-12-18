# PowerShell 7. Samples only the named receipt. Control is off unless this job has explicit authorization.
#Requires -Version 7.2
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Journal,
    [Parameter(Mandatory)][ValidatePattern('^[a-fA-F0-9]{64}$')][string]$ExpectedPlanSha256,
    [ValidateRange(1,86400)][int]$HoldSeconds=30,
    [ValidateRange(2,120)][int]$StableSeconds=5,
    [ValidateRange(1,31536000)][int]$ReviewSeconds=300,
    [ValidateRange(0,2147483647)][long]$MaxGroupMiB=0,
    [ValidateRange(0,2147483647)][long]$MinFreeMiB=0,
    [ValidateRange(0,100000000)][double]$MinDiskGiB=0,
    [ValidateRange(0,100000000)][double]$MaxWorkGiB=0,
    [ValidateRange(0,100000000)][double]$MaxScratchGiB=0,
    [ValidateRange(0,31536000)][int]$BudgetSeconds=0,
    [ValidateRange(0,86400)][int]$StopMarginSeconds=20,
    [switch]$AllowControlledStop
)
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'Abaqus.Common.ps1')
. (Join-Path $PSScriptRoot 'ResourcePolicy.ps1')
$observer=Join-Path $PSScriptRoot 'Watch-Abaqus.ps1'
$Journal=(Get-Item -LiteralPath $Journal -Force).FullName
foreach($f in @($Journal,(Split-Path $Journal -Parent),(Split-Path (Split-Path $Journal -Parent) -Parent))){
    if((Get-Item -LiteralPath $f -Force).Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'Redirected journal'}
}
function Read-GuardJson([string]$Name){
    $file=Get-Item -LiteralPath (Join-Path $Journal $Name) -Force
    if($file.Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'Redirected receipt'}
    $raw=[IO.File]::ReadAllText($file.FullName)
    if((Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind')){return ConvertFrom-Json -InputObject $raw -DateKind String}
    return ConvertFrom-Json -InputObject $raw
}
$plan=Read-GuardJson 'plan.json'
$launch=Read-GuardJson 'started.json'
$receipt=Read-GuardJson 'receipt.json'
$job=$plan.Job
$start=[DateTimeOffset]::Parse($launch.LauncherStartedUtc)
if($plan.Plan.Machine -ine [Environment]::MachineName -or $plan.Plan.Schema -ne 2 -or
    $job -cnotmatch '^[A-Za-z][A-Za-z0-9_-]*$' -or $plan.Plan.Job -cne $job -or $plan.Journal -ine $Journal -or
    $receipt.Job -cne $job -or $receipt.Journal -ine $Journal -or $receipt.LauncherPID -ne $launch.LauncherPID -or
    $ExpectedPlanSha256 -ine $launch.PlanSha256 -or $ExpectedPlanSha256 -ine $plan.PlanSha256 -or
    $ExpectedPlanSha256 -ine $receipt.PlanSha256 -or
    $ExpectedPlanSha256 -ine (Get-FeaStringHash (ConvertTo-Json -InputObject $plan.Plan -Depth 10 -Compress))){
    throw 'Plan, machine or launch identity mismatch'
}
if($AllowControlledStop -and (!$receipt.ComparedToReview -or $plan.Phase -ne 'Analysis')){throw 'Automatic control requires a reviewed analysis.'}
if($BudgetSeconds -and $BudgetSeconds -le ($HoldSeconds+$StopMarginSeconds)){throw 'Not enough budget for the hold and stop margin'}
$opts=@{Journal=$Journal}
$stopPath=Join-Path $Journal 'guard-stop.json'
$sent=Test-Path -LiteralPath $stopPath
$session=[guid]::NewGuid().ToString('N')
$log=Join-Path $Journal "guard-$session.jsonl"
$policy=[ordered]@{Plan=$ExpectedPlanSha256;Job=$job;StableSeconds=$StableSeconds;HoldSeconds=$HoldSeconds;MaxGroupMiB=$MaxGroupMiB;MinFreeMiB=$MinFreeMiB;MinDiskGiB=$MinDiskGiB;MaxWorkGiB=$MaxWorkGiB;MaxScratchGiB=$MaxScratchGiB;BudgetSeconds=$BudgetSeconds;StopMarginSeconds=$StopMarginSeconds;AllowControlledStop=[bool]$AllowControlledStop;StartedAt=[DateTimeOffset]::UtcNow}
Write-FeaRecord (Join-Path $Journal "guard-$session.json") $policy
$clock=@{};$elapsed=[Diagnostics.Stopwatch]::StartNew()
$age0=([DateTimeOffset]::UtcNow-$start).TotalSeconds
if($age0 -lt -1){throw 'Invalid launch time'}
function Get-GuardReading($row){
    $group=$null
    if($row.LauncherAlive -eq $true){
        try {$group=Measure-FeaJobGroup $launch.LauncherPID $start}
        catch {Write-Warning 'Could not verify launcher tree. No control action.'}
    }
    $verified=$null -ne $group -and $row.Job -ceq $job -and $row.PlanSha256 -ieq $ExpectedPlanSha256
    $age=$age0+$elapsed.Elapsed.TotalSeconds
    $usage=Measure-FeaFolderGiB $row.WorkingDirectory
    $scratch=Measure-FeaFolderGiB $row.Scratch
    $free=$row.Machine.AvailableMemoryMiB
    $checks=@{ProcessRAM=($MaxGroupMiB -and $group.WorkingSetMiB -ge $MaxGroupMiB)
        FreeRAM=($MinFreeMiB -and $null -ne $free -and $free -lt $MinFreeMiB)
        Work=($MaxWorkGiB -and $null -ne $usage -and $usage -ge $MaxWorkGiB)
        Scratch=($MaxScratchGiB -and $null -ne $scratch -and $scratch -ge $MaxScratchGiB)
        Budget=($BudgetSeconds -and $age -ge $BudgetSeconds-$StopMarginSeconds-$HoldSeconds)}
    foreach($v in $row.Volumes){$checks["Disk_"+$v.Volume]=($MinDiskGiB -and $null -ne $v.FreeBytes -and $v.FreeBytes -lt $MinDiskGiB*1GB)}
    # Adaptive headroom is advisory. Only explicitly authorized guard checks can stop a job.
    $budget=$plan.Resources.MemoryBudget
    if ($verified -and $budget -and $group.WorkingSetMiB -gt $budget.EffectiveMiB) {
        $row.Warnings+=@('Observed working set exceeds the preview budget. Review actual headroom.')
    }
    $warning=$row.Warnings.Count -gt 0 -or ($MaxGroupMiB -and $group.WorkingSetMiB -ge .8*$MaxGroupMiB) -or ($null -eq $free) -or ($null -eq $usage) -or ($null -eq $scratch)
    [pscustomobject]@{Time=[DateTimeOffset]::UtcNow;Verified=$verified;AgeSeconds=$age;Group=$group;FreeMiB=$free;Volumes=$row.Volumes;WorkGiB=$usage;ScratchGiB=$scratch;Checks=$checks;Warning=$warning;HostLoad=$row.Machine.MeanProcessorLoadPercent;Progress=$row.LastStatusLine;Accepted=$row.LastAcceptedStandardLine;Status=$row.Status;Messages=$row.Warnings}
}
$peak=@{GroupMiB=$null;WorkGiB=$null;ScratchGiB=$null;MinAvailableMiB=$null}
$last=''; $lastMove=0.0; $nextReview=0.0; $reviewing=$false
do {
    $row=& $observer @opts
    $m=Get-GuardReading $row
    if($m.Verified){
        foreach($pair in @(@('GroupMiB',$m.Group.WorkingSetMiB),@('WorkGiB',$m.WorkGiB),@('ScratchGiB',$m.ScratchGiB))){
            if($null -ne $pair[1] -and ($null -eq $peak[$pair[0]] -or $pair[1] -gt $peak[$pair[0]])){$peak[$pair[0]]=$pair[1]}
        }
        if($null -ne $m.FreeMiB -and ($null -eq $peak.MinAvailableMiB -or $m.FreeMiB -lt $peak.MinAvailableMiB)){$peak.MinAvailableMiB=$m.FreeMiB}
    }
    $now=$elapsed.Elapsed.TotalSeconds
    if($m.Progress -ne $last){$lastMove=$now; $last=$m.Progress}
    $quiet=$now-$lastMove -ge $ReviewSeconds
    $d=Get-FeaResourceDecision $clock $now $m.Checks $m.Verified $HoldSeconds $StableSeconds (!$m.Progress) ($m.Warning -or $quiet)
    $end=$row.LauncherAlive -ne $true
    $review=$d.Review -or $quiet -or $sent
    $sample=[ordered]@{Job=$job;Reading=$m;Decision=$d;NoProgressSeconds=($now-$lastMove);StopRequested=$sent}
    [IO.File]::AppendAllText($log, (ConvertTo-Json $sample -Depth 9 -Compress)+[Environment]::NewLine)
    if($end -or $now -ge $nextReview -or ($review -and !$reviewing)){
        [pscustomobject]$sample
        $nextReview=$now+$(if($review){[math]::Min($ReviewSeconds,15)}else{$ReviewSeconds})
    }
    $reviewing=$review
    if(!$sent -and $AllowControlledStop -and !$end -and $d.Sustained.Count){
        $one=& $observer @opts -ReviewStop -ExpectedPlanSha256 $ExpectedPlanSha256
        if($one.StopReview.IdentityMatched){
            $check=Get-GuardReading $one
            $repeat=@($d.Sustained | Where-Object {$check.Checks[$_]})
            $two=& $observer @opts -ReviewStop -ExpectedPlanSha256 $ExpectedPlanSha256
            if($check.Verified -and $repeat.Count -and $two.StopReview.IdentityMatched -and
               $one.StopReview.ControlSha256 -ceq $two.StopReview.ControlSha256 -and
               $one.StopReview.ListenerPID -eq $two.StopReview.ListenerPID -and
               $two.WorkingDirectory -ieq $plan.Plan.WorkingDirectory -and $two.LauncherPID -eq $launch.LauncherPID -and
               $two.StopReview.Preview.Launcher -ieq $plan.Plan.Launcher -and
               $two.Job -ceq $job -and $two.Scratch -ieq $plan.Plan.Scratch -and
               $elapsed.Elapsed.TotalSeconds-$now -le $d.NextSeconds+5){
                # CreateNew reserves a single request across restarts and concurrent watchers.
                Write-FeaRecord $stopPath ([ordered]@{Policy=$policy;Reasons=$repeat;Evidence=$check;Control=$two.StopReview;Status='Requested'})
                $sent=$true
                Push-Location -LiteralPath $two.WorkingDirectory
                try {
                    & $two.StopReview.Preview.Launcher terminate "job=$job" *> (Join-Path $Journal "guard-$session-response.txt")
                    Write-FeaRecord (Join-Path $Journal "guard-$session-return.json") @{Code=$LASTEXITCODE;TerminalConfirmed=$false}
                } finally {Pop-Location}
            } else {$clock.Clear()}
        } else {$clock.Clear()}
    }
    if($end){break}
    Start-Sleep -Seconds $d.NextSeconds
} while($true)
Write-FeaRecord (Join-Path $Journal "guard-$session-end.json") @{Status=$row.Status;LockPresent=$row.LockFilePresent;ExitCode=$row.LauncherExitCode;StopRequested=$sent;TargetVerified=$false;Observations=$log;SampleExtrema=$peak;ExplicitStepMemory=$row.ExplicitStepMemory}
if ($plan.Plan.StudyKey -and $plan.Phase -eq 'Analysis') {
    try {
        $null=& (Join-Path $PSScriptRoot 'Save-FeaPerformance.ps1') -Journal $Journal -ExpectedPlanSha256 $ExpectedPlanSha256
    } catch { Write-Warning "Performance summary deferred: $_" }
}
