# Definitions only; invoked exclusively behind read_security_events.ps1's gate.
function Get-SecurityTrialQuery([DateTime]$Cutoff) {
    $culture = [Globalization.CultureInfo]::InvariantCulture
    $upper = $Cutoff.ToString("yyyy-MM-dd'T'HH:mm:ss.fffffff'Z'", $culture)
    $lower = $Cutoff.AddHours(-24).ToString("yyyy-MM-dd'T'HH:mm:ss.fffffff'Z'", $culture)
    $queryText = "*[System[Provider[@Name='Microsoft-Windows-Security-Auditing'] and (EventID=4624 or EventID=4625 or EventID=4688) and TimeCreated[@SystemTime >= '$lower' and @SystemTime <= '$upper']] and (System[EventID=4625 or EventID=4688] or EventData[Data[@Name='LogonType']='2' or Data[@Name='LogonType']='7' or Data[@Name='LogonType']='10' or Data[@Name='LogonType']='11'])]"
    return $queryText
}

function New-SecurityTrialReader([DateTime]$Cutoff) {
    $query = [System.Diagnostics.Eventing.Reader.EventLogQuery]::new('Security', [System.Diagnostics.Eventing.Reader.PathType]::LogName, (Get-SecurityTrialQuery $Cutoff))
    $query.ReverseDirection = $false; $query.TolerateQueryErrors = $false
    $reader = [System.Diagnostics.Eventing.Reader.EventLogReader]::new($query)
    $reader.BatchSize = 1
    return $reader
}

function Get-SecurityTrialRemaining($Clock, [double]$Limit) {
    $remaining = $Limit - $Clock.Elapsed.TotalSeconds
    if ($remaining -le 0) { throw 'trial_deadline' }
    return $remaining
}

function Invoke-SecurityTrialCapture($Config) {
    if (-not (Test-SecurityToken)) { throw 'token_check' }
    if ($Config.limit -ne 10 -or $null -ne $Config.cursor -or $Config.phase -cne '3e') { throw 'trial_scope' }
    $seconds = [double]$Config.capture_timeout_seconds
    if ([double]::IsNaN($seconds) -or [double]::IsInfinity($seconds) -or $seconds -le 0 -or $seconds -gt 45) { throw 'trial_deadline' }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    if ([string]$Config.cutoff_utc -cnotmatch '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{7}Z$') { throw 'trial_window' }
    $cutoff = [DateTime]::ParseExact($Config.cutoff_utc, "yyyy-MM-dd'T'HH:mm:ss.fffffff'Z'", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]'AssumeUniversal,AdjustToUniversal')
    $reader = $null; $last = [long]0
    $rows = [Collections.Generic.List[object]]::new()
    try {
        $null = Get-SecurityTrialRemaining $clock $seconds
        $reader = New-SecurityTrialReader $cutoff
        for ($i=0; $i -lt 10; $i++) {
            $remaining = Get-SecurityTrialRemaining $clock $seconds
            $event = $reader.ReadEvent([TimeSpan]::FromSeconds([Math]::Min(2,$remaining)))
            if ($null -eq $event) { break }
            try {
                $null = Get-SecurityTrialRemaining $clock $seconds
                $row = Read-SecurityMetadata $event
                $metadata = $row.metadata
                $stamp = [DateTime]::ParseExact($metadata.timestamp, "yyyy-MM-dd'T'HH:mm:ss.fffffff'Z'", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]'AssumeUniversal,AdjustToUniversal')
                if ($stamp -gt $cutoff -or $stamp -lt $cutoff.AddHours(-24)) { throw 'trial_window' }
                if ($metadata.event_id -eq 4624 -and $metadata.logon_type -notin @(2,7,10,11)) { throw 'logon_type' }
                if ($metadata.record_id -le $last) { throw 'record_order' }
                $last = $metadata.record_id
                $rows.Add($row)
            } finally { $event.Dispose(); $event=$null; $row=$null; $metadata=$null }
        }
        return ,$rows.ToArray()
    } finally { if ($null -ne $reader) { $reader.Dispose() } }
}

function Test-SecurityTrialAcl([string]$Sddl, [string]$UserSid) {
    $descriptor = [Security.AccessControl.RawSecurityDescriptor]::new($Sddl)
    $allowed = @($UserSid, 'S-1-5-18', 'S-1-5-32-544')
    if ($null -eq $descriptor.Owner -or $descriptor.Owner.Value -notin $allowed) { return $false }
    if ($null -eq $descriptor.DiscretionaryAcl -or $descriptor.DiscretionaryAcl.Count -eq 0) { return $false }
    foreach ($ace in $descriptor.DiscretionaryAcl) {
        if ($ace -isnot [Security.AccessControl.QualifiedAce] -or $ace.IsCallback) { return $false }
        if ($ace.AceQualifier -eq [Security.AccessControl.AceQualifier]::AccessAllowed -and $ace.SecurityIdentifier.Value -notin $allowed) { return $false }
    }
    return $true
}

function Test-SecurityTrialDirectory([string]$Path, [bool]$Child=$false) {
    $expected = Join-Path $env:LOCALAPPDATA 'PlatformEngineeringLab\phase3e'
    $comparison = if ($Child) { [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($Path)) } else { [IO.Path]::GetFullPath($Path) }
    if ($comparison.TrimEnd('\') -ine [IO.Path]::GetFullPath($expected).TrimEnd('\')) { return $false }
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return $false }
    $cursor = Get-Item -LiteralPath $Path
    while ($null -ne $cursor) {
        if (($cursor.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { return $false }
        $cursor = $cursor.Parent
    }
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    try {
        $acl = Get-Acl -LiteralPath $Path
        return (Test-SecurityTrialAcl $acl.GetSecurityDescriptorSddlForm([Security.AccessControl.AccessControlSections]::All) $identity.User.Value)
    } finally { $identity.Dispose() }
}
