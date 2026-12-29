# Local performance history is independent of the public knowledge library.
function Get-FeaMemoryBudget {
    param($Machine, [ValidateSet('Low','Medium','High')][string]$Tier, [int]$ReserveMiB)
    $percent = @{Low=30; Medium=60; High=80}[$Tier]
    $limit = [math]::Floor($Machine.TotalMemoryMiB * $percent / 100)
    $headroom = [math]::Max(0.0, [double]$Machine.AvailableMemoryMiB - $ReserveMiB)
    [pscustomobject]@{
        Tier=$Tier; Percent=$percent; TierMiB=$limit; ReserveMiB=$ReserveMiB
        EffectiveMiB=[math]::Floor([math]::Min($limit,$headroom))
    }
}

function Get-FeaHistoryFolder {
    param($Machine, [string]$Solver, [string]$StudyKey)
    $local=[Environment]::GetFolderPath('LocalApplicationData')
    if (!$local) { throw 'Local application data directory is unavailable.' }
    $root = [IO.Path]::Combine($local,'fea-skill','performance')
    $identity = @($Machine.Machine,$Machine.Cores,$Machine.Threads,$Machine.TotalMemoryMiB,
        $Machine.ProcessorName,$Solver,$StudyKey) -join '|'
    Join-Path $root (Get-FeaStringHash $identity)
}

function Get-FeaMedian {
    param([double[]]$Values)
    $sorted = @($Values | Sort-Object)
    $middle = [int][math]::Floor($sorted.Count / 2)
    if ($sorted.Count % 2) { return $sorted[$middle] }
    return ($sorted[$middle-1]+$sorted[$middle])/2
}

# Compare equivalent work on each platform separately. Missing overhead means
# solver-only timing. Matrix time is already included in solver wall time.
function Get-FeaTurnaroundEstimate {
    param([Parameter(Mandatory)][double]$SolverSeconds,
          [double]$MatrixSeconds, [double]$WaitSeconds, [double]$OtherSeconds,
          [double]$ReferenceSeconds)
    foreach ($number in @($SolverSeconds,$MatrixSeconds,$WaitSeconds,$OtherSeconds,$ReferenceSeconds)) {
        if ($number -lt 0 -or [double]::IsNaN($number) -or [double]::IsInfinity($number)) {
            throw 'Expected finite nonnegative times in seconds.'
        }
    }
    if ($SolverSeconds -le 0 -or $MatrixSeconds -gt $SolverSeconds) { throw 'Invalid solver time breakdown.' }
    $complete=$PSBoundParameters.ContainsKey('WaitSeconds') -and $PSBoundParameters.ContainsKey('OtherSeconds')
    $total=$SolverSeconds+$WaitSeconds+$OtherSeconds
    [pscustomobject]@{
        SolverSeconds=$SolverSeconds
        MatrixSeconds=if ($PSBoundParameters.ContainsKey('MatrixSeconds')) { $MatrixSeconds }
        NonMatrixSeconds=if ($PSBoundParameters.ContainsKey('MatrixSeconds')) { $SolverSeconds-$MatrixSeconds }
        WaitSeconds=if ($PSBoundParameters.ContainsKey('WaitSeconds')) { $WaitSeconds }
        OtherSeconds=if ($PSBoundParameters.ContainsKey('OtherSeconds')) { $OtherSeconds }
        TurnaroundSeconds=if ($complete) { $total }
        BreakEvenOverheadSeconds=if ($ReferenceSeconds) { $ReferenceSeconds-$SolverSeconds }
        NetSecondsSaved=if ($complete -and $ReferenceSeconds) { $ReferenceSeconds-$total }
    }
}

# Estimate additional process and host headroom from matched completed runs.
function Get-FeaStandardBudget {
    param($Budget,$Machine,$Samples,[int]$Demand,[int]$Minimum,[int]$IoTarget)
    $processExtra=0.0
    $hostExtra=0.0
    foreach ($sample in $Samples) {
        if (!$sample.MemoryMB) { continue }
        $processExtra=[math]::Max($processExtra,([double]$sample.PeakMiB-$sample.MemoryMB))
        if ($sample.HostAvailableMiB -and $null -ne $sample.MinimumFreeMiB) {
            $drop=[double]$sample.HostAvailableMiB-$sample.MinimumFreeMiB
            $hostExtra=[math]::Max($hostExtra,($drop-$sample.MemoryMB))
        }
    }
    # The whole-host decline already includes the process. Do not add them.
    $hostExtra=[math]::Ceiling([math]::Max($processExtra,$hostExtra))
    $processExtra=[math]::Ceiling($processExtra)
    $cap=[double]$Budget.EffectiveMiB
    if ($null -ne $Budget.TierMiB -and $null -ne $Machine.AvailableMemoryMiB) {
        $cap=[math]::Min($cap,($Budget.TierMiB-$processExtra))
        $cap=[math]::Min($cap,($Machine.AvailableMemoryMiB-$Budget.ReserveMiB-$hostExtra))
    }
    $cap=[math]::Max(0.0,[math]::Floor($cap))
    $target=[math]::Max($Demand,$Minimum)
    $mode='Demand'
    if ($IoTarget -gt $target) {
        if ($IoTarget -le $cap) {
            $target=$IoTarget
            $mode='FitIoTarget'
        } elseif ($cap -gt $target) {
            # Without enough memory to cross the in-core threshold, leave
            # headroom. Extra allocation approaches the cap logarithmically.
            $room=$cap-$target
            $ratio=([double]$IoTarget-$target)/$room
            $target+=[int][math]::Floor($room*(1-1/(1+[math]::Log(1+$ratio))))
            $mode='PartialIoTarget'
        }
    }
    if ($target -gt $cap) { $mode='HeadroomLimit' }
    [pscustomobject]@{
        TargetMiB=[int][math]::Min([double]$target,$cap)
        ProcessExtraMiB=$processExtra; HostExtraMiB=$hostExtra; SafeLimitMiB=$cap
        MinimumMiB=$Minimum; MinimizeIoMiB=$IoTarget; Mode=$mode
    }
}


. (Join-Path $PSScriptRoot 'StandardScaling.ps1')

function Get-FeaResourceAdvice {
    param($Machine, $Budget, [int]$CpuLimit, [int]$InitialCpus, [int]$DemandMiB,
          [int]$MinimumMB, [int]$MinimizeIoMB, [object[]]$History, [string]$Solver,
          [double]$TargetWorkUnits=0, $TargetEstimate=$null, [hashtable]$Capacity=@{})
    if ($TargetEstimate -and $Solver -eq 'Standard') {
        if (!$MinimumMB) { $MinimumMB=$TargetEstimate.MinimumMB }
        if (!$MinimizeIoMB) { $MinimizeIoMB=$TargetEstimate.MinimizeIoMB }
    }
    $physical = [math]::Min([int]$Machine.Cores, $CpuLimit)
    if ($physical -lt 1) { throw 'Check physical core inventory and CPU allowance.' }
    $load = $Machine.MeanProcessorLoadPercent
    $limit = $physical
    if ($null -ne $load) {
        $idle = [math]::Floor($Machine.Cores * (100-[double]$load) / 100)
        $limit = [math]::Min($physical,[int][math]::Max(1.0,$idle))
    }
    # Compare rates within a single scope. Whole jobs and increments have different units.
    $eligible = @($History | Where-Object {
        $_.Solver -eq $Solver -and $_.Cpus -gt 0 -and $_.Rate -gt 0 -and $_.Cpus -le $physical -and
        ($null -eq $_.ObservedCpus -or $_.ObservedCpus -eq $_.Cpus) -and
        ![double]::IsInfinity([double]$_.Rate) -and ![double]::IsNaN([double]$_.Rate)
    })
    $usable = @($eligible | Where-Object {
        !$_.SampleKind -and $_.Verified -is [bool] -and $_.Verified -and $_.Status -eq 'Completed'
    } | Sort-Object CompletedUtc -Descending)
    $whole=$usable
    $scope='WholeRun'
    $intervalKey=$null
    if (@($usable | Group-Object Cpus).Count -lt 2) {
        $windows=@($eligible | Where-Object {
            $_.SampleKind -eq 'Interval' -and $_.IntervalVerified -is [bool] -and $_.IntervalVerified -and
            $_.Interval.Key -and $_.IntervalEvidence -and $_.PlanSha256 -and $_.ObservedCpus -eq $_.Cpus -and
            $_.Interval.WorkUnits -eq $_.WorkUnits -and $_.Interval.ElapsedSeconds -eq $_.ElapsedSeconds -and
            $_.ElapsedSeconds -gt 0 -and $_.WorkUnits -gt 0 -and
            [math]::Abs($_.Rate - $_.WorkUnits/$_.ElapsedSeconds) -lt 1e-9
        } | Sort-Object ObservedUtc -Descending)
        # Prefer the broadest CPU comparison, then the largest matched sample and newest evidence.
        $pairs=foreach ($window in ($windows | Group-Object { $_.Interval.Key })) {
            $count=@($window.Group | Group-Object Cpus).Count
            if ($count -ge 2) {
                [pscustomobject]@{Key=$window.Name; Rows=$window.Group; Levels=$count
                                  Units=$window.Group[0].WorkUnits; Latest=$window.Group[0].ObservedUtc}
            }
        }
        $chosen=$pairs | Sort-Object Levels,Units,Latest -Descending | Select-Object -First 1
        if ($chosen) {
            $scope='Interval'
            $intervalKey=$chosen.Key
            $usable=@($chosen.Rows)
        }
    }
    if (!$usable.Count) { $scope='NoComparableData' }
    $groups = @($usable | Group-Object Cpus | Sort-Object { [int]$_.Name })
    # Balance time and assigned core-seconds via a weighted geometric mean in log space.
    # With equal work the equivalent normalized score is throughput / cores^weight.
    $weight=switch ($Budget.Tier) { 'Low' {0.5} 'High' {0.0} default {0.2} }
    $reason='InitialEstimate'
    $selected=[math]::Min($InitialCpus,$limit)
    $gain=$null
    $rates=@()
    $basis=@()
    $projection=$null
    $review=@()
    foreach ($g in $groups) {
        $recent=@($g.Group | Select-Object -First 5)
        $cores=[int]$g.Name
        $rate=Get-FeaMedian $recent.Rate
        if (!$rates.Count) { $baseRate=$rate; $baseCores=$cores }
        $rates += [pscustomobject]@{
            Cpus=$cores; Rate=$rate; N=$recent.Count
            InputPlans=@($recent | ForEach-Object { $_.PlanSha256 })
            CoreSecondsPerUnit=$cores/$rate
            SpeedChangePercent=[math]::Round(100*($rate/$baseRate-1),3)
            TimeSavedPercent=[math]::Round(100*(1-$baseRate/$rate),3)
            CoreTimeChangePercent=[math]::Round(100*(($cores/$baseCores)*($baseRate/$rate)-1),3)
            WithinLoadLimit=($cores -le $limit)
        }
        if ($cores -gt $limit) { continue }
        if (!$basis.Count) {
            $selected=$cores
            $basis=$recent
            $best=$rate
            $reason='MeasuredBaseline'
            continue
        }
        $gain=[math]::Round(100*($rate/$best-1),4)
        $worthwhile=($rate/$best -ge [math]::Pow($cores/[double]$selected,$weight))
        if ($gain -ge 5 -and $worthwhile) {
            $basis=$recent
            $selected=$cores
            $best=$rate
            $reason=if ($gain -ge 20) {'StrongGain'} else {'KeepGain'}
        } else {
            $reason=if ($gain -lt 0) {'Rollback'} elseif ($gain -lt 5) {'Plateau'} else {'Marginal'}
        }
    }
    $peak=$null
    $measured=$null
    $targetSeconds=$null
    $costChange=$null
    $timing=$null
    if ($basis.Count) {
        $measured=$selected
        $last=$basis[0]
        $peak=($basis | Measure-Object PeakMiB -Maximum).Maximum
        if (!$DemandMiB) { $DemandMiB=[int]$last.MemoryMB }
        $previous=@($rates | Where-Object { $_.Cpus -lt $measured })
        if ($rates.Count -gt 1) {
            $costChange=[math]::Round(100*($measured/$best/$rates[0].CoreSecondsPerUnit-1),3)
        }
        if ($scope -eq 'Interval') {
            $targetSeconds=$last.WorkUnits/$best
        } elseif ($TargetWorkUnits -gt 0) {
            $targetSeconds=$TargetWorkUnits/$best
        } elseif ($last.WorkUnits -gt 0) {
            $targetSeconds=$last.WorkUnits/$best
        }
        if ($last.Pressure -or $last.Bottleneck -in 'IO','Memory','Other') {
            $reason='ReviewPressure'
        } elseif ($reason -eq 'MeasuredBaseline' -and !$last.SustainedBusy) {
            $reason='CheckScalingOrIO'
        } elseif ($reason -in 'MeasuredBaseline','StrongGain' -and $last.SustainedBusy -and
                  $null -ne $load -and $selected -lt $limit -and $selected -eq $rates[-1].Cpus) {
            # A single point only supports a trial. Two measured points allow
            # a local Amdahl fit for one bounded step, never a guaranteed ETA.
            $step=if ($previous.Count) { [int][math]::Ceiling($selected/2) } else { $selected }
            $trial=[math]::Min($limit,($selected+$step))
            $tryNext=$true
            if ($previous.Count) {
                $lower=$previous[-1]
                $speed=$best/$lower.Rate
                $ratio=$selected/[double]$lower.Cpus
                $serial=[math]::Max(0.0,(($ratio/$speed-1)/($ratio-1)))
                $factor=1/($serial+(1-$serial)*$lower.Cpus/$trial)
                $expected=$factor/[math]::Min($speed,$ratio)
                $tryNext=$expected -ge [math]::Max(1.05,[math]::Pow($trial/[double]$selected,$weight))
                $projection=[pscustomobject]@{
                    TrialCpus=$trial; FromCpus=$selected
                    EstimatedGainPercent=[math]::Round(100*($expected-1),3)
                    EstimatedCoreTimeChangePercent=[math]::Round(100*($trial/$selected/$expected-1),3)
                    EstimatedSeconds=if ($targetSeconds) { [math]::Round($targetSeconds/$expected,2) }
                }
            }
            if ($tryNext) { $selected=$trial; $reason='Trial' }
        }
    } elseif ($rates.Count -or $InitialCpus -gt $limit) {
        $selected=$limit
        $reason='HostLimit'
    }
    # Use complete, same-group measurements for capacity. A partial interval
    # may compare rates, but cannot establish end-of-run space requirements.
    $complete=@($whole | Where-Object { $_.Cpus -eq $measured } | Select-Object -First 5)
    if (!$complete.Count) { $complete=@($whole | Select-Object -First 5) }
    $scratch=($complete | Where-Object { $null -ne $_.ScratchPeakGiB } | Measure-Object ScratchPeakGiB -Maximum).Maximum
    $memory=[math]::Max($MinimumMB,$DemandMiB)
    $sizing=$null
    if ($Solver -eq 'Standard') {
        $matchedData=@($complete | Where-Object { $_.StandardProfile })
        if ($matchedData.Count) {
            $priorProfile=$matchedData[0].StandardProfile
            if (!$MinimumMB) { $MinimumMB=[int]$priorProfile.MinimumMB }
            if (!$MinimizeIoMB) { $MinimizeIoMB=[int]$priorProfile.MinimizeIoMB }
            if ($priorProfile.SolverSeconds -gt 0) {
                $timing=Get-FeaTurnaroundEstimate -SolverSeconds $priorProfile.SolverSeconds
                if ($null -ne $priorProfile.MatrixSeconds -and $priorProfile.MatrixSeconds -le $priorProfile.SolverSeconds) {
                    $timing=Get-FeaTurnaroundEstimate -SolverSeconds $priorProfile.SolverSeconds -MatrixSeconds $priorProfile.MatrixSeconds
                }
                $timing | Add-Member -NotePropertyName PlanSha256 -NotePropertyValue $matchedData[0].PlanSha256
            }
        }
        $sizing=Get-FeaStandardBudget $Budget $Machine $complete $DemandMiB $MinimumMB $MinimizeIoMB
        $memory=$sizing.TargetMiB
        if ($MinimumMB -gt $sizing.SafeLimitMiB) { $review+='StandardMinimumExceedsBudget' }
        if ($sizing.Mode -eq 'HeadroomLimit') { $review+='RequestedMemoryExceedsBudget' }
        if ($MinimizeIoMB -gt $memory) { $review+='AssessScratchAndOutOfCoreCost' }
    } elseif ($memory -gt $Budget.EffectiveMiB) {
        $review+='RequestedMemoryExceedsBudget'
    }
    if ($memory -le 0) { throw 'No usable memory allocation. Check demand, budget and headroom.' }
    if ($null -ne $peak -and $peak -gt $Budget.EffectiveMiB) { $review+='MeasuredPeakExceedsBudget' }
    if ($null -eq $load) { $review+='HostLoadUnknown' }
    if ($Machine.ActiveNative.Count) { $review+='RecheckAfterActiveJob' }
    if ($review.Count -and $reason -eq 'Trial') {
        $reason='ReviewBeforeTrial'
        $selected=$measured
    }
    # Existing interval decisions remain local to their measured phase.
    $forecast=$null
    if ($Solver -eq 'Standard' -and $scope -eq 'WholeRun' -and $measured) {
        $native=@($whole | Where-Object {
            $_.StandardProfile.Completed -and $_.ObservedCpus -eq $_.Cpus -and
            $_.StandardProfile.ObservedCpus -eq $_.Cpus -and
            $_.WorkUnits -eq $last.WorkUnits -and
            [math]::Abs($_.StandardProfile.SolverSeconds-$_.ElapsedSeconds) -le 1.0
        } | ForEach-Object { $_.StandardProfile })
        if ($native.Count) {
            $forecast=Get-FeaCoreForecast -Profiles $native -Limit $limit -Tier $Budget.Tier -Capacity $Capacity -TargetEstimate $TargetEstimate
        }
        if ($forecast) {
            # Never discard a tested faster level, a pressure review or a rollback.
            $allMeasured=@($rates | Where-Object { $_.WithinLoadLimit }).Count
            $canProject=(!$review.Count -and !$last.Pressure -and !$forecast.OutOfCoreObserved -and
                $reason -notin 'Rollback','ReviewPressure','Plateau','Marginal' -and
                $allMeasured -eq $forecast.MeasuredLevels -and
                (!$TargetWorkUnits -or $TargetWorkUnits -eq $last.WorkUnits))
            if ($canProject -and $forecast.Source -eq 'Projected' -and $forecast.Cpus -gt $measured) {
                $next=$forecast.Candidates | Where-Object { $_.Cpus -eq $forecast.Cpus }
                $baseline=$forecast.Candidates | Where-Object { $_.Cpus -eq $measured }
                if ($baseline.SolverSeconds -ge 1.05*$next.SolverSeconds) {
                    $selected=$forecast.Cpus
                    $reason='NativeScalingTrial'
                    $projection=[pscustomobject]@{
                        TrialCpus=$selected; FromCpus=$measured; EstimatedSeconds=$next.SolverSeconds
                        EstimatedGainPercent=[math]::Round(100*($baseline.SolverSeconds/$next.SolverSeconds-1),3)
                        EstimatedCoreTimeChangePercent=[math]::Round(100*($next.SolverSeconds*$selected/($baseline.SolverSeconds*$measured)-1),3)
                    }
                }
            }
            if ($reason -eq 'Trial') {
                $reason='RetainMeasured'; $selected=$measured; $projection=$null
            }
        }
    }
    [pscustomobject]@{
        CoreForecast=$forecast
        Cpus=$selected; MemoryMB=[int][math]::Min([double]$memory,$Budget.EffectiveMiB)
        ComparisonScope=$scope; IntervalKey=$intervalKey
        Budget=$Budget; Reason=$reason; GainPercent=$gain; ComparableRates=$rates
        PhysicalAndLicenseLimit=$physical; LoadAdjustedLimit=$limit; PeakMiB=$peak
        MeasuredCpus=$measured; CoreCostWeight=$weight; MeasuredCoreTimeChangePercent=$costChange
        ReferenceWorkUnits=if ($targetSeconds) { if ($scope -eq 'WholeRun' -and $TargetWorkUnits) { $TargetWorkUnits } else { $last.WorkUnits } }
        ReferenceSeconds=if ($targetSeconds) { [math]::Round($targetSeconds,2) }
        Projection=$projection; StandardMemory=$sizing; PreviousStandardTime=$timing
        PriorScratchPeakGiB=$scratch; Review=$review
        PreviousBusyFraction=if ($basis.Count) { $last.BusyFraction }
        PreviousIOMiBps=if ($basis.Count) { $last.ProcessIOMiBps }
        PreviousBottleneck=if ($basis.Count) { $last.Bottleneck }
    }
}

