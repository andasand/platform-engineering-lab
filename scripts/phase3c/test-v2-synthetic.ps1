param([Parameter(Mandatory=$true)][string]$CandidatePath)
$ErrorActionPreference='Stop'
$source=[IO.File]::ReadAllText($CandidatePath)
$tokens=$null;$parseErrors=$null
$null=[Management.Automation.Language.Parser]::ParseInput($source,[ref]$tokens,[ref]$parseErrors)
if(@($parseErrors).Count -ne 0){throw 'Candidate syntax failure'}
# Inline definitions only: no native reader/selector is constructed.
. ([scriptblock]::Create($source)) -Mode DefinitionsOnly
$script:checks=0
function Assert-Check($Condition,[string]$Name) {
 if(-not $Condition){throw "Synthetic assertion failed: $Name"}
 $script:checks++
}
$now=[DateTime]::SpecifyKind([DateTime]::Parse('2026-10-30T18:00:00'),[DateTimeKind]::Utc)
$goodBookmark='<BookmarkList><Bookmark Channel="Security" RecordId="123" IsCurrent="true" /></BookmarkList>'
function Assert-Rule([string]$Name,[string]$Expected,[int]$Index=-1,$Replacement=$null,[string]$Bookmark=$goodBookmark,[int]$Id=4624,[switch]$Duplicate) {
 $v=@('Microsoft-Windows-Security-Auditing','Security',4624,[long]123,$now.AddHours(-1).AddTicks(1234),'2')
 if($Id -eq 4688){$v=@('Microsoft-Windows-Security-Auditing','Security',4688,[long]123,$now.AddHours(-1))}
 if($Id -eq 4625){$v[2]=4625;$v[5]=$null}
 if($Index -ge 0){$v[$Index]=$Replacement}
 $seen=[Collections.Generic.HashSet[long]]::new()
 if($Duplicate){[void]$seen.Add(123)}
 $actual=Test-Phase3CMetadata $v $Id $Bookmark $seen $now
 Assert-Check ($actual -ceq $Expected) $Name
}
Assert-Rule 'valid_4624' 'ok'
Assert-Rule 'valid_4625_missing_optional_type' 'ok' -Id 4625
Assert-Rule 'valid_4688_no_event_data' 'ok' -Id 4688
Assert-Rule 'provider' 'provider' 0 'fabricated_invalid'
Assert-Rule 'channel' 'channel' 1 'fabricated_invalid'
Assert-Rule 'event_id' 'event_id' 2 4688
Assert-Rule 'event_id_malformed' 'event_id' 2 'invalid'
Assert-Rule 'record_zero' 'record_id' 3 0
Assert-Rule 'record_malformed' 'record_id' 3 'invalid'
Assert-Rule 'record_duplicate' 'record_id_distinct' -Duplicate
Assert-Rule 'timestamp_missing' 'timestamp_type' 4 $null
Assert-Rule 'timestamp_string' 'timestamp_type' 4 'fabricated_invalid'
Assert-Rule 'timestamp_unspecified' 'timestamp_kind' 4 ([DateTime]::SpecifyKind($now,[DateTimeKind]::Unspecified))
Assert-Rule 'future_one_tick' 'timestamp_not_future' 4 ($now.AddTicks(1))
Assert-Rule 'older_one_tick' 'timestamp_within_24h' 4 ($now.AddHours(-24).AddTicks(-1))
Assert-Rule 'age_zero' 'ok' 4 $now
Assert-Rule 'age_exact_24h' 'ok' 4 ($now.AddHours(-24))
Assert-Rule 'local_23h_regression' 'ok' 4 ($now.AddHours(-23).ToLocalTime())
Assert-Rule 'filetime_precision' 'ok' 4 ([DateTime]::FromFileTime($now.AddHours(-23).AddTicks(1234).ToFileTimeUtc()))
foreach($type in @(2,7,10,11)){Assert-Rule 'eligible_logon_type' 'ok' 5 $type}
Assert-Rule 'ineligible_logon_type' 'logon_type' 5 3
Assert-Rule 'missing_logon_type' 'logon_type' 5 $null
Assert-Rule 'bookmark_malformed' 'bookmark_format' -Bookmark '<invalid'
Assert-Rule 'bookmark_empty' 'bookmark_format' -Bookmark ''
Assert-Rule 'bookmark_multiple' 'bookmark_format' -Bookmark '<BookmarkList><Bookmark/><Bookmark/></BookmarkList>'
Assert-Rule 'bookmark_dtd' 'bookmark_format' -Bookmark '<!DOCTYPE BookmarkList [<!ENTITY x "synthetic">]><BookmarkList>&x;</BookmarkList>'
Assert-Rule 'bookmark_channel' 'bookmark_channel' -Bookmark '<BookmarkList><Bookmark Channel="invalid" RecordId="123"/></BookmarkList>'
Assert-Rule 'bookmark_record' 'bookmark_record_id' -Bookmark '<BookmarkList><Bookmark Channel="Security" RecordId="124"/></BookmarkList>'
Assert-Rule 'bookmark_record_malformed' 'bookmark_record_id' -Bookmark '<BookmarkList><Bookmark Channel="Security" RecordId="invalid"/></BookmarkList>'
$seen=[Collections.Generic.HashSet[long]]::new()
Assert-Check ((Test-Phase3CMetadata @() 4624 $goodBookmark $seen $now) -eq 'metadata_shape') 'empty_shape'

# Replace all native boundaries before exercising orchestration. These fake
# objects contain only fabricated allowlisted metadata and bookmark metadata.
Add-Type -TypeDefinition @'
using System;
public class Phase3CFakeSelector : IDisposable {
 public bool Disposed; public void Dispose(){Disposed=true;}
}
public class Phase3CFakeBookmark { public string BookmarkXml {get;set;} }
public class Phase3CFakeRecord : IDisposable {
 public object[] Values; public bool Disposed; public bool FailSelect;
 public Phase3CFakeBookmark Bookmark {get;set;}
 public object[] GetPropertyValues(object selector) {
  if(FailSelect) throw new InvalidOperationException("SYNTHETIC_SECRET_CANARY");
  return Values;
 }
 public void Dispose(){Disposed=true;Values=null;Bookmark=null;}
}
public class Phase3CFakeReader : IDisposable {
 public Phase3CFakeRecord[] Records; public int Calls; public bool Disposed;
 public Phase3CFakeRecord ReadEvent(TimeSpan timeout) {
  int index=Calls++; return index < Records.Length ? Records[index] : null;
 }
 public void Dispose(){Disposed=true;}
}
'@
function Get-Phase3CTokenState {return $script:tokenAllowed}
function New-Phase3CSelector([int]$Id) {
 $selector=[Phase3CFakeSelector]::new();$script:selectors.Add($selector)
 return $selector
}
function New-Phase3CReader([int]$Id) {
 if($script:deny){throw [UnauthorizedAccessException]::new('SYNTHETIC_SECRET_CANARY')}
 $reader=[Phase3CFakeReader]::new()
 $records=[Collections.Generic.List[Phase3CFakeRecord]]::new()
 for($i=0;$i -lt $script:recordCount;$i++) {
  $rid=[long]($Id*100+$i)
  $record=[Phase3CFakeRecord]::new()
  $record.Values=@('Microsoft-Windows-Security-Auditing','Security',$Id,$rid,[DateTime]::UtcNow.AddHours(-1))
  if($Id -ne 4688){$record.Values+=2}
  if($script:badProvider){$record.Values[0]='SYNTHETIC_SECRET_CANARY'}
  $record.FailSelect=$script:failSelect
  $record.Bookmark=[Phase3CFakeBookmark]::new()
  $record.Bookmark.BookmarkXml="<BookmarkList><Bookmark Channel='Security' RecordId='$rid'/></BookmarkList>"
  $records.Add($record)
 }
 $reader.Records=$records.ToArray();$script:readers.Add($reader)
 return $reader
}
foreach($scenario in @('cap','empty','invalid','select_error','denied','token_refused')) {
 $script:tokenAllowed=$scenario -ne 'token_refused'
 $script:deny=$scenario -eq 'denied'
 $script:badProvider=$scenario -eq 'invalid'
 $script:failSelect=$scenario -eq 'select_error'
 $script:recordCount=if($scenario -eq 'empty'){0}else{6}
 $script:readers=[Collections.Generic.List[Phase3CFakeReader]]::new()
 $script:selectors=[Collections.Generic.List[Phase3CFakeSelector]]::new()
 $report=Invoke-Phase3CValidation
 $json=$report | ConvertTo-Json -Depth 4 -Compress
 Assert-Check (-not $json.Contains('SYNTHETIC_SECRET_CANARY')) 'no_input_or_exception_leak'
 Assert-Check (-not $report.aws_transmission -and -not $report.continuous_collection) 'local_one_shot'
 foreach($reader in $script:readers) {
  Assert-Check $reader.Disposed 'reader_disposed'
  Assert-Check ($reader.Calls -le 5) 'no_extra_cap_probe'
  for($i=0;$i -lt [Math]::Min($reader.Calls,$reader.Records.Length);$i++) {
   Assert-Check $reader.Records[$i].Disposed 'returned_record_disposed'
  }
 }
 foreach($selector in $script:selectors){Assert-Check $selector.Disposed 'selector_disposed'}
 switch($scenario) {
  cap {
   Assert-Check ($report.status -eq 'success' -and $report.validation_passed -eq 15) 'cap_success'
   foreach($id in @('4624','4625','4688')){Assert-Check ($report.counts[$id] -eq 5) 'five_per_id'}
  }
  empty {Assert-Check ($report.status -eq 'success' -and $report.validation_passed -eq 0) 'zero_valid'}
  invalid {
   Assert-Check ($report.status -eq 'stopped_validation_failed' -and $report.failure_rules.provider -eq 1 -and $report.validation_failed -eq 1) 'safe_rule_count'
   Assert-Check ($script:readers.Count -eq 1 -and $script:readers[0].Calls -eq 1) 'immediate_stop'
  }
  select_error {Assert-Check ($report.status -eq 'stopped_error' -and $report.error_stage -eq 'property_select') 'sanitized_stage'}
  denied {Assert-Check ($report.status -eq 'access_denied' -and $script:readers.Count -eq 0) 'denied_no_retry'}
  token_refused {Assert-Check ($report.status -eq 'stopped_token_check' -and $script:selectors.Count -eq 0) 'no_reader_without_token'}
 }
}
@{status='synthetic_tests_passed';assertions=$script:checks;syntax_errors=@($parseErrors).Count;windows_events_read=0} | ConvertTo-Json -Compress
