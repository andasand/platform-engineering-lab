param([Parameter(Mandatory=$true)][string]$Root)
$ErrorActionPreference='Stop'
$script:checks=0
function Assert-Trial($Condition,[string]$Name){if(-not $Condition){throw "Synthetic assertion failed: $Name"};$script:checks++}
foreach($name in @('security_metadata.ps1','phase3e_metadata.ps1','read_security_events.ps1')) {
 $path=Join-Path $Root "collectors/windows_security/$name"
 $tokens=$null;$errors=$null
 $null=[Management.Automation.Language.Parser]::ParseFile($path,[ref]$tokens,[ref]$errors)
 Assert-Trial (@($errors).Count -eq 0) 'syntax'
 if($name -ne 'read_security_events.ps1'){. ([scriptblock]::Create([IO.File]::ReadAllText($path)))}
}
$cutoff=[DateTime]::ParseExact('2026-10-30T20:00:00.0000000Z',"yyyy-MM-dd'T'HH:mm:ss.fffffff'Z'",[Globalization.CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]'AssumeUniversal,AdjustToUniversal')
$query=Get-SecurityTrialQuery $cutoff
foreach($part in @("@SystemTime >= '2026-10-29T20:00:00.0000000Z'","@SystemTime <= '2026-10-30T20:00:00.0000000Z'","Provider[@Name='Microsoft-Windows-Security-Auditing']",'EventID=4624','EventID=4625','EventID=4688',"Data[@Name='LogonType']='2'","Data[@Name='LogonType']='7'","Data[@Name='LogonType']='10'","Data[@Name='LogonType']='11'")) {Assert-Trial ($query.Contains($part)) 'query_scope'}
$native=(Get-Command New-SecurityTrialReader).ScriptBlock.ToString()
Assert-Trial ($native.Contains('$reader.BatchSize = 1')) 'native_batch_one'
Assert-Trial ($native.Contains('$query.ReverseDirection = $false')) 'ascending'
$entry=[IO.File]::ReadAllText((Join-Path $Root 'collectors/windows_security/read_security_events.ps1'))
Assert-Trial ($entry.Contains('$Phase3BRealCollectionApproved = $false')) 'native_gate_remains_disabled'
$fakeUser='S-1-5-21-1-2-3-1001'
Assert-Trial (Test-SecurityTrialAcl "O:SYG:SYD:(A;;FA;;;SY)(A;;FA;;;BA)(A;;FA;;;$fakeUser)" $fakeUser) 'restricted_fabricated_acl'
foreach($sddl in @('O:SYG:SYD:NO_ACCESS_CONTROL','O:SYG:SYD:','O:SYG:SYD:(A;;FA;;;WD)','O:WDG:SYD:(A;;FA;;;SY)')) {
 Assert-Trial (-not (Test-SecurityTrialAcl $sddl $fakeUser)) 'unsafe_acl_rejected_without_changes'
}
Add-Type -TypeDefinition @'
using System;
public class ESelector:IDisposable {
 public bool Logon; public bool Disposed;
 public void Dispose(){Disposed=true;}
}
public class ERecord:IDisposable {
 public object[] Metadata; public object Logon=2;public bool Disposed;
 public System.Diagnostics.Eventing.Reader.EventBookmark Bookmark {get;set;}
 public object[] GetPropertyValues(ESelector selector) {
  if(selector.Logon){if((int)Metadata[2]==4688)throw new Exception("forbidden_eventdata");return new object[]{Logon};}
  return Metadata;
 }
 public string ToXml(){throw new Exception("forbidden_xml");}
 public void Dispose(){Disposed=true;}
}
public class EReader:IDisposable {
 public ERecord[] Records;public int Calls;public bool Disposed;
 public ERecord ReadEvent(TimeSpan timeout){int i=Calls++;return i<Records.Length?Records[i]:null;}
 public void Dispose(){Disposed=true;}
}
'@
function New-SecuritySelector([bool]$LogonOnly){$s=[ESelector]::new();$s.Logon=$LogonOnly;$script:selectors.Add($s);return $s}
function Test-SecurityToken {return $script:token}
function New-SecurityTrialReader([DateTime]$Cutoff){$script:created++;return $script:reader}
$script:remainingOriginal=(Get-Command Get-SecurityTrialRemaining).ScriptBlock
function Get-SecurityTrialRemaining($Clock,[double]$Limit){
 $script:remainingChecks++
 if($script:currentCase -eq 'deadline_after_first' -and $script:remainingChecks -ge 3){throw 'trial_deadline'}
 & $script:remainingOriginal $Clock $Limit
}
foreach($case in @('zero','one','ten','eleven_available','bad_type','future','too_old','naive','bad_order','bad_bookmark','token','limit','cursor','phase','deadline_zero','deadline_after_first')) {
 $script:currentCase=$case;$script:remainingChecks=0
 $script:token=$case -ne 'token';$script:created=0
 $script:selectors=[Collections.Generic.List[ESelector]]::new()
 $script:reader=[EReader]::new()
 $count=if($case -eq 'zero'){0}elseif($case -eq 'one'){1}elseif($case -eq 'ten'){10}else{11}
 $records=[Collections.Generic.List[ERecord]]::new()
 for($i=0;$i -lt $count;$i++){
  $id=[long]($i+1)
  $r=[ERecord]::new();$eventId=@(4624,4625,4688)[$i%3]
  $r.Metadata=@('Microsoft-Windows-Security-Auditing','Security',$eventId,$id,$cutoff.AddHours(-1).AddTicks(1234567).ToLocalTime())
  $r.Bookmark=New-SecurityBookmark "<BookmarkList><Bookmark Channel='Security' RecordId='$id'/></BookmarkList>"
  $records.Add($r)
 }
 $script:reader.Records=$records.ToArray()
 if($count -gt 0){
  if($case -eq 'bad_type'){$records[0].Logon=3}
  if($case -eq 'future'){$records[0].Metadata[4]=$cutoff.AddTicks(1)}
  if($case -eq 'too_old'){$records[0].Metadata[4]=$cutoff.AddHours(-24).AddTicks(-1)}
  if($case -eq 'naive'){$records[0].Metadata[4]=[DateTime]::SpecifyKind($cutoff,[DateTimeKind]::Unspecified)}
  if($case -eq 'bad_order'){$records[1].Metadata[3]=[long]1;$records[1].Bookmark=$records[0].Bookmark}
  if($case -eq 'bad_bookmark'){$records[0].Bookmark=New-SecurityBookmark '<invalid'}
 }
 $config=[pscustomobject]@{phase='3e';limit=10;cursor=$null;cutoff_utc='2026-10-30T20:00:00.0000000Z';capture_timeout_seconds=45}
 if($case -eq 'deadline_zero'){$config.capture_timeout_seconds=0}
 if($case -eq 'limit'){$config.limit=11}
 if($case -eq 'cursor'){$config.cursor=@{record_id=1}}
 if($case -eq 'phase'){$config.phase='wrong'}
 $failed=$false;$rows=@()
 try{$rows=Invoke-SecurityTrialCapture $config}catch{$failed=$true}
 $expectedFailure=$case -notin @('zero','one','ten','eleven_available')
 Assert-Trial ($failed -eq $expectedFailure) ('capture_'+$case)
 if(-not $failed){Assert-Trial ($rows.Count -eq [Math]::Min(10,$count)) 'total_cap'}
 Assert-Trial ($script:created -le 1) 'one_query'
 Assert-Trial ($script:reader.Calls -le 10) 'no_eleventh_probe'
 if($case -eq 'deadline_zero'){Assert-Trial ($script:created -eq 0) 'expired_before_query'}
 if($case -eq 'deadline_after_first'){Assert-Trial ($script:reader.Calls -eq 1) 'no_read_after_deadline'}
 if($script:created -eq 1){
  Assert-Trial $script:reader.Disposed 'reader_disposed'
  for($i=0;$i -lt [Math]::Min($script:reader.Calls,$count);$i++){Assert-Trial $records[$i].Disposed 'record_disposed'}
 }else{Assert-Trial ($script:reader.Calls -eq 0) 'invalid_config_no_reads'}
 foreach($s in $script:selectors){Assert-Trial $s.Disposed 'selector_disposed'}
}
@{status='synthetic_tests_passed';assertions=$script:checks;windows_events_read=0;aws_transmission=$false}|ConvertTo-Json -Compress
