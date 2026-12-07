# Windows PowerShell 5.1+
# Usage: .\Submit-Abaqus.ps1 'D:\Models\Test model.inp'
# Optional: -JobName Beam01 -Cpus 4 -MemoryMB 8192 -Abaqus 'C:\SIMULIA\Commands\abq2024.bat'
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$InputPath,
    [ValidateRange(0, 1024)]
    [int]$Cpus = 0,
    [string]$Abaqus,
    [ValidateRange(1, 2147483647)]
    [int]$MemoryMB,
    [string]$JobName
)

$ErrorActionPreference = 'Stop'
if ($env:OS -ne 'Windows_NT') {
    throw 'This launcher requires Windows.'
}
if (-not $InputPath) {
    $InputPath = Read-Host 'Enter the full path to the Abaqus .inp file'
}
$InputPath = $InputPath.Trim().Trim('"')
if ([string]::IsNullOrWhiteSpace($InputPath)) {
    throw 'No input file path was provided.'
}
$inp = Get-Item -LiteralPath $InputPath
if ($inp -isnot [System.IO.FileInfo] -or $inp.Extension -ine '.inp') {
    throw 'Input must be an existing .inp file.'
}
if ($inp.FullName.StartsWith('\\')) {
    throw 'Use a local path or map the network share to a drive letter first.'
}

if (-not $Abaqus) {
    $cmd = Get-Command -Name 'abaqus.bat', 'abq2024.bat', 'abaqus.exe', 'abq2024.exe' -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($cmd) {
        $Abaqus = $cmd.Source
    } else {
        foreach ($candidate in @(
            'C:\SIMULIA\Commands\abaqus.bat',
            'C:\SIMULIA\Commands\abq2024.bat'
        )) {
            if (Test-Path -LiteralPath $candidate -PathType Leaf) {
                $Abaqus = $candidate
                break
            }
        }
    }
}
if (-not $Abaqus) {
    throw 'Abaqus launcher not found. Specify -Abaqus "C:\path\to\abaqus.bat".'
}
$launcher = Get-Item -LiteralPath $Abaqus
if ($launcher -isnot [System.IO.FileInfo] -or $launcher.Extension -notin '.bat', '.cmd', '.exe') {
    throw '-Abaqus must point to an existing Abaqus .bat, .cmd or .exe launcher.'
}
# Batch launchers can re-expand shell metacharacters. Fail early for such paths.
if ($launcher.FullName -match '[%!"&|<>^()]' -or $inp.Name -match '[%!"&|<>^()]') {
    throw 'Use an Abaqus launcher path and an INP filename without CMD special characters.'
}

# Stay beside the input to preserve relative *INCLUDE paths.
# A fresh job name avoids overwriting earlier output or prompting to replace it.
$stem = $inp.BaseName -creplace '[^A-Za-z0-9_-]', '_'
if ($stem.Length -gt 40) { $stem = $stem.Substring(0, 40) }
$stem = $stem.Trim([char[]]'_-')
if (-not $stem) { $stem = 'model' }
if ($PSBoundParameters.ContainsKey('JobName') -and $JobName -cnotmatch '\A[A-Za-z][A-Za-z0-9_-]*\z') {
    throw 'JobName must start with an ASCII letter and use only ASCII letters, digits, underscores or hyphens.'
}
if ($JobName -match '\A(?:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])\z') { throw 'JobName is a reserved Windows device name.' }
do {
    $suffix = [Guid]::NewGuid().ToString('N').Substring(0, 12)
    $job = 'abq_{0}_{1}' -f $stem, $suffix
    if ($JobName) { $job = $JobName }
    $logName = "$job.console.log"
    $occupied = @(Get-ChildItem -LiteralPath $inp.DirectoryName -Filter "$job.*" -Force | Where-Object { $_.FullName -ne $inp.FullName })
    if ($JobName -and $occupied.Count) { throw "Job output already exists for $job in $($inp.DirectoryName)." }
} while ($occupied.Count -gt 0)

$cpuArg = if ($Cpus -gt 0) { " cpus=$Cpus" } else { '' }
$memoryArg = if ($MemoryMB) { ' memory="{0} mb"' -f $MemoryMB } else { '' }
# /S removes the outer quote pair; the inner quotes protect spaces.
# 'interactive' keeps solver output attached to this hidden process.
$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = Join-Path $env:SystemRoot 'System32\cmd.exe'
$psi.WorkingDirectory = $inp.DirectoryName
$psi.UseShellExecute = $false
$psi.CreateNoWindow = $true
$psi.Arguments = '/d /v:off /s /c ""{0}" job={1} input="{2}" interactive{3}{5} > "{4}" 2>&1 < NUL"' -f
    $launcher.FullName, $job, $inp.Name, $cpuArg, $logName, $memoryArg

$logPath = Join-Path $inp.DirectoryName $logName
# Check write access before reporting a launched process, and reserve its log.
[System.IO.File]::Open($logPath, [System.IO.FileMode]::CreateNew).Dispose()
try {
    $proc = [System.Diagnostics.Process]::Start($psi)
} catch {
    [System.IO.File]::Delete($logPath)
    throw
}
try {
    # Allow a short startup observation without waiting for the whole simulation.
    $exited = $proc.WaitForExit(2000)
    $exitCode = if ($exited) { $proc.ExitCode }
    $sta = Join-Path $inp.DirectoryName "$job.sta"
    $odb = Join-Path $inp.DirectoryName "$job.odb"
    $console = @(Get-Content -LiteralPath $logPath -Tail 50 -ErrorAction SilentlyContinue)
    $statusLines = @(if (Test-Path -LiteralPath $sta) { Get-Content -LiteralPath $sta -Tail 12 -ErrorAction SilentlyContinue })
    $status = 'AwaitingSolverEvidence'
    $source = $logPath
    $evidence = $console | Where-Object { $_.Trim() } | Select-Object -Last 1
    $escapedJob = [regex]::Escape($job)
    $failure = $console -match "^\s*(?:Abaqus Error:|Abaqus JOB $escapedJob ABORTED\b|Abaqus/Analysis exited with errors)"
    $complete = $console -match "^\s*Abaqus JOB $escapedJob COMPLETED\s*$"
    $staFailure = $statusLines -match 'THE ANALYSIS HAS NOT BEEN COMPLETED|THE ANALYSIS HAS BEEN TERMINATED'
    if ($failure -or ($exited -and $exitCode -ne 0) -or $staFailure) {
        $status = 'Failed'
        if ($failure) { $evidence = $failure[-1] }
        elseif ($staFailure) { $evidence = $staFailure[-1]; $source = $sta }
    } elseif ($complete) {
        $status = 'Completed'
        $evidence = $complete[-1]
    } elseif ($exited) {
        $status = 'ExitedUnverified'
    } elseif ($statusLines.Count) {
        $status = 'SolverStatusAvailable'
        $source = $sta
        $evidence = $statusLines | Where-Object { $_.Trim() } | Select-Object -Last 1
    }
    [pscustomobject]@{
        Job = $job
        InputFile = $inp.FullName
        WorkingDirectory = $inp.DirectoryName
        LauncherPID = $proc.Id
        LauncherExitCode = $exitCode
        ObservedAt = [DateTimeOffset]::Now.ToString('o')
        Status = $status
        Evidence = $evidence
        EvidenceFile = $source
        ConsoleLog = $logPath
        StatusFile = $sta
        ResultFile = if (Test-Path -LiteralPath $odb -PathType Leaf) { $odb }
    }
} finally {
    $proc.Dispose()
}
