# Candidate only. Default invocation defines functions and never opens a log.
# A new live run requires separate approval of this version and its checksum.
param([ValidateSet('DefinitionsOnly','Collect')][string]$Mode='DefinitionsOnly')
$ErrorActionPreference='Stop'

function Test-Phase3CMetadata {
 param($Values, [int]$ExpectedId, [string]$BookmarkXml,
       [Collections.Generic.HashSet[long]]$Seen, [DateTime]$NowUtc)
 # Return only a fixed rule identifier, or 'ok'. Never return input values.
 if($ExpectedId -notin @(4624,4625,4688)) {return 'event_id'}
 $expectedCount=if($ExpectedId -eq 4688){5}else{6}
 if($null -eq $Values -or $Values.Count -ne $expectedCount) {return 'metadata_shape'}
 if($Values[0] -cne 'Microsoft-Windows-Security-Auditing') {return 'provider'}
 if($Values[1] -cne 'Security') {return 'channel'}
 $eventId=0
 if(-not [int]::TryParse([string]$Values[2],[ref]$eventId) -or $eventId -ne $ExpectedId) {return 'event_id'}
 $recordId=[long]0
 if(-not [long]::TryParse([string]$Values[3],[ref]$recordId) -or $recordId -le 0) {return 'record_id'}
 if($Seen.Contains($recordId)) {return 'record_id_distinct'}
 if($Values[4] -isnot [DateTime]) {return 'timestamp_type'}
 $stamp=$Values[4]
 if($stamp.Kind -eq [DateTimeKind]::Unspecified -or $NowUtc.Kind -ne [DateTimeKind]::Utc) {return 'timestamp_kind'}
 # Convert the instant, preserving ticks; SpecifyKind would relabel local ticks.
 $stamp=$stamp.ToUniversalTime()
 $age=$NowUtc-$stamp
 if($age.Ticks -lt 0) {return 'timestamp_not_future'}
 if($age.Ticks -gt [TimeSpan]::FromHours(24).Ticks) {return 'timestamp_within_24h'}
 if($ExpectedId -eq 4624) {
  $logonType=0
  if(-not [int]::TryParse([string]$Values[5],[ref]$logonType) -or $logonType -notin @(2,7,10,11)) {return 'logon_type'}
 }
 $xmlReader=$null;$stringReader=$null;$bookmark=$null
 try {
  if([string]::IsNullOrEmpty($BookmarkXml)) {return 'bookmark_format'}
  $settings=[Xml.XmlReaderSettings]::new()
  $settings.DtdProcessing=[Xml.DtdProcessing]::Prohibit
  $settings.XmlResolver=$null
  $settings.MaxCharactersInDocument=16384
  $stringReader=[IO.StringReader]::new($BookmarkXml)
  $xmlReader=[Xml.XmlReader]::Create($stringReader,$settings)
  $bookmark=[Xml.XmlDocument]::new();$bookmark.XmlResolver=$null
  $bookmark.Load($xmlReader)
  $nodes=$bookmark.SelectNodes('/BookmarkList/Bookmark')
  if($nodes.Count -ne 1) {return 'bookmark_format'}
  if($nodes[0].GetAttribute('Channel') -cne 'Security') {return 'bookmark_channel'}
  $bookmarkId=[long]0
  if(-not [long]::TryParse($nodes[0].GetAttribute('RecordId'),[ref]$bookmarkId) -or $bookmarkId -ne $recordId) {return 'bookmark_record_id'}
 } catch {return 'bookmark_format'}
 finally {
  if($null -ne $xmlReader){$xmlReader.Dispose()}
  if($null -ne $stringReader){$stringReader.Dispose()}
  $bookmark=$null
 }
 [void]$Seen.Add($recordId)
 return 'ok'
}

function Get-Phase3CTokenState {
 $identity=[Security.Principal.WindowsIdentity]::GetCurrent()
 try {
  $principal=[Security.Principal.WindowsPrincipal]::new($identity)
  $sid=[Security.Principal.SecurityIdentifier]::new('S-1-5-32-573')
  return ($principal.IsInRole($sid) -and -not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator))
 } finally {$identity.Dispose()}
}

function New-Phase3CReader([int]$Id) {
 $text="*[System[Provider[@Name='Microsoft-Windows-Security-Auditing'] and EventID=$Id and TimeCreated[timediff(@SystemTime) >= 0 and timediff(@SystemTime) <= 86400000]]]"
 if($Id -eq 4624) {
  $text="*[System[Provider[@Name='Microsoft-Windows-Security-Auditing'] and EventID=4624 and TimeCreated[timediff(@SystemTime) >= 0 and timediff(@SystemTime) <= 86400000]] and EventData[(Data[@Name='LogonType']='2' or Data[@Name='LogonType']='7' or Data[@Name='LogonType']='10' or Data[@Name='LogonType']='11')]]"
 }
 $query=[System.Diagnostics.Eventing.Reader.EventLogQuery]::new('Security',[System.Diagnostics.Eventing.Reader.PathType]::LogName,$text)
 $query.ReverseDirection=$true;$query.TolerateQueryErrors=$false
 return [System.Diagnostics.Eventing.Reader.EventLogReader]::new($query)
}

function New-Phase3CSelector([int]$Id) {
 $paths=[Collections.Generic.List[string]]::new()
 foreach($path in @('Event/System/Provider/@Name','Event/System/Channel','Event/System/EventID','Event/System/EventRecordID','Event/System/TimeCreated/@SystemTime')) {$paths.Add($path)}
 if($Id -ne 4688) {$paths.Add("Event/EventData/Data[@Name='LogonType']")}
 return [System.Diagnostics.Eventing.Reader.EventLogPropertySelector]::new($paths)
}

function Get-Phase3CBookmarkXml([System.Diagnostics.Eventing.Reader.EventBookmark]$Bookmark) {
 # Windows PowerShell 5.1/.NET Framework exposes bookmark text through its
 # public ISerializable contract, not a public BookmarkXml property.
 # Invoke the explicit interface method; do not inspect private members or
 # serialize to a stream/file. BookmarkText contains only bookmark metadata.
 if($null -eq $Bookmark){throw 'Bookmark unavailable'}
 $info=[Runtime.Serialization.SerializationInfo]::new($Bookmark.GetType(),[Runtime.Serialization.FormatterConverter]::new())
 $context=[Runtime.Serialization.StreamingContext]::new([Runtime.Serialization.StreamingContextStates]::All)
 $method=[Runtime.Serialization.ISerializable].GetMethod('GetObjectData')
 [void]$method.Invoke($Bookmark,@($info,$context))
 return $info.GetString('BookmarkText')
}

function Invoke-Phase3CValidation {
 $report=@{status='success';counts=@{'4624'=0;'4625'=0;'4688'=0};validation_passed=0;validation_failed=0;failure_rules=@{};error_stage='none';maximum_events=15;window_hours=24;aws_transmission=$false;continuous_collection=$false}
 $seen=[Collections.Generic.HashSet[long]]::new()
 $stage='token_check'
 try {
  if(-not (Get-Phase3CTokenState)) {$report.status='stopped_token_check';$report.error_stage=$stage;return $report}
  foreach($id in @(4624,4625,4688)) {
   $selector=$null;$reader=$null
   try {
    $stage='selector_create';$selector=New-Phase3CSelector $id
    $stage='reader_create';$reader=New-Phase3CReader $id
    for($i=0;$i -lt 5;$i++) {
     $event=$null;$values=$null;$bookmarkXml=$null
     try {
      $stage='event_read';$event=$reader.ReadEvent([TimeSpan]::FromSeconds(2))
      if($null -eq $event){break}
      $report.counts[[string]$id]++
      $stage='property_select';$values=$event.GetPropertyValues($selector)
      $stage='bookmark_read';$bookmarkXml=Get-Phase3CBookmarkXml $event.Bookmark
      $stage='metadata_validation'
      $rule=Test-Phase3CMetadata $values $id $bookmarkXml $seen ([DateTime]::UtcNow)
      if($rule -ne 'ok') {
       $report.validation_failed++;$report.failure_rules[$rule]=1
       $report.status='stopped_validation_failed';$report.error_stage=$stage
       return $report
      }
      $report.validation_passed++
     } finally {
      if($null -ne $event){$event.Dispose()}
      $event=$null;$values=$null;$bookmarkXml=$null
     }
    }
   } finally {
    try {if($null -ne $reader){$reader.Dispose()}}
    finally {if($null -ne $selector){$selector.Dispose()}}
   }
  }
 } catch {
  $exception=$_.Exception;$denied=$false
  while($null -ne $exception) {
   if($exception -is [UnauthorizedAccessException] -or $exception.HResult -eq -2147024891){$denied=$true}
   $exception=$exception.InnerException
  }
  $report.status=if($denied){'access_denied'}else{'stopped_error'}
  $report.error_stage=$stage
 } finally {$seen.Clear()}
 return $report
}

if($Mode -eq 'Collect') {Invoke-Phase3CValidation | ConvertTo-Json -Depth 4 -Compress}
