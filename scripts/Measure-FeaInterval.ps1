# A window is a set of ordered, disjoint ranges in one analysis step.
# Use endpoints recorded by the solver; a gap between ranges contributes no work or time.
function Measure-FeaInterval {
    param([string]$Path, [string]$Solver, [int]$Step, [string[]]$Ranges,
          [hashtable]$StandardClock, [bool]$Active)

    $points=@{}
    $previousEnd=$null
    $spans=foreach ($range in $Ranges) {
        if ($range -notmatch '\A(\d+)-(\d+)\z') { throw 'Use start-end increment ranges.' }
        $first=[long]$Matches[1]
        $last=[long]$Matches[2]
        if ($first -ge $last -or ($null -ne $previousEnd -and $first -lt $previousEnd)) {
            throw 'Use increasing, non-overlapping ranges.'
        }
        $previousEnd=$last
        $points[$first]=$null
        $points[$last]=$null
        [pscustomobject]@{First=$first; Last=$last}
    }
    $currentStep=0
    $latest=-1L
    $lineNumber=0
    $restart=@()
    $externalStop=$false
    foreach ($line in [IO.File]::ReadLines($Path)) {
        $lineNumber++
        if ($line -match '^\s*\*+ERROR:\s*Process terminated by external request') { $externalStop=$true }
        if ($Solver -eq 'Explicit') {
            if ($line -match '^\s*STEP\s+(\d+)\s+ORIGIN\b') { $currentStep=[int]$Matches[1] }
            if ($currentStep -ne $Step) { continue }
            if ($line -match '^\s*Restart Number\s+\d+\s+at\s+') { $restart+=$latest; continue }
            if ($line -notmatch '^\s*(\d+)\s+([0-9.Ee+-]+)\s+[0-9.Ee+-]+\s+(\d+):([0-5]\d):([0-5]\d)\s') { continue }
            $inc=[long]$Matches[1]
            $position=[double]$Matches[2]
            $seconds=3600*[long]$Matches[3]+60*[int]$Matches[4]+[int]$Matches[5]
        } else {
            # An unsuccessful Standard attempt (e.g. 1U) never defines an endpoint.
            if ($line -notmatch '^\s*(\d+)\s+(\d+)\s+\d+\s+\d+\s+\d+\s+\d+\s+[0-9.Ee+-]+\s+([0-9.Ee+-]+)') { continue }
            if ([int]$Matches[1] -ne $Step) { continue }
            $inc=[long]$Matches[2]
            $position=[double]$Matches[3]
            $seconds=$StandardClock[$inc]
        }
        if ($inc -lt $latest) { throw 'Ambiguous increment order in the selected step.' }
        $latest=$inc
        if (!$points.ContainsKey($inc)) { continue }
        if ($points[$inc] -or $null -eq $seconds) { throw "Ambiguous or missing clock at increment $inc." }
        $points[$inc]=[pscustomobject]@{Position=$position; Seconds=$seconds; Line=$lineNumber}
    }
    if ($Active -and $latest -le $previousEnd) { throw 'Wait for confirmed progress beyond the selected interval.' }

    $elapsed=0.0
    $units=0L
    $signature=@()
    $details=foreach ($span in $spans) {
        $a=$points[$span.First]
        $b=$points[$span.Last]
        if (!$a -or !$b -or $b.Position -le $a.Position -or $b.Seconds -le $a.Seconds) {
            throw 'Interval endpoints must exist and show positive progress and elapsed time.'
        }
        foreach ($inc in $restart) {
            if ($inc -ge $span.First -and $inc -le $span.Last) { throw 'Exclude the restart write and its enclosing interval.' }
        }
        $dt=$b.Seconds-$a.Seconds
        $elapsed+=$dt
        $units+=$span.Last-$span.First
        $signature+="$($span.First)-$($span.Last)@$($a.Position)-$($b.Position)"
        [pscustomobject]@{
            First=$span.First; Last=$span.Last; StartPosition=$a.Position; EndPosition=$b.Position
            StartLine=$a.Line; EndLine=$b.Line; Seconds=$dt
        }
    }
    if ($elapsed -le 0) { throw 'No measurable interval.' }
    $clock=if ($Solver -eq 'Explicit') { 'STA' } else { 'GuardAccepted' }
    [pscustomobject]@{
        Key="$Solver|$clock|$Step|$($signature -join ',')"; Step=$Step; Clock=$clock
        Ranges=@($details); WorkUnits=$units; ElapsedSeconds=$elapsed
        Rate=$units/$elapsed; ExternalStop=$externalStop
    }
}
