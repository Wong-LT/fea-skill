# Native Abaqus/Standard measurements and bounded single-node projections.
# No solver, machine inventory or project knowledge lookup is performed here.
function Get-FeaDatEstimate {
    param([string]$DatPath)
    $table=Read-FeaMemoryEstimate -DatPath $DatPath
    if ($table.Status -ne 'Available') { return }
    $work=@($table.Rows | ForEach-Object { [double]($_.FloatingPointOperations -replace 'D','E') })
    [pscustomobject]@{
        MinimumMB=[int][math]::Ceiling([double]$table.MinimumMemoryRequiredMB)
        MinimizeIoMB=[int][math]::Ceiling([double]$table.MemoryToMinimizeIoMB)
        PeakIterationFlops=($work | Measure-Object -Maximum).Maximum
        Tables=$table.TableCount
    }
}

function Read-FeaStandardProfile {
    param([string]$Root,[string]$Job)
    $s=[ordered]@{}
    $dat=Join-Path $Root "$Job.dat"
    $msg=Join-Path $Root "$Job.msg"
    if ([IO.File]::Exists($dat) -and !([IO.File]::GetAttributes($dat) -band [IO.FileAttributes]::ReparsePoint)) {
        $estimate=Get-FeaDatEstimate $dat
        if ($estimate) {
            $s.MinimumMB=$estimate.MinimumMB
            $s.MinimizeIoMB=$estimate.MinimizeIoMB
            $s.PeakIterationFlops=$estimate.PeakIterationFlops
        }
    }
    if ([IO.File]::Exists($msg) -and !([IO.File]::GetAttributes($msg) -band [IO.FileAttributes]::ReparsePoint)) {
        $elapsed=0.0; $calls=0; $work=0.0; $pairs=0
        $flops=$null; $eq=$null; $shape=$null; $changed=$false
        $s.Completed=$false
        foreach ($line in [IO.File]::ReadLines($msg)) {
            if ($line -match '^\s*Abaqus\s+(\d{4}\S*)') { $s.Release=$Matches[1] }
            elseif ($line -match '(\d+) HOSTS? x (\d+) MPI RANKS? PER HOST x (\d+) THREADS? PER RANK') {
                $layout="$($Matches[1])/$($Matches[2])/$($Matches[3])"
                if ($shape -and $shape -ne $layout) { $changed=$true }
                $shape=$layout
                $s.Hosts=[int]$Matches[1]; $s.RanksPerHost=[int]$Matches[2]
                $s.ObservedCpus=$s.Hosts*$s.RanksPerHost*[int]$Matches[3]
            } elseif ($line -match 'NUMBER OF EQUATIONS:\s*(\d+)') {
                $eq=[long]$Matches[1]; $flops=$null
                if (!$s.FirstEquations) { $s.FirstEquations=$eq }
                if ($eq -gt $s.MaxEquations) { $s.MaxEquations=$eq }
            } elseif ($line -match 'NUMBER OF FLOPS:\s*([0-9.]+(?:[ED][+-]?\d+)?)') {
                $flops=[double]($Matches[1] -replace 'D','E')
            } elseif ($line -match 'SOLVER ELAPSED TIME:\s*(\d+(?:\.\d+)?)s\b') {
                $calls++; $elapsed+=[double]$Matches[1]
                if ($eq -gt 0 -and $flops -gt 0) { $pairs++; $work+=$flops }
                $flops=$null; $eq=$null
            } elseif ($line -match 'TOTAL CPU TIME \(SEC\)\s*=\s*([0-9.]+(?:[ED][+-]?\d+)?)') {
                $s.CpuSeconds=[double]($Matches[1] -replace 'D','E')
            } elseif ($line -match 'WALLCLOCK TIME \(SEC\)\s*=\s*(\d+)') {
                $s.SolverSeconds=[double]$Matches[1]
            } elseif ($line -match '(\d+)\s+INVOLVE MATRIX DECOMPOSITION') {
                $s.Decompositions=[int]$Matches[1]
            } elseif ($line -match 'OUT-OF-CORE SOLUTION') {
                $s.OutOfCoreObserved=$true
            } elseif ($line -match 'THE ANALYSIS HAS BEEN COMPLETED\s*$') {
                $s.Completed=$true
            } elseif ($line -match 'THE ANALYSIS HAS BEEN TERMINATED|^\s*\*{3}ERROR') {
                $s.Completed=$false
            }
        }
        if ($changed) { $s.ObservedCpus=$null }
        if ($calls -and $calls -eq $s.Decompositions -and $elapsed -le $s.SolverSeconds) {
            $s.MatrixSeconds=$elapsed
            if ($pairs -eq $calls -and $elapsed -gt 0) {
                $s.MatrixFlops=$work
                $s.MatrixGFlops=$work/$elapsed/1e9
            }
        }
    }
    if ($s.Count) { [pscustomobject]$s }
}

# For r = cores/base, T/Tbase = 1 - p*(1-1/r) + h*(r-1).
# One observation identifies neither parameter. Use a CPU-time proxy and
# a documented overhead scenario. Refit against independent CPU levels.
function Get-FeaScalingFit {
    param($Points,[double]$PriorShare,[double]$Overhead)
    $first=$Points[0]
    $p=$PriorShare; $h=$Overhead; $method='SinglePointScenario'
    if ($Points.Count -ge 2) {
        $xx=0.0; $xy=0.0; $yy=0.0; $xz=0.0; $yz=0.0
        foreach ($pt in $Points) {
            $r=$pt.Cpus/[double]$first.Cpus
            $x=1-1/$r; $y=1-$r; $z=1-$pt.Seconds/$first.Seconds
            $xx+=$x*$x; $xy+=$x*$y; $yy+=$y*$y; $xz+=$x*$z; $yz+=$y*$z
        }
        $det=$xx*$yy-$xy*$xy
        if ($Points.Count -ge 3 -and $det -gt 1e-10) {
            # Test the interior and all boundaries of 0<=p<=1, h>=0.
            $options=@(
                @{P=($xz*$yy-$yz*$xy)/$det; H=($xx*$yz-$xy*$xz)/$det}
                @{P=[math]::Min(1.0,[math]::Max(0.0,$xz/$xx)); H=0.0}
                @{P=0.0; H=[math]::Max(0.0,$yz/$yy)}
                @{P=1.0; H=[math]::Max(0.0,(($yz-$xy)/$yy))}
            )
            $best=[double]::PositiveInfinity
            foreach ($v in $options) {
                if ($v.P -lt 0 -or $v.P -gt 1 -or $v.H -lt 0) { continue }
                $err=$v.P*$v.P*$xx+2*$v.P*$v.H*$xy+$v.H*$v.H*$yy-2*($v.P*$xz+$v.H*$yz)
                if ($err -lt $best) { $best=$err; $p=$v.P; $h=$v.H }
            }
            $method='MultiLevelFit'
        } else {
            $p=[math]::Min(1.0,[math]::Max(0.0,(($xz-$h*$xy)/$xx)))
            $method='TwoLevelsFixedOverhead'
        }
    }
    [pscustomobject]@{Share=$p; Overhead=$h; Method=$method}
}


function Get-FeaCoreForecast {
    [CmdletBinding()]
    param([Parameter(Mandatory)][object[]]$Profiles,
          [Parameter(Mandatory)][ValidateRange(1,1048576)][int]$Limit,
          [ValidateSet('Low','Medium','High')][string]$Tier='Medium',
          [int[]]$Candidates, [hashtable]$Capacity=@{}, $TargetEstimate,
          [ValidateRange(0,1)][double]$Overhead=0.02,
          [ValidateRange(0,31536000)][double]$FixedSeconds=0)
    $valid=@($Profiles | Where-Object {
        $_.Completed -is [bool] -and $_.Completed -and $_.Hosts -eq 1 -and $_.RanksPerHost -eq 1 -and
        $_.ObservedCpus -ge 1 -and $_.ObservedCpus -le $Limit -and $_.Release -and
        $_.FirstEquations -gt 0 -and $_.MatrixFlops -gt 0 -and $_.MatrixSeconds -gt 0 -and
        $_.SolverSeconds -ge $_.MatrixSeconds -and $_.MatrixGFlops -gt 0 -and $_.PeakIterationFlops -gt 0 -and
        $_.CpuSeconds -gt 0 -and $_.CpuSeconds -le 1.01*$_.SolverSeconds*$_.ObservedCpus
    })
    if (!$valid.Count) { return }
    $key=$valid[0]
    # The caller supplies one verified workload/platform group. Also reject
    # mixed native releases, equation sets or in-core/out-of-core regimes.
    foreach ($s in $valid) {
        if ($s.Release -ne $key.Release -or $s.FirstEquations -ne $key.FirstEquations -or
            [bool]$s.OutOfCoreObserved -ne [bool]$key.OutOfCoreObserved) { return }
    }
    $points=@(foreach ($g in ($valid | Group-Object ObservedCpus | Sort-Object { [int]$_.Name })) {
        $rows=@($g.Group | Select-Object -First 5)
        [pscustomobject]@{Cpus=[int]$g.Name; Seconds=(Get-FeaMedian $rows.SolverSeconds)
            CpuSeconds=(Get-FeaMedian $rows.CpuSeconds); Matrix=(Get-FeaMedian $rows.MatrixSeconds)
            Work=(Get-FeaMedian $rows.MatrixFlops); Peak=(Get-FeaMedian $rows.PeakIterationFlops); N=$rows.Count}
    })
    $a=$points[0]; $base=$a.Cpus; $t=$a.Seconds
    if ($base -eq 1 -and $points.Count -eq 1) { return }
    $prior=if ($base -gt 1) { [math]::Max(0.0,[math]::Min(1.0,(($a.CpuSeconds/$t-1)/($base-1)))) } else {0.0}
    $fit=Get-FeaScalingFit $points $prior $Overhead
    $ratio=1.0
    if ($TargetEstimate) {
        if (!($TargetEstimate.PeakIterationFlops -gt 0) -or [double]::IsInfinity([double]$TargetEstimate.PeakIterationFlops)) { throw 'Missing target DAT work estimate.' }
        $ratio=$TargetEstimate.PeakIterationFlops/$a.Peak
    }
    # Scale only matrix work at constant iteration count. Native throughput
    # is an effective rate, not the hardware peak or an instruction counter.
    $gflops=$a.Work/$a.Matrix/1e9
    $matrix=$a.Work*$ratio/($gflops*1e9)
    $other=$t-$a.Matrix
    $total=$matrix+$other
    # Assign scalable work to the direct solver first. A new DAT changes
    # matrix work only. The maximum equation count is not an iteration count.
    $matrixParallel=[math]::Min([double]$a.Matrix,($t*$fit.Share))
    $otherParallel=$t*$fit.Share-$matrixParallel
    $matrixParallel*=$ratio
    $ceiling=[double]::PositiveInfinity
    foreach ($field in $Capacity.Keys) {
        if ($field -notin 'SustainedGFlops','BandwidthGiBps','ObservedBandwidthGiBps' -or
            !([double]$Capacity[$field] -gt 0) -or [double]::IsInfinity([double]$Capacity[$field])) {
            throw 'Use positive finite measured capacity values.'
        }
    }
    if ($Capacity.SustainedGFlops) { $ceiling=[double]$Capacity.SustainedGFlops/$gflops }
    if ($Capacity.BandwidthGiBps -or $Capacity.ObservedBandwidthGiBps) {
        if (!$Capacity.BandwidthGiBps -or !$Capacity.ObservedBandwidthGiBps) {throw 'Supply both bandwidth measurements.'}
        $ceiling=[math]::Min($ceiling,([double]$Capacity.BandwidthGiBps/$Capacity.ObservedBandwidthGiBps))
    }
    if ($ceiling -lt 1) {throw 'The hardware ceiling conflicts with its measured baseline.'}
    if (!$Candidates.Count) {
        $Candidates=@(1,2,3,4,6,8 | ForEach-Object { [math]::Min([int]($base*$_),$Limit) })
    }
    $levels=@(($Candidates + @($points.Cpus)) | Where-Object { $_ -ge $base -and $_ -le $Limit } | Sort-Object -Unique)
    $weight=switch ($Tier) { 'Low' {0.5} 'High' {0.0} default {0.2} }
    $bestScore=[double]::PositiveInfinity; $winner=$null; $fastest=$null
    $rows=@(foreach ($n in $levels) {
        $r=$n/[double]$base
        $factor=[math]::Min($ceiling,$r)
        $match=$points | Where-Object { $_.Cpus -eq $n } | Select-Object -First 1
        $measured=$null -ne $match -and !$TargetEstimate
        $seconds=$total-$matrixParallel*(1-1/$factor)-$otherParallel*(1-1/$r)+$total*$fit.Overhead*($r-1)
        if ($measured) { $seconds=$match.Seconds }
        $lo=$total-$matrix*(1-1/$factor)-0.40*$other*(1-1/$r)+0.01*$total*($r-1)
        $hi=$total-0.75*$matrix*(1-1/$factor)+0.04*$total*($r-1)
        $score=($seconds+$FixedSeconds)*[math]::Pow($r,$weight)
        $row=[pscustomobject]@{
            Cpus=$n; Source=if ($measured) {'Measured'} else {'Projected'}
            SolverSeconds=[math]::Round($seconds,2)
            CoreHours=[math]::Round(($seconds+$FixedSeconds)*$n/3600,4)
            OptimisticSeconds=if (!$measured) { [math]::Round([math]::Min($seconds,$lo),2) }
            ConservativeSeconds=if (!$measured) { [math]::Round([math]::Max($seconds,$hi),2) }
            CapacityLimited=(!$measured -and $factor -lt $r)
        }
        if (!$fastest -or $row.SolverSeconds -lt $fastest.SolverSeconds) { $fastest=$row }
        if ($score -lt $bestScore) { $winner=$row; $bestScore=$score }
        $row
    })
    [pscustomobject]@{
        Cpus=$winner.Cpus; Source=$winner.Source; Tier=$Tier; Limit=$Limit; FastestCpus=$fastest.Cpus
        Method=$fit.Method; MeasuredLevels=$points.Count; BaseCpus=$base
        ParallelShare=$fit.Share; TargetParallelShare=($matrixParallel+$otherParallel)/$total; Overhead=$fit.Overhead; FixedSeconds=$FixedSeconds
        Release=$key.Release; Equations=$key.FirstEquations; PeakIterationFlops=$a.Peak; MatrixFlops=$a.Work
        BaseSolverSeconds=$t; BaseMatrixSeconds=$a.Matrix; BaseCpuSeconds=$a.CpuSeconds
        EffectiveGFlops=[math]::Round($gflops,3); WorkRatio=$ratio; Capacity=$Capacity
        MemoryToMinimizeIoMB=if ($TargetEstimate) { $TargetEstimate.MinimizeIoMB } else { $key.MinimizeIoMB }
        OutOfCoreObserved=[bool]$key.OutOfCoreObserved; Candidates=$rows
    }
}

