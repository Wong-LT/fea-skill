# Shared, side-effect-free helpers for local Windows jobs. Windows PowerShell 5.1 / PowerShell 7.
function Resolve-FeaPath {
    param([string]$Name, [string]$Base, [switch]$Directory, [switch]$CommandValue)
    if ([string]::IsNullOrWhiteSpace($Name) -or $Name -match '[\x00-\x1f"]') { throw 'Empty or malformed path.' }
    if ($Name -match '^([A-Za-z]:($|[^\\/])|[\\/](?![\\/]))') { throw "Use a full drive path or a relative path: $Name" }
    if (![IO.Path]::IsPathRooted($Name)) { $Name = [IO.Path]::Combine($Base,$Name) }
    $name = [IO.Path]::GetFullPath($Name)
    if ($name -notmatch '^[a-zA-Z]:\\' -or $name.Substring(2).Contains(':')) { throw "Use a local drive path: $name" }
    if ($name.Length -gt 256) { throw "Path exceeds 256 characters: $name" }
    if ($Directory) {
        if (![IO.Directory]::Exists($name)) { throw "Missing directory: $name" }
    } else {
        if (![IO.File]::Exists($name)) { throw "Missing input: $name" }
    }
    if ($CommandValue -and $name -match '[%!"&|<>^()]') { throw "Unsafe command character in path: $name" }
    return $name
}

function Get-FeaStringHash {
    param([string]$Text)
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text))).Replace('-','') }
    finally { $sha.Dispose() }
}

function Add-FeaFile {
    param([hashtable]$Context, [string]$File, [string]$Kind)
    if ($Context.Files.ContainsKey($File)) { return }
    $fi = [IO.FileInfo]::new($File)
    if (!$fi.Exists -or ($fi.Length -eq 0 -and $Kind -ne 'environment')) { throw "Missing or empty $Kind file: $File" }
    $stream = [IO.File]::Open($File, 'Open','Read','Read')
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $hash = [BitConverter]::ToString($sha.ComputeHash($stream)).Replace('-','') }
    finally { $stream.Dispose(); $sha.Dispose() }
    $Context.Files[$File] = [pscustomobject][ordered]@{
        Kind=$Kind; Path=$File; Bytes=$fi.Length; SHA256=$hash
    }
}

function Read-FeaDeck {
    # Abaqus resolves relative input names against the job directory, including nested INCLUDE files.
    param([hashtable]$Context,[string]$File,[int]$Depth=0)
    if ($Depth -gt 64 -or $Context.Open.ContainsKey($File)) { throw "Cyclic or excessively nested INCLUDE: $File" }
    $kind = if ($Depth -eq 0) { 'main' } else { 'include' }
    Add-FeaFile $Context $File $kind
    $Context.Open[$File] = $true
    $reader = [IO.StreamReader]::new($File,[Text.Encoding]::UTF8,$true,65536)
    try {
        $pending = ''; $lineNo = 0
        while ($null -ne ($line=$reader.ReadLine())) {
            $lineNo++
            $s=$line.TrimStart()
            if ($s.Length -eq 0 -or $s.StartsWith('**')) { continue }
            if ($pending.Length -eq 0 -and !$s.StartsWith('*')) { continue }
            if ($pending.Length -and $s.StartsWith('*')) { throw "Broken keyword continuation: $File line $lineNo" }
            $keyLine=$pending+$s.TrimEnd()
            if ($keyLine.EndsWith(',')) { $pending=$keyLine; continue }
            $pending=''
            if (($keyLine.Replace('"','').Length % 2) -ne ($keyLine.Length % 2)) { throw "Unbalanced quotation: $File line $lineNo" }
            $parts=[regex]::Split($keyLine,',(?=(?:[^"]*"[^"]*")*[^"]*$)')
            $key=($parts[0] -replace '\s','').ToUpperInvariant()
            $isInclude=$key.Length -ge 4 -and '*INCLUDE'.StartsWith($key)
            $options=@{}
            for ($i=1;$i -lt $parts.Length;$i++){
                $pair=$parts[$i].Split([char[]]'=',2)
                $k=($pair[0] -replace '\s','').ToUpperInvariant()
                if($k.Length -eq 0){continue}
                $value=if($pair.Length -eq 2){$pair[1].Trim()}else{''}
                if($pair.Length -eq 2){
                    foreach($known in @('INPUT','FILE','LIBRARY','PASSWORD')){
                        if($known.StartsWith($k)){
                            if ($k.Length -lt 3){throw "Ambiguous file-related parameter; use its full name: $File line $lineNo"}
                            $k=$known; break
                        }
                    }
                }
                if($k -in @('INPUT','FILE','LIBRARY','PASSWORD') -and $options.ContainsKey($k)){throw "Duplicate file parameter: $File line $lineNo"}
                $options[$k]=$value
            }
            if ($key -eq '*STEP') {
                if ($Context.InStep){ throw "Nested or incomplete STEP: $File line $lineNo" }
                $Context.InStep=$true; $Context.Starts++
            }
            if ($key -eq '*ENDSTEP') {
                if (!$Context.InStep){ throw "END STEP without STEP: $File line $lineNo" }
                $Context.InStep=$false; $Context.Ends++
            }
            $usesExplicit=@($options.Keys | Where-Object { $_.Length -ge 4 -and 'EXPLICIT'.StartsWith($_) }).Count -gt 0
            if ($key -in @('*DYNAMIC','*DYNAMICTEMPERATURE-DISPLACEMENT','*DYNAMICTEMPERATUREDISPLACEMENT')) {
                if ($usesExplicit){ $Context.Explicit=$true }
                elseif($key -eq '*DYNAMIC'){ $Context.Standard=$true }
                else{throw 'The dynamic temperature-displacement procedure requires EXPLICIT.'}
            }
            if ($key -in @('*STATIC','*FREQUENCY','*HEATTRANSFER','*BUCKLE','*VISCO','*COUPLEDTEMPERATURE-DISPLACEMENT','*STEADYSTATEDYNAMICS','*MODALDYNAMIC','*SOILS','*GEOSTATIC','*DIRECTCYCLIC')) { $Context.Standard=$true }
            if ($key -eq '*RESTART' -and $options.ContainsKey('READ')) { $Context.Restart=$true }
            if ($isInclude -and $options.ContainsKey('PASSWORD')) { throw "Encrypted INCLUDE needs an approved external check: $File line $lineNo" }
            if ($options.ContainsKey('LIBRARY')) { throw "LIBRARY import requires a dedicated dependency review: $File line $lineNo" }
            if ($isInclude -and !$options.ContainsKey('INPUT')){throw "Missing INPUT reference: $File line $lineNo"}
            foreach ($option in @('INPUT','FILE')){
                if(!$options.ContainsKey($option)){continue}
                $name=$options[$option]
                if($name -match '^"([^"]+)"$'){ $ref=$Matches[1] }
                elseif($name -notmatch '["'']'){ $ref=$name -replace '\s','' }
                else{throw "Unsupported reference syntax: $File line $lineNo"}
                if (!$ref -or $ref -match '[<>\uFFFD]') { throw "Resolve missing, parameterized or undecodable references first: $File line $lineNo" }
                if ($Context.Portable -and ([IO.Path]::IsPathRooted($ref) -or $ref -match '(^|[\\/])\.\.([\\/]|$)')) {
                    throw "Data Check needs a self-contained deck with relative references below the input directory: $File line $lineNo"
                }
                if($option -eq 'FILE'){
                    $Context.External.Add($ref);continue
                }
                $source=Resolve-FeaPath $ref $Context.Work
                if ($isInclude) { Read-FeaDeck $Context $source ($Depth+1) }
                else { Add-FeaFile $Context $source 'keyword-input' }
            }
        }
        if ($pending.Length) { throw "Unfinished keyword continuation: $File" }
    } finally { $reader.Dispose(); $Context.Open.Remove($File) }
}

function Get-FeaResourceSnapshot {
    $processors=@(Get-CimInstance -ClassName Win32_Processor -ErrorAction Stop)
    $os=Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
    $names=@('standard.exe','explicit.exe','explicit_dp.exe','ABQcaeK.exe','ABQcaeG.exe','pre.exe','SMALauncher.exe','ABQodb.exe','ABQcae.exe','ABQLauncher.exe')
    $native=@(Get-CimInstance -ClassName Win32_Process -Property Name,ProcessId -ErrorAction Stop |
        Where-Object { $_.Name -in $names -or $_.Name -match '^abq\d+\.exe$' } |
        Select-Object Name,ProcessId)
    # A batch launcher may still be setting up a compiler before a solver process appears.
    # Query only this helper's wrapper. Do not copy unrelated command lines to the receipt.
    $wrappers=@(Get-CimInstance -ClassName Win32_Process -Filter "Name = 'cmd.exe' AND CommandLine LIKE '%.fea-runs%FEASkill-Abaqus-Launcher.cmd%'" -Property Name,ProcessId -ErrorAction Stop |
        Where-Object { $_.Name -eq 'cmd.exe' } | Select-Object Name,ProcessId)
    $native+=$wrappers
    $loads=@($processors | Where-Object { $_.PSObject.Properties['LoadPercentage'] -and $null -ne $_.LoadPercentage } | ForEach-Object { [double]$_.LoadPercentage })
    $avgLoad=if($loads.Count){[math]::Round(($loads|Measure-Object -Average).Average,2)}else{$null}
    $cores=[int](($processors|Measure-Object NumberOfCores -Sum).Sum)
    $threads=[int](($processors|Measure-Object NumberOfLogicalProcessors -Sum).Sum)
    if (!$threads -or !$os.TotalVisibleMemorySize) { throw 'Cannot read host CPU or memory inventory.' }
    # Adapter names are inventory hints only. Display adapters need not be usable by the solver.
    $adapters=@(); $adapterRead=$false
    try {
        $adapters=@(Get-CimInstance -ClassName Win32_VideoController -Property Name,DriverVersion -ErrorAction Stop |
            Select-Object Name,DriverVersion)
        $adapterRead=$true
    } catch { }
    [pscustomobject][ordered]@{
        Machine=[Environment]::MachineName; ObservedAt=[DateTimeOffset]::UtcNow.ToString('o')
        ProcessorName=($processors.Name -join ', ')
        Cores=$cores; Threads=$threads; MeanProcessorLoadPercent=$avgLoad; TotalMemoryMiB=[math]::Floor($os.TotalVisibleMemorySize/1024)
        AvailableMemoryMiB=[math]::Floor($os.FreePhysicalMemory/1024); ActiveNative=$native
        AdapterInventoryRead=$adapterRead; DisplayAdapters=$adapters
    }
}

function Get-FeaVolumeSnapshot {
    param([string]$Work,[string]$Scratch,[double]$WorkGiB,[double]$ScratchGiB,[double]$ReserveGiB)
    $volumes=@{}
    foreach($path in @($Work,$Scratch)){
        $id=[IO.Path]::GetPathRoot($path).ToUpperInvariant()
        if (!$volumes.ContainsKey($id)) {
            $drive=[IO.DriveInfo]::new($id)
            if (!$drive.IsReady) { throw "Volume unavailable: $id" }
            $volumes[$id]=[ordered]@{
                Volume=$id; FreeBytes=[long]$drive.AvailableFreeSpace; WorkGiB=0.0; ScratchGiB=0.0; ReserveGiB=$ReserveGiB
            }
        }
    }
    $volumes[[IO.Path]::GetPathRoot($Work)].WorkGiB=$WorkGiB
    $volumes[[IO.Path]::GetPathRoot($Scratch)].ScratchGiB=$ScratchGiB
    foreach($id in @($volumes.Keys|Sort-Object)){
        $v=$volumes[$id]
        $v.RequiredBytes=[long][math]::Ceiling(($v.WorkGiB+$v.ScratchGiB+$ReserveGiB)*1GB)
        $v.FreeGiB=[math]::Round($v.FreeBytes/1GB,3)
        $v.BelowReserve=($v.FreeBytes -le $ReserveGiB*1GB)
        $v.Fits=($v.FreeBytes -ge $v.RequiredBytes -and !$v.BelowReserve)
        [pscustomobject]$v
    }
}

function Test-FeaWritable {
    param([string]$Directory)
    $probe=Join-Path $Directory ('.fea-probe-'+[guid]::NewGuid().ToString('N'))
    $stream=[IO.FileStream]::new($probe,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,
        [IO.FileShare]::None,4096,[IO.FileOptions]::DeleteOnClose)
    try { $stream.WriteByte(0); $stream.Flush($true) } finally { $stream.Dispose() }
}

function Write-FeaRecord {
    # Each event is a new immutable file. Never replace an earlier attempt.
    param([string]$Path,$Data)
    $bytes=[Text.UTF8Encoding]::new($false).GetBytes((ConvertTo-Json -InputObject $Data -Depth 14 -Compress))
    $stream=[IO.File]::Open($Path,'CreateNew','Write','None')
    try { $stream.Write($bytes,0,$bytes.Length); $stream.Flush($true) } finally { $stream.Dispose() }
}

function Read-FeaMemoryEstimate {
    # Parse only the labelled Abaqus/Standard four-column MB or MBYTES table.
    # No inferred conversions, summation over MPI ranks, or extrapolation of runtime.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$DatPath)
    $file=Get-Item -LiteralPath $DatPath -ErrorAction Stop
    if($file.Extension -ine '.dat' -or $file.PSIsContainer){throw 'Expected an Abaqus .dat text file.'}
    $number='[+]?(?:\d+(?:\.\d*)?|\.\d+)(?:[DE][-+]?\d+)?'
    $rowPattern="^\s*([1-9]\d*)\s+($number)\s+($number)\s+($number)\s*$"
    $rows=[Collections.Generic.List[object]]::new()
    $tables=0; $lineNo=0; $inside=$false; $invalid=$false; $multi=$false; $sawRow=$false; $errorLine=$null
    foreach($line in [IO.File]::ReadLines($file.FullName)){
        $lineNo++
        if(!$errorLine -and $line -match '^\s*\*{2,3}\s*(?:ERROR|FATAL)\b'){$errorLine=$lineNo}
        if($line -match '^\s*M\s*E\s*M\s*O\s*R\s*Y\s*E\s*S\s*T\s*I\s*M\s*A\s*T\s*E\s*$'){
            if($inside -and !$sawRow){$invalid=$true}
            $tables++; $inside=$true; $sawRow=$false; $header=''; $titleLine=$lineNo
            continue
        }
        if(!$inside){continue}
        if(!$line.Trim()){continue}
        if($line -match $rowPattern){
            $rank=$Matches[1]; $flops=$Matches[2]; $low=$Matches[3]; $high=$Matches[4]
            if($header -notmatch 'PROCESS.*FLOATING.*MINIMUMMEMORY.*MEMORYTO.*REQUIRED.*MINIMIZEI/O.*\((?<u>MB(?:YTES)?)\)\(\k<u>\)$'){
                $invalid=$true; $inside=$false; continue
            }
            try {
                $min=[double]::Parse(($low -replace 'D','E'),[Globalization.CultureInfo]::InvariantCulture)
                $io=[double]::Parse(($high -replace 'D','E'),[Globalization.CultureInfo]::InvariantCulture)
                if(!($min -gt 0 -and $io -ge $min -and $io -le [int]::MaxValue)){throw 'Unsupported memory values'}
            }catch{$invalid=$true; $inside=$false; continue}
            if($sawRow -or $rank -ne '1'){$multi=$true}
            $sawRow=$true
            $rows.Add([pscustomobject][ordered]@{
                Table=$tables; Line=$lineNo; Unit=($header -replace '^.*\((MB(?:YTES)?)\)$','$1'); Process=$rank; FloatingPointOperations=$flops
                MinimumMemoryRequiredMB=$min; MemoryToMinimizeIoMB=$io
            })
        } elseif($sawRow) {
            if($line -match '^\s*(?:\d+\s+[-+.\d*]|TOTAL\b|\*{4,}\s+\d)'){$invalid=$true}
            $inside=$false
        } elseif($lineNo-$titleLine -gt 15 -or $line -match '^\s*[\d+*]'){
            $invalid=$true; $inside=$false
        } else {
            $header+=($line -replace '\s','')
        }
    }
    $status=if($errorLine){'InputErrors'}elseif(!$tables){'NotFound'}elseif($invalid -or ($inside -and !$sawRow)){'Unrecognized'}
        elseif($multi){'MultipleProcesses'}else{'Available'}
    $minValue=$null; $ioValue=$null
    if($status -eq 'Available'){
        $minValue=($rows | Measure-Object -Property MinimumMemoryRequiredMB -Maximum).Maximum
        $ioValue=($rows | Measure-Object -Property MemoryToMinimizeIoMB -Maximum).Maximum
    }
    [pscustomobject][ordered]@{
        File=$file.FullName; Status=$status; FirstErrorLine=$errorLine; TableCount=$tables; Rows=$rows.ToArray()
        MinimumMemoryRequiredMB=$minValue; MemoryToMinimizeIoMB=$ioValue
    }
}

function Read-FeaExplicitStepMemory {
    param([Parameter(Mandatory)][string]$StaPath)
    if(!(Test-Path -LiteralPath $StaPath -PathType Leaf)){return}
    $i=0
    foreach($line in [IO.File]::ReadLines($StaPath)){
        $i++
        if($line -match '^\s*Total memory used for step\s+(\d+)\s+is approximately\s+(\d+(?:\.\d+)?)\s+(megabytes?|MB)\.?\s*$'){
            $n=[double]::Parse($Matches[2],[Globalization.CultureInfo]::InvariantCulture)
            if($n -gt 0 -and $n -le [int]::MaxValue){
                [pscustomobject]@{Step=[int]$Matches[1];ApproximateMB=$n;Line=$i;Source=$StaPath}
            }
        }
    }
}

function Get-FeaNextJobName {
    param([Parameter(Mandatory)][string]$Directory)
    $root=(Get-Item -LiteralPath $Directory -ErrorAction Stop).FullName
    [long]$last=0
    foreach($folder in @($root,(Join-Path $root 'records'),(Join-Path $root '.fea-runs'),(Join-Path $root 'jobs'))){
        if(!(Test-Path -LiteralPath $folder -PathType Container)){continue}
        foreach($item in Get-ChildItem -LiteralPath $folder -Force -ErrorAction Stop){
            if($item.Name -match '^JOB(\d+)(?:[. _-]|$)'){$last=[math]::Max($last,[long]$Matches[1])}
        }
    }
    foreach($file in 'records.md','CURRENT_JOB.json'){
        $path=Join-Path $root $file
        if(Test-Path -LiteralPath $path -PathType Leaf){
            foreach($m in [regex]::Matches([IO.File]::ReadAllText($path),'(?i)(?<![a-z0-9])JOB(\d+)(?![a-z0-9])')){
                $last=[math]::Max($last,[long]$m.Groups[1].Value)
            }
        }
    }
    'JOB{0:D3}' -f [long]($last+1)
}

function Get-FeaOutcome {
    param([string]$Directory,[string]$Job,[Nullable[int]]$ExitCode,$LauncherAlive=$null,
        [ValidateSet('Analysis','DataCheck')][string]$Phase='Analysis',[string]$Solver)
    $failure=$null; $done=$null; $solverEnd=$null; $accepted=$null; $progress=$null; $other=$null
    $escaped=[regex]::Escape($Job)
    foreach ($ext in @('console.log','log','sta','msg','dat')) {
        $path=Join-Path $Directory "$Job.$ext"
        if (![IO.File]::Exists($path)) {continue}
        try { $lines=@(Get-Content -LiteralPath $path -Tail 80 -ErrorAction Stop) } catch { continue }
        foreach($raw in $lines){
            $line=([string]$raw).Trim()
            if(!$line){continue}
            $ev=@{Text=$line.Substring(0,[math]::Min(420,$line.Length));File=$path}
            if($line -match "^(?:Traceback \(most recent call last\):|(?:Attribute|Value|Runtime|Key|Import|Type|Index|OS|Syntax|Name|FileNotFound|IO)Error:|Abaqus Error:|Abaqus JOB $escaped (?:ABORTED|TERMINATED)\b|Abaqus/Analysis exited with errors|\*{2,3}\s*(?:ERROR|FATAL)\b|THE ANALYSIS HAS (?:NOT BEEN COMPLETED|BEEN TERMINATED)|THE ANALYSIS HAS BEEN STOPPED)") { $failure=$ev }
            elseif($ext -in @('console.log','log') -and $line -match "^Abaqus JOB $escaped COMPLETED\s*\.?$"){ $done=$ev }
            elseif($line -match '^THE ANALYSIS HAS COMPLETED SUCCESSFULLY\s*\.?$'){ $solverEnd=$ev }
            elseif($ext -eq 'sta' -and $line -match '^\s*[\d.+-]'){
                $progress=$ev
                if ($line -match '^\d+\s+\d+\s+\d+\s+\d+\s+\d+\s+\d+\s+[-+.\d]') { $accepted=$ev }
            }
            elseif ($ext -in @('console.log','log')){ $other=$ev }
        }
    }
    $info=$other; $status='AwaitingSolverEvidence'
    $odb=Join-Path $Directory "$Job.odb"
    $lock=[IO.File]::Exists((Join-Path $Directory "$Job.lck"))
    $hasResult=([IO.File]::Exists($odb) -and [IO.FileInfo]::new($odb).Length -gt 0)
    if ($failure) { $status='Failed'; $info=$failure }
    elseif ($null -ne $ExitCode -and $ExitCode -ne 0) { $status='Failed'; $info=@{Text="Launcher exit $ExitCode";File=$null} }
    elseif (($done -or $solverEnd) -and ($LauncherAlive -eq $true -or $lock)) {
        $status='Finalizing'; $info=if($done){$done}else{$solverEnd}
    }
    elseif ($done) {
        $status=if($hasResult -and $solverEnd -and $LauncherAlive -eq $false -and $null -ne $ExitCode -and $ExitCode -eq 0){'Completed'}else{'FinishedUnverified'}
        $info=$done
    }
    elseif ($solverEnd) { $status='SolverEndReported'; $info=$solverEnd }
    elseif ($LauncherAlive -eq $false) { $status='ExitedUnverified' }
    elseif ($progress) { $status='SolverStatusAvailable'; $info=$progress }
    if($status -eq 'Failed' -and $LauncherAlive -eq $true){$status='FailureReported'}
    $estimate=$null; $dat=Join-Path $Directory "$Job.dat"
    if($Phase -eq 'DataCheck'){
        # A data check may create an ODB and print COMPLETED, but has no accepted analysis increments.
        $hasResult=$false; $progress=$null; $accepted=$null
        if($status -eq 'Failed'){$status='DataCheckFailed'}
        elseif($status -eq 'FailureReported'){$status='DataCheckFailureReported'}
        elseif($status -eq 'Finalizing'){$status='DataCheckFinalizing'}
        elseif($done -and $LauncherAlive -eq $false -and $ExitCode -eq 0 -and
            [IO.File]::Exists($dat) -and [IO.FileInfo]::new($dat).Length -gt 0){
            $status='DataCheckCompleted'
            if($Solver -eq 'Standard'){
                try { $estimate=Read-FeaMemoryEstimate -DatPath $dat }
                catch { $estimate=[pscustomobject]@{File=$dat; Status='Unreadable'; Error=$_.Exception.Message} }
                if($estimate.Status -eq 'InputErrors'){
                    $status='DataCheckFailed'
                    $info=@{Text="Error in data file at line $($estimate.FirstErrorLine)";File=$dat}
                    $estimate=$null
                }
            }
        } elseif($done -or $LauncherAlive -eq $false -or $solverEnd){$status='DataCheckEndUnverified'}
        else{$status='DataCheckAwaitingEvidence'}
    }
    [pscustomobject][ordered]@{
        ObservedAt=[DateTimeOffset]::UtcNow.ToString('o');Status=$status
        Phase=$Phase; MemoryEstimate=$estimate
        Evidence=$(if($info){$info.Text}); EvidenceFile=$(if($info){$info.File})
        LastStatusLine=$(if($progress){$progress.Text}); LastAcceptedStandardLine=$(if($accepted){$accepted.Text})
        StatusFile=Join-Path $Directory "$Job.sta"; ConsoleLog=Join-Path $Directory "$Job.console.log"
        ResultFile=$(if($hasResult){$odb}); LockFilePresent=$lock
        SolverSuccessMarker=[bool]$solverEnd; LauncherCompletionMarker=[bool]$done
        TargetVerified=$false; DeliveryStatus='NeedsEvidence'; EngineeringAcceptance='NotAssessed'
    }
}
