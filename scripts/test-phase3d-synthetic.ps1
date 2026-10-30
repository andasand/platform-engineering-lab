param([Parameter(Mandatory=$true)][string]$Root)
$ErrorActionPreference='Stop'
$script:checks=0
function Assert-Test($Condition,[string]$Name) {
    if (-not $Condition) { throw "Synthetic assertion failed: $Name" }
    $script:checks++
}
$library=Join-Path $Root 'collectors/windows_security/security_metadata.ps1'
foreach ($path in @($library,(Join-Path $Root 'collectors/windows_security/read_security_events.ps1'),(Join-Path $Root 'scripts/test-phase3d-synthetic.ps1'))) {
    $tokens=$null;$errors=$null
    $null=[Management.Automation.Language.Parser]::ParseFile($path,[ref]$tokens,[ref]$errors)
    Assert-Test (@($errors).Count -eq 0) 'syntax'
}
. ([scriptblock]::Create([IO.File]::ReadAllText($library)))
$utc=[DateTime]::SpecifyKind([DateTime]::Parse('2026-10-30T18:00:00'),[DateTimeKind]::Utc).AddTicks(1234567)
Assert-Test ((ConvertTo-SecurityUtc $utc) -eq '2026-10-30T18:00:00.1234567Z') 'utc_precision'
Assert-Test ((ConvertTo-SecurityUtc $utc.ToLocalTime()) -eq '2026-10-30T18:00:00.1234567Z') 'local_conversion'
Assert-Test ((ConvertTo-SecurityUtc ([DateTime]::FromFileTime($utc.ToFileTimeUtc()))) -eq '2026-10-30T18:00:00.1234567Z') 'native_filetime'
$rejected=$false
try { $null=ConvertTo-SecurityUtc ([DateTime]::SpecifyKind($utc,[DateTimeKind]::Unspecified)) } catch {$rejected=$true}
Assert-Test $rejected 'naive_rejected'
$text='<BookmarkList><Bookmark Channel="Security" RecordId="123" IsCurrent="true"/></BookmarkList>'
$bookmark=New-SecurityBookmark $text
Assert-Test ($bookmark.GetType() -eq [System.Diagnostics.Eventing.Reader.EventBookmark]) 'actual_framework_type'
Assert-Test ($null -eq $bookmark.PSObject.Properties['BookmarkXml']) 'missing_public_property_regression'
Assert-Test ((Get-SecurityBookmarkXml $bookmark) -ceq $text) 'serialization_roundtrip'
Assert-SecurityBookmark (Get-SecurityBookmarkXml $bookmark) 123
foreach ($bad in @('', '<invalid', '<!DOCTYPE x><BookmarkList/>', '<BookmarkList><Bookmark Channel="System" RecordId="123"/></BookmarkList>', '<BookmarkList><Bookmark Channel="Security" RecordId="124"/></BookmarkList>')) {
    $rejected=$false
    try {Assert-SecurityBookmark $bad 123} catch {$rejected=$true}
    Assert-Test $rejected 'bad_bookmark_rejected'
}
$metadata=@{channel='Security';provider='Microsoft-Windows-Security-Auditing';event_id=4624;record_id=123;timestamp='2026-10-30T18:00:00.1234567Z';logon_type=2}
Assert-Test ((Get-SecurityMetadataHash $metadata) -ceq '6767abc99f09bc0dc3641e74a27f267869f6aae5060102a6004bb8975b0247bd') 'python_powershell_anchor_vector'
$metadata.timestamp='2026-10-30T18:00:00.1234568Z'
Assert-Test ((Get-SecurityMetadataHash $metadata) -cne '6767abc99f09bc0dc3641e74a27f267869f6aae5060102a6004bb8975b0247bd') 'seventh_digit_changes_anchor'
Add-Type -TypeDefinition @'
using System;
public class Phase3DSelector : IDisposable {
 public bool LogonOnly; public bool Disposed;
 public void Dispose(){Disposed=true;}
}
public class Phase3DRecord : IDisposable {
 public object[] Values; public object Logon; public bool Disposed;
 public System.Diagnostics.Eventing.Reader.EventBookmark Bookmark {get;set;}
 public object[] GetPropertyValues(Phase3DSelector selector) {
  if(selector.LogonOnly) {
   if((int)Values[2]==4688) throw new InvalidOperationException("forbidden_4688_eventdata");
   return new object[]{Logon};
  }
  return Values;
 }
 public string ToXml(){throw new InvalidOperationException("forbidden_full_xml");}
 public string Username {get{throw new InvalidOperationException("forbidden_identity");}}
 public string CommandLine {get{throw new InvalidOperationException("forbidden_commandline");}}
 public void Dispose(){Disposed=true;}
}
public class Phase3DReader : IDisposable {
 public Phase3DRecord[] Records; public int Calls; public bool Disposed;
 public long SeekOffset; public bool FailSeek;
 public Phase3DRecord ReadEvent(TimeSpan timeout){int i=Calls++;return i<Records.Length?Records[i]:null;}
 public void Seek(System.Diagnostics.Eventing.Reader.EventBookmark bookmark,long offset){
  if(FailSeek)throw new InvalidOperationException("synthetic_seek_failure");SeekOffset=offset;
 }
 public void Dispose(){Disposed=true;}
}
'@
function New-SecuritySelector([bool]$LogonOnly) {
    $selector=[Phase3DSelector]::new();$selector.LogonOnly=$LogonOnly
    $script:selectors.Add($selector)
    return $selector
}
function Test-SecurityToken {return $script:tokenAllowed}
function New-FabricatedRecord([long]$Id,[int]$EventId=4624) {
    $record=[Phase3DRecord]::new()
    $record.Values=@('Microsoft-Windows-Security-Auditing','Security',$EventId,$Id,$utc.ToLocalTime())
    $record.Logon=2
    $record.Bookmark=New-SecurityBookmark "<BookmarkList><Bookmark Channel='Security' RecordId='$Id'/></BookmarkList>"
    return $record
}
function New-SecurityReader([long]$AnchorId=0) {
    $reader=[Phase3DReader]::new()
    $reader.FailSeek=$script:scenario -eq 'seek_failure'
    if($AnchorId -gt 0) {
        $reader.Records=@(New-FabricatedRecord $AnchorId)
        if($script:scenario -eq 'missing_anchor') {$reader.Records=@()}
        if($script:scenario -eq 'changed_anchor') {$reader.Records[0].Values[4]=$utc.AddTicks(1)}
    } else {
        $script:dataReaders++
        $records=[Collections.Generic.List[Phase3DRecord]]::new()
        for($i=0;$i -lt $script:count;$i++) {
            $id=[long](124+$i)
            if($script:scenario -eq 'duplicate'){$id=124}
            if($script:scenario -eq 'backwards'){$id=123}
            $eventId=@(4624,4625,4688)[$i%3]
            $record=New-FabricatedRecord $id $eventId
            if($script:scenario -eq 'bad_metadata'){$record.Values[0]='invalid'}
            $records.Add($record)
        }
        $reader.Records=$records.ToArray()
    }
    $script:readers.Add($reader)
    return $reader
}
foreach($scenario in @('oldest','fresh_empty','resume','empty','cap','missing_anchor','changed_anchor','legacy_hash','seek_failure','duplicate','backwards','bad_metadata','token_denied','no_cursor','old_version','bad_cursor')) {
    $script:scenario=$scenario;$script:tokenAllowed=$scenario -ne 'token_denied'
    $script:selectors=[Collections.Generic.List[Phase3DSelector]]::new()
    $script:readers=[Collections.Generic.List[Phase3DReader]]::new()
    $script:dataReaders=0;$script:count=4
    $config=[pscustomobject]@{limit=3;start='resume';anchor_version='winsec-metadata-v1';cursor=$null}
    if($scenario -in @('oldest','fresh_empty')){$config.start='oldest'}
    elseif($scenario -notin @('no_cursor','token_denied')) {
        $anchor=New-FabricatedRecord 123
        $selected=Read-SecurityMetadata $anchor
        $config.cursor=@{record_id=123;bookmark=$selected.bookmark;anchor_hash=(Get-SecurityMetadataHash $selected.metadata)}
        $anchor.Dispose()
    }
    if($scenario -eq 'bad_cursor'){$config.cursor.bookmark='<invalid'}
    if($scenario -eq 'old_version'){$config.anchor_version='xml-v1'}
    if($scenario -eq 'legacy_hash'){$config.cursor.anchor_hash='a'*64}
    if($scenario -eq 'cap'){$config.limit=100;$script:count=101}
    if($scenario -in @('empty','fresh_empty')){$script:count=0}
    $failed=$false;$rows=@()
    try {$rows=Invoke-SecurityCapture $config} catch {$failed=$true}
    $expectedFailure=$scenario -notin @('oldest','fresh_empty','resume','empty','cap')
    Assert-Test ($failed -eq $expectedFailure) ('capture_'+$scenario)
    if(-not $failed) {
        $expected=if($scenario -in @('empty','fresh_empty')){0}else{$config.limit}
        Assert-Test ($rows.Count -eq $expected) 'bounded_capture'
        if($config.start -eq 'resume'){Assert-Test ($script:readers[-1].SeekOffset -eq 1) 'seek_after_bookmark'}
        foreach($row in $rows) {
            Assert-Test ($row.metadata.timestamp -eq '2026-10-30T18:00:00.1234567Z') 'wire_timestamp'
            Assert-Test ($row.metadata.event_id -ne 4688 -or -not $row.metadata.ContainsKey('logon_type')) 'no_process_eventdata'
        }
    }
    if($scenario -in @('missing_anchor','changed_anchor','legacy_hash','token_denied','no_cursor','old_version','bad_cursor')) {Assert-Test ($script:dataReaders -eq 0) 'no_fallback_on_gap_or_policy'}
    foreach($reader in $script:readers) {
        Assert-Test $reader.Disposed 'reader_disposed'
        Assert-Test ($reader.Calls -le [Math]::Max(1,$config.limit)) 'no_overread'
        for($i=0;$i -lt [Math]::Min($reader.Calls,$reader.Records.Length);$i++){Assert-Test $reader.Records[$i].Disposed 'event_disposed'}
    }
    foreach($selector in $script:selectors){Assert-Test $selector.Disposed 'selector_disposed'}
}
@{status='synthetic_tests_passed';assertions=$script:checks;windows_events_read=0;aws_transmission=$false} | ConvertTo-Json -Compress
