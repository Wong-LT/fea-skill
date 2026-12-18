# Pure decisions can be replayed without invoking a solver. Missing data never counts as a sustained hit.
function Get-FeaResourceDecision {
    param([hashtable]$Clock,[double]$Now,[hashtable]$Checks,[bool]$Identified,
          [int]$HoldSeconds=30,[int]$StableSeconds=5,[bool]$Starting=$false,[bool]$Warning=$false)
    if(!$Identified -or ($Clock.ContainsKey('last') -and
        ($Now -lt $Clock.last -or $Now-$Clock.last -gt $Clock.wait+5))){$Clock.Clear()}
    $hot=@(); $due=@()
    foreach($key in @($Clock.Keys)){if($key -notin 'last','wait' -and !$Checks[$key]){$Clock.Remove($key)}}
    if($Identified){
        foreach($key in $Checks.Keys){
            if(!$Checks[$key]){continue}
            if(!$Clock.ContainsKey($key)){$Clock[$key]=$Now}
            $hot+=$key
            if($Now-$Clock[$key] -ge $HoldSeconds){$due+=$key}
        }
    }
    $Clock.last=$Now
    $Clock.wait=if($hot.Count){1}elseif(!$Identified -or $Starting -or $Warning){2}else{$StableSeconds}
    [pscustomobject]@{NextSeconds=$Clock.wait;Pressure=$hot;Sustained=$due;Review=(!$Identified -or $Warning -or $hot.Count -gt 0)}
}
function Measure-FeaJobGroup {
    param([int]$RootId,[DateTimeOffset]$Launch)
    if(!$RootId){return}
    $p=Get-Process -Id $RootId -ErrorAction SilentlyContinue
    if(!$p -or $p.StartTime.ToUniversalTime().Ticks -ne $Launch.UtcTicks){return}
    $all=Get-CimInstance Win32_Process -Property ProcessId,ParentProcessId,CreationDate,WorkingSetSize,KernelModeTime,UserModeTime,ReadTransferCount,WriteTransferCount -ErrorAction Stop
    $set=@{}
    foreach($i in $all){
        if($i.ProcessId -eq $RootId -and $i.CreationDate -and [math]::Abs(($i.CreationDate.ToUniversalTime()-$Launch.UtcDateTime).TotalMilliseconds) -lt 5){$set[$RootId]=$i}
    }
    if(!$set.Count){return}
    do{
        $count=$set.Count
        foreach($i in $all){
            $parent=$set[[int]$i.ParentProcessId]
            if($parent -and $i.CreationDate -and $i.CreationDate -ge $parent.CreationDate){$set[[int]$i.ProcessId]=$i}
        }
    }while($count -lt $set.Count)
    if((Get-Process -Id $RootId -ErrorAction Stop).StartTime.ToUniversalTime().Ticks -ne $Launch.UtcTicks){return}
    $cpu=0.0
    $ws=0.0
    $io=0.0
    foreach ($i in $set.Values) {
        $ws+=$i.WorkingSetSize
        $cpu+=([double]$i.KernelModeTime+[double]$i.UserModeTime)/1e7
        if ($null -eq $i.ReadTransferCount -or $null -eq $i.WriteTransferCount) { $io=$null }
        elseif ($null -ne $io) { $io+=[double]$i.ReadTransferCount+[double]$i.WriteTransferCount }
    }
    [pscustomobject]@{
        Pids=@($set.Keys | Sort-Object); WorkingSetMiB=$ws/1MB
        LiveCpuSeconds=$cpu; LiveIOBytes=$io
    }
}
function Measure-FeaFolderGiB {
    param([string]$Path)
    if(!$Path -or !(Test-Path -LiteralPath $Path -PathType Container)){return}
    $folder=Get-Item -LiteralPath $Path -Force
    if($folder.Attributes -band [IO.FileAttributes]::ReparsePoint){return}
    $options=[IO.EnumerationOptions]::new()
    $options.RecurseSubdirectories=$true
    $options.AttributesToSkip=[IO.FileAttributes]::ReparsePoint
    $options.IgnoreInaccessible=$false
    [long]$bytes=0
    try{
        foreach($item in $folder.EnumerateFiles('*',$options)){
            $item.Refresh()
            if($item.Exists){$bytes+=$item.Length}
        }
        return $bytes/1GB
    }catch{return}
}