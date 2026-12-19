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

function Get-FeaResourceAdvice {
    param($Machine, $Budget, [int]$CpuLimit, [int]$InitialCpus, [int]$DemandMiB,
          [int]$MinimumMB, [int]$MinimizeIoMB, [object[]]$History, [string]$Solver)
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
        $_.Solver -eq $Solver -and $_.Cpus -gt 0 -and $_.Rate -gt 0 -and $_.Cpus -le $physical
    })
    $usable = @($eligible | Where-Object {
        !$_.SampleKind -and $_.Verified -is [bool] -and $_.Verified -and $_.Status -eq 'Completed'
    } | Sort-Object CompletedUtc -Descending)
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
    $reason = 'InitialEstimate'
    $gain = $null
    $selected = $InitialCpus
    $basis = @()
    $rates = @()
    foreach ($g in $groups) {
        $recent = @($g.Group | Select-Object -First 5)
        $rate = Get-FeaMedian $recent.Rate
        $rates += [pscustomobject]@{
            Cpus=[int]$g.Name; Rate=$rate; N=$recent.Count
            InputPlans=@($recent | ForEach-Object { $_.PlanSha256 })
        }
        if (!$basis.Count) {
            $selected = [int]$g.Name
            $basis = $recent
            $best = $rate
            $reason = 'MeasuredBaseline'
            continue
        }
        $gain = [math]::Round(100*($rate/$best-1),4)
        if ($gain -ge 10) {
            $basis = $recent
            $selected = [int]$g.Name
            $best = $rate
            $reason = if ($gain -ge 20) {'StrongGain'} else {'KeepGain'}
        } else {
            $reason = if ($gain -lt 0) {'Rollback'} elseif ($gain -lt 5) {'Plateau'} else {'Marginal'}
        }
    }
    $memory = [math]::Max($MinimumMB,$DemandMiB)
    $peak = $null
    if ($basis.Count) {
        $last = $basis[0]
        $peak = ($basis | Measure-Object PeakMiB -Maximum).Maximum
        if (!$DemandMiB) { $memory = [math]::Max($MinimumMB, [int]$last.MemoryMB) }
        if ($last.Pressure -or $last.Bottleneck -in 'IO','Memory','Other') {
            if ($Solver -eq 'Standard' -and $last.Bottleneck -eq 'IO' -and $MinimizeIoMB) {
                $memory = [math]::Max($memory,$MinimizeIoMB)
            }
            $reason = 'ReviewPressure'
        } elseif ($reason -in 'MeasuredBaseline','StrongGain' -and $last.SustainedBusy -and
                  $null -ne $load -and $selected -lt $limit) {
            $step = if ($groups.Count -eq 1) { $selected } else { [int][math]::Ceiling($selected/2) }
            $selected = [math]::Min($limit, ($selected+$step))
            $reason = 'Trial'
        }
    }
    if ($basis.Count -and $reason -eq 'MeasuredBaseline' -and !$basis[0].SustainedBusy) {
        $reason='CheckScalingOrIO'
    }
    if ($selected -gt $limit) { $reason = 'HostLimit'; $selected = $limit }
    # Working set includes overhead. Use it to check headroom, not as a solver allocation.
    if ($basis.Count -and $Solver -eq 'Standard' -and $MinimizeIoMB -and
        $peak -ge 0.9*$last.MemoryMB -and !$last.Pressure) {
        $memory=[math]::Max($memory,[math]::Min([double]$MinimizeIoMB,[math]::Ceiling(1.15*$peak)))
    }
    if ($memory -le 0) { throw 'Supply an initial memory demand in MiB.' }
    $review = @()
    if ($MinimumMB -gt $Budget.EffectiveMiB) { $review += 'StandardMinimumExceedsBudget' }
    if ($null -ne $peak -and $peak -gt $Budget.EffectiveMiB) { $review += 'MeasuredPeakExceedsBudget' }
    if ($memory -gt $Budget.EffectiveMiB) { $review += 'RequestedMemoryExceedsBudget' }
    if ($null -eq $load) { $review += 'HostLoadUnknown' }
    if ($Machine.ActiveNative.Count) { $review += 'RecheckAfterActiveJob' }
    if ($review.Count -and $reason -eq 'Trial') {
        $reason='ReviewBeforeTrial'
        $selected=[math]::Min([int]$basis[0].Cpus,$limit)
    }
    [pscustomobject]@{
        Cpus=$selected; MemoryMB=[int][math]::Min([double]$memory,$Budget.EffectiveMiB)
        ComparisonScope=$scope; IntervalKey=$intervalKey
        Budget=$Budget; Reason=$reason; GainPercent=$gain; ComparableRates=$rates
        PhysicalAndLicenseLimit=$physical; LoadAdjustedLimit=$limit; PeakMiB=$peak
        Review=$review
        PreviousBusyFraction=if ($basis.Count) { $basis[0].BusyFraction }
        PreviousIOMiBps=if ($basis.Count) { $basis[0].ProcessIOMiBps }
        PreviousBottleneck=if ($basis.Count) { $basis[0].Bottleneck }
    }
}
