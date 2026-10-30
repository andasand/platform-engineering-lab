# Definitions only. Native access is gated by read_security_events.ps1.
function Get-SecurityBookmarkXml([System.Diagnostics.Eventing.Reader.EventBookmark]$Bookmark) {
    if ($null -eq $Bookmark) { throw 'bookmark_missing' }
    $info = [Runtime.Serialization.SerializationInfo]::new($Bookmark.GetType(), [Runtime.Serialization.FormatterConverter]::new())
    $context = [Runtime.Serialization.StreamingContext]::new([Runtime.Serialization.StreamingContextStates]::All)
    $method = [Runtime.Serialization.ISerializable].GetMethod('GetObjectData')
    [void]$method.Invoke($Bookmark, @($info, $context))
    return $info.GetString('BookmarkText')
}

function Assert-SecurityBookmark([string]$Text, [long]$RecordId) {
    if ([string]::IsNullOrEmpty($Text) -or $Text.Length -gt 8192) { throw 'bookmark_format' }
    $settings = [Xml.XmlReaderSettings]::new()
    $settings.DtdProcessing = [Xml.DtdProcessing]::Prohibit
    $settings.XmlResolver = $null
    $settings.MaxCharactersInDocument = 8192
    $inputText = [IO.StringReader]::new($Text)
    $reader = $null
    try {
        $reader = [Xml.XmlReader]::Create($inputText, $settings)
        $document = [Xml.XmlDocument]::new(); $document.XmlResolver = $null
        $document.Load($reader)
        $nodes = $document.SelectNodes('/BookmarkList/Bookmark')
        if ($nodes.Count -ne 1) { throw 'bookmark_format' }
        if ($nodes[0].GetAttribute('Channel') -cne 'Security') { throw 'bookmark_channel' }
        if ($nodes[0].GetAttribute('RecordId') -cne $RecordId.ToString([Globalization.CultureInfo]::InvariantCulture)) { throw 'bookmark_record_id' }
    } finally {
        if ($null -ne $reader) { $reader.Dispose() }
        $inputText.Dispose()
    }
}

function New-SecurityBookmark([string]$Text) {
    # Restore through the Framework's protected serialization constructor.
    # No private fields, binary deserialization or bookmark persistence here.
    $type = [System.Diagnostics.Eventing.Reader.EventBookmark]
    $info = [Runtime.Serialization.SerializationInfo]::new($type, [Runtime.Serialization.FormatterConverter]::new())
    $info.AddValue('BookmarkText', $Text)
    $context = [Runtime.Serialization.StreamingContext]::new([Runtime.Serialization.StreamingContextStates]::All)
    $types = [type[]]@([Runtime.Serialization.SerializationInfo], [Runtime.Serialization.StreamingContext])
    $constructor = $type.GetConstructor([Reflection.BindingFlags]'Instance,NonPublic', $null, $types, $null)
    if ($null -eq $constructor) { throw 'bookmark_api_unsupported' }
    return $constructor.Invoke(@($info, $context))
}

function ConvertTo-SecurityUtc($Value) {
    if ($Value -isnot [DateTime] -or $Value.Kind -eq [DateTimeKind]::Unspecified) { throw 'timestamp_kind' }
    # FILETIME is returned as local DateTime; convert, never relabel its ticks.
    return $Value.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss.fffffff'Z'", [Globalization.CultureInfo]::InvariantCulture)
}

function New-SecuritySelector([bool]$LogonOnly) {
    $paths = [Collections.Generic.List[string]]::new()
    if ($LogonOnly) {
        $paths.Add("Event/EventData/Data[@Name='LogonType']")
    } else {
        foreach ($path in @('Event/System/Provider/@Name', 'Event/System/Channel', 'Event/System/EventID', 'Event/System/EventRecordID', 'Event/System/TimeCreated/@SystemTime')) { $paths.Add($path) }
    }
    return [System.Diagnostics.Eventing.Reader.EventLogPropertySelector]::new($paths)
}

function Read-SecurityMetadata($Event) {
    $selector = $null; $logonSelector = $null; $values = $null; $logonValues = $null
    try {
        $selector = New-SecuritySelector $false
        $values = $Event.GetPropertyValues($selector)
        if ($values.Count -ne 5) { throw 'metadata_shape' }
        if ($values[0] -cne 'Microsoft-Windows-Security-Auditing') { throw 'provider' }
        if ($values[1] -cne 'Security') { throw 'channel' }
        $id = 0; $recordId = [long]0
        if (-not [int]::TryParse([string]$values[2], [ref]$id) -or $id -notin @(4624,4625,4688)) { throw 'event_id' }
        if (-not [long]::TryParse([string]$values[3], [ref]$recordId) -or $recordId -le 0) { throw 'record_id' }
        $metadata = @{provider='Microsoft-Windows-Security-Auditing';channel='Security';event_id=$id;record_id=$recordId;timestamp=(ConvertTo-SecurityUtc $values[4])}
        if ($id -ne 4688) {
            $logonSelector = New-SecuritySelector $true
            $logonValues = $Event.GetPropertyValues($logonSelector)
            if ($logonValues.Count -ne 1) { throw 'logon_type' }
            if ($null -ne $logonValues[0]) {
                $logon = 0
                if (-not [int]::TryParse([string]$logonValues[0], [ref]$logon)) { throw 'logon_type' }
                $metadata.logon_type = $logon
            } elseif ($id -eq 4624) { throw 'logon_type' }
        }
        $bookmarkXml = Get-SecurityBookmarkXml $Event.Bookmark
        Assert-SecurityBookmark $bookmarkXml $recordId
        return @{metadata=$metadata;bookmark=$bookmarkXml}
    } finally {
        try { if ($null -ne $selector) { $selector.Dispose() } }
        finally { if ($null -ne $logonSelector) { $logonSelector.Dispose() } }
        $values = $null; $logonValues = $null
    }
}

function Get-SecurityMetadataHash($Metadata) {
    $logon = if ($Metadata.ContainsKey('logon_type')) { [string]$Metadata.logon_type } else { '-' }
    $parts = @('winsec-metadata-v1', $Metadata.channel, $Metadata.provider, [string]$Metadata.event_id, [string]$Metadata.record_id, $Metadata.timestamp, $logon)
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::ASCII.GetBytes(($parts -join "`n"))))).Replace('-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
}

function Test-SecurityToken {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    try {
        $principal = [Security.Principal.WindowsPrincipal]::new($identity)
        return ($principal.IsInRole([Security.Principal.SecurityIdentifier]::new('S-1-5-32-573')) -and -not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator))
    } finally { $identity.Dispose() }
}

function New-SecurityReader([long]$AnchorId=0) {
    $text = "*[System[Provider[@Name='Microsoft-Windows-Security-Auditing'] and (EventID=4624 or EventID=4625 or EventID=4688)]]"
    if ($AnchorId -gt 0) { $text = "*[System[EventRecordID=$AnchorId]]" }
    $query = [System.Diagnostics.Eventing.Reader.EventLogQuery]::new('Security', [System.Diagnostics.Eventing.Reader.PathType]::LogName, $text)
    $query.ReverseDirection = $false; $query.TolerateQueryErrors = $false
    return [System.Diagnostics.Eventing.Reader.EventLogReader]::new($query)
}

function Invoke-SecurityCapture($Config) {
    if (-not (Test-SecurityToken)) { throw 'token_check' }
    $limit = 0
    if (-not [int]::TryParse([string]$Config.limit, [ref]$limit) -or $limit -lt 1 -or $limit -gt 100) { throw 'batch_limit' }
    if ($Config.anchor_version -cne 'winsec-metadata-v1' -or $Config.start -notin @('oldest','resume')) { throw 'capture_policy' }
    $reader = $null; $anchorReader = $null; $anchor = $null; $lastId = [long]0
    $events = [Collections.Generic.List[object]]::new()
    try {
        if ($null -ne $Config.cursor) {
            if (-not [long]::TryParse([string]$Config.cursor.record_id, [ref]$lastId) -or $lastId -le 0) { throw 'cursor_record_id' }
            Assert-SecurityBookmark $Config.cursor.bookmark $lastId
            if ([string]$Config.cursor.anchor_hash -cnotmatch '^[a-f0-9]{64}$') { throw 'cursor_anchor' }
            try {
                $anchorReader = New-SecurityReader $lastId
                $anchor = $anchorReader.ReadEvent([TimeSpan]::FromSeconds(2))
                if ($null -eq $anchor) { throw 'source_gap' }
                $selected = Read-SecurityMetadata $anchor
                if ($selected.metadata.record_id -ne $lastId -or (Get-SecurityMetadataHash $selected.metadata) -cne $Config.cursor.anchor_hash) { throw 'source_changed' }
            } finally {
                try { if ($null -ne $anchor) { $anchor.Dispose(); $anchor = $null } }
                finally { if ($null -ne $anchorReader) { $anchorReader.Dispose(); $anchorReader = $null } }
                $selected = $null
            }
            $bookmark = New-SecurityBookmark $Config.cursor.bookmark
            $reader = New-SecurityReader
            $reader.Seek($bookmark, [long]1)
            $bookmark = $null
        } else {
            if ($Config.start -ne 'oldest') { throw 'initial_position' }
            $reader = New-SecurityReader
        }
        for ($i=0; $i -lt $limit; $i++) {
            $event = $reader.ReadEvent([TimeSpan]::FromSeconds(2))
            if ($null -eq $event) { break }
            try {
                $row = Read-SecurityMetadata $event
                if ($row.metadata.record_id -le $lastId) { throw 'record_order' }
                $lastId = $row.metadata.record_id
                $events.Add($row)
            } finally { $event.Dispose(); $event = $null; $row = $null }
        }
        return ,$events.ToArray()
    } finally { if ($null -ne $reader) { $reader.Dispose() } }
}
