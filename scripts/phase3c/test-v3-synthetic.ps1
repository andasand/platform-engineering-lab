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
// Match the installed .NET Framework API: no public BookmarkXml property.
public class Phase3CFakeBookmark : System.Diagnostics.Eventing.Reader.EventBookmark {
 public Phase3CFakeBookmark(string xml) : base(MakeInfo(xml), new System.Runtime.Serialization.StreamingContext()) {}
 private static System.Runtime.Serialization.SerializationInfo MakeInfo(string xml) {
  var info=new System.Runtime.Serialization.SerializationInfo(typeof(Phase3CFakeBookmark),new System.Runtime.Serialization.FormatterConverter());
  info.AddValue("BookmarkText",xml);return info;
 }
}
public class Phase3CBrokenBookmark : Phase3CFakeBookmark {
 public Phase3CBrokenBookmark() : base("synthetic") {}
 protected override void GetObjectData(System.Runtime.Serialization.SerializationInfo info, System.Runtime.Serialization.StreamingContext context) {
  throw new InvalidOperationException("SYNTHETIC_SECRET_CANARY");
 }
}
public class Phase3CFakeRecord : IDisposable {
 public object[] Values; public bool Disposed; public bool FailSelect;
 public System.Diagnostics.Eventing.Reader.EventBookmark Bookmark {get;set;}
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
# Reproduce v2's failure using a fabricated object with the real Framework API.
# Load v2 in a child scope so its definitions cannot replace v3's functions.
$v2Path=Join-Path ([IO.Path]::GetDirectoryName($CandidatePath)) 'phase3c-once-v2.ps1'
Assert-Check ((Get-FileHash -LiteralPath $v2Path -Algorithm SHA256).Hash.ToLowerInvariant() -eq '474bc450e4c1c6c36cf77e93f6e9ee99863b45b5903a8e4785d3c1b6fcde8386') 'v2_unchanged'
$fabricated=[Phase3CFakeBookmark]::new($goodBookmark)
Assert-Check ($null -eq [System.Diagnostics.Eventing.Reader.EventBookmark].GetProperty('BookmarkXml')) 'framework_has_no_public_bookmarkxml'
Assert-Check ($null -eq $fabricated.PSObject.Properties['BookmarkXml']) 'fake_matches_framework_api'
$v2Result=& {
 param($V2Source,$Fabricated,$Now)
 . ([scriptblock]::Create($V2Source)) -Mode DefinitionsOnly
 $record=[pscustomobject]@{Bookmark=$Fabricated}
 $values=@('Microsoft-Windows-Security-Auditing','Security',4624,[long]123,$Now.AddHours(-1),2)
 $seen=[Collections.Generic.HashSet[long]]::new()
 Test-Phase3CMetadata $values 4624 $record.Bookmark.BookmarkXml $seen $Now
} ([IO.File]::ReadAllText($v2Path)) $fabricated $now
Assert-Check ($v2Result -eq 'bookmark_format') 'v2_missing_property_reproduces_live_rule'
Assert-Check ((Get-Phase3CBookmarkXml $fabricated) -ceq $goodBookmark) 'v3_extracts_bookmark_metadata'
$v=@('Microsoft-Windows-Security-Auditing','Security',4624,[long]123,$now.AddHours(-1),2)
$seen=[Collections.Generic.HashSet[long]]::new()
Assert-Check ((Test-Phase3CMetadata $v 4624 (Get-Phase3CBookmarkXml $fabricated) $seen $now) -eq 'ok') 'v3_same_fabricated_record_passes'
$nullFailed=$false
try {$null=Get-Phase3CBookmarkXml $null} catch {$nullFailed=$true}
Assert-Check $nullFailed 'null_bookmark_fails_closed'
foreach($text in @('', '<invalid')) {
 $seen=[Collections.Generic.HashSet[long]]::new()
 $bad=[Phase3CFakeBookmark]::new($text)
 Assert-Check ((Test-Phase3CMetadata $v 4624 (Get-Phase3CBookmarkXml $bad) $seen $now) -eq 'bookmark_format') 'serialized_invalid_bookmark_rejected'
}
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
  $text="<BookmarkList><Bookmark Channel='Security' RecordId='$rid'/></BookmarkList>"
  if($script:badBookmark){$text='<invalid'}
  $record.Bookmark=[Phase3CFakeBookmark]::new($text)
  if($script:failBookmark){$record.Bookmark=[Phase3CBrokenBookmark]::new()}
  $records.Add($record)
 }
 $reader.Records=$records.ToArray();$script:readers.Add($reader)
 return $reader
}
foreach($scenario in @('cap','empty','invalid','select_error','denied','token_refused','bookmark_invalid','bookmark_error')) {
 $script:tokenAllowed=$scenario -ne 'token_refused'
 $script:deny=$scenario -eq 'denied'
 $script:badProvider=$scenario -eq 'invalid'
 $script:failSelect=$scenario -eq 'select_error'
 $script:badBookmark=$scenario -eq 'bookmark_invalid'
 $script:failBookmark=$scenario -eq 'bookmark_error'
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
  bookmark_invalid {
   Assert-Check ($report.status -eq 'stopped_validation_failed' -and $report.failure_rules.bookmark_format -eq 1 -and $report.validation_failed -eq 1) 'bookmark_rule_preserved'
   Assert-Check ($script:readers.Count -eq 1 -and $script:readers[0].Calls -eq 1) 'bookmark_invalid_immediate_stop'
  }
  bookmark_error {
   Assert-Check ($report.status -eq 'stopped_error' -and $report.error_stage -eq 'bookmark_read') 'bookmark_api_error_sanitized'
   Assert-Check ($script:readers.Count -eq 1 -and $script:readers[0].Calls -eq 1) 'bookmark_error_immediate_stop'
  }
  denied {Assert-Check ($report.status -eq 'access_denied' -and $script:readers.Count -eq 0) 'denied_no_retry'}
  token_refused {Assert-Check ($report.status -eq 'stopped_token_check' -and $script:selectors.Count -eq 0) 'no_reader_without_token'}
 }
}
@{status='synthetic_tests_passed';assertions=$script:checks;syntax_errors=@($parseErrors).Count;windows_events_read=0} | ConvertTo-Json -Compress
