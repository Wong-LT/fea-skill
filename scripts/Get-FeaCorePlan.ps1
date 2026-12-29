#Requires -Version 7.2
# Offline comparison only. No launcher or scheduler access.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string[]]$BaselineMsg,
    [Parameter(Mandatory)][ValidateRange(1,1048576)][int]$Cores,
    [Parameter(Mandatory)][ValidateRange(1,1048576)][int]$CpuLimit,
    [Parameter(Mandatory)][ValidateRange(1,2147483647)][int]$TotalMemoryMiB,
    [Parameter(Mandatory)][ValidateRange(1,2147483647)][int]$AvailableMemoryMiB,
    [ValidateRange(1,2147483647)][int]$MemoryLimitMiB,
    [ValidateRange(0,2147483647)][int]$ReserveMiB=4096,
    [ValidateSet('Low','Medium','High')][string]$ResourceTier='Medium',
    [int[]]$Candidates,
    [hashtable]$Capacity=@{},
    [ValidateRange(0,1)][double]$Overhead=0.02,
    [ValidateRange(0,31536000)][double]$FixedSeconds=0,
    [string]$TargetDat
)
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'Abaqus.Common.ps1')
. (Join-Path $PSScriptRoot 'AdaptiveResources.ps1')
if ($AvailableMemoryMiB -gt $TotalMemoryMiB) { throw 'Inconsistent execution-node memory.' }
$limit=[math]::Min($CpuLimit,$Cores)
$machine=[pscustomobject]@{TotalMemoryMiB=$TotalMemoryMiB; AvailableMemoryMiB=$AvailableMemoryMiB}
$budget=Get-FeaMemoryBudget $machine $ResourceTier $ReserveMiB
if ($MemoryLimitMiB) { $budget.EffectiveMiB=[math]::Min([double]$MemoryLimitMiB,$budget.EffectiveMiB) }
$records=@(foreach ($file in ($BaselineMsg | ForEach-Object { Get-Item -LiteralPath $_ } | Sort-Object LastWriteTimeUtc -Descending)) {
    if ($file.Extension -ine '.msg') { throw 'Pass a completed Standard MSG and its adjacent DAT.' }
    $pr=Read-FeaStandardProfile $file.DirectoryName $file.BaseName
    if (!$pr.Completed -or !$pr.PeakIterationFlops -or !$pr.MatrixFlops -or !$pr.CpuSeconds -or
        $pr.Hosts -ne 1 -or $pr.RanksPerHost -ne 1 -or !$pr.ObservedCpus) {
        throw "Incomplete or incompatible single-node timing evidence in $($file.Name)."
    }
    $pr
})
$target=if ($TargetDat) { Get-FeaDatEstimate $TargetDat }
if ($TargetDat -and !$target) { throw 'No unambiguous memory and work estimate in the target DAT.' }
$estimate=if ($target) { $target } else { $records[0] }
if ($budget.EffectiveMiB -lt $estimate.MinimumMB) { throw 'Standard minimum exceeds available job memory.' }
$advice=Get-FeaCoreForecast -Profiles $records -Limit $limit -Tier $ResourceTier -Candidates $Candidates -Capacity $Capacity -TargetEstimate $target -Overhead $Overhead -FixedSeconds $FixedSeconds
if (!$advice) { throw 'Use comparable, completed profiles on the same platform within the CPU allowance.' }
$flags=@()
if ($advice.MeasuredLevels -lt 3) { $flags+='ScalingAssumptionsNotCalibrated' }
if ($advice.OutOfCoreObserved -or $budget.EffectiveMiB -lt $estimate.MinimizeIoMB) { $flags+='CheckOutOfCoreAndScratch' }
if ($target) { $flags+='AssumesComparableIterationCount' }
[pscustomobject]@{
    Cpus=$advice.Cpus; MemoryBudget=$budget; MinimumMB=$estimate.MinimumMB
    MemoryToMinimizeIoMB=$estimate.MinimizeIoMB; Forecast=$advice; Review=$flags
}

