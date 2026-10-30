# Native Windows 11 adapter. This gate is intentionally NOT a command-line flag.
# Change only after the user explicitly approves real collection.
$Phase3BRealCollectionApproved = $false
if (-not $Phase3BRealCollectionApproved) {
    throw 'Actual Windows Security collection is disabled pending explicit approval.'
}
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
$config = [Console]::In.ReadToEnd() | ConvertFrom-Json
if ($config.limit -lt 1 -or $config.limit -gt 100) { throw 'Invalid batch limit' }
$pathType = [System.Diagnostics.Eventing.Reader.PathType]::LogName
$queryText = "*[System[Provider[@Name='Microsoft-Windows-Security-Auditing'] and (EventID=4624 or EventID=4625 or EventID=4688)]]"
$query = New-Object System.Diagnostics.Eventing.Reader.EventLogQuery('Security', $pathType, $queryText)
$query.ReverseDirection = $false
$query.TolerateQueryErrors = $false
$reader = $null
try {
    if ($null -ne $config.cursor) {
        # Verify the anchored record still exists and has not been replaced by
        # record-ID reuse after clearing/restoring the channel. Never reset silently.
        $recordId = [long]$config.cursor.record_id
        if ($recordId -le 0) { throw 'Invalid cursor' }
        $anchorQuery = New-Object System.Diagnostics.Eventing.Reader.EventLogQuery('Security', $pathType, "*[System[EventRecordID=$recordId]]")
        $anchorReader = New-Object System.Diagnostics.Eventing.Reader.EventLogReader($anchorQuery)
        try {
            $anchor = $anchorReader.ReadEvent()
            if ($null -eq $anchor) { throw 'Source gap: bookmark record is absent' }
            try {
                $sha = [System.Security.Cryptography.SHA256]::Create()
                try {
                    $bytes = [System.Text.Encoding]::UTF8.GetBytes($anchor.ToXml())
                    $digest = ([System.BitConverter]::ToString($sha.ComputeHash($bytes))).Replace('-', '').ToLowerInvariant()
                } finally { $sha.Dispose() }
                if ($digest -ne $config.cursor.anchor_hash) { throw 'Source gap: bookmark record changed' }
            } finally { $anchor.Dispose() }
        } finally { $anchorReader.Dispose() }
        $bookmark = New-Object System.Diagnostics.Eventing.Reader.EventBookmark([string]$config.cursor.bookmark)
        $reader = New-Object System.Diagnostics.Eventing.Reader.EventLogReader($query)
        $reader.Seek($bookmark, [long]1)
    } else {
        if ($config.start -ne 'oldest') { throw 'Explicit initial position required' }
        $reader = New-Object System.Diagnostics.Eventing.Reader.EventLogReader($query)
    }
    $events = New-Object System.Collections.Generic.List[object]
    for ($i = 0; $i -lt $config.limit; $i++) {
        $event = $reader.ReadEvent([TimeSpan]::FromSeconds(2))
        if ($null -eq $event) { break }
        try {
            $events.Add(@{ xml = $event.ToXml(); bookmark = $event.Bookmark.BookmarkXml })
        } finally { $event.Dispose() }
    }
    # Raw XML exists only in this local pipe; the Python adapter allowlists fields
    # before persistence. Do not redirect this output to a log or transcript.
    ConvertTo-Json -InputObject @($events.ToArray()) -Depth 5 -Compress
} finally {
    if ($null -ne $reader) { $reader.Dispose() }
}
