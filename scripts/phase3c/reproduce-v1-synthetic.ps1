param([Parameter(Mandatory=$true)][string]$OriginalPath)
$ErrorActionPreference='Stop'
$p=$OriginalPath
if((Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash.ToLowerInvariant() -ne 'b06967923ee2d077d03470bae861c219634582a837e10e9b0d3a30ea7f2aff29') {throw 'Original checksum mismatch'}
$source=[IO.File]::ReadAllText($p)
$start=$source.IndexOf('     $ok=')
$end=$source.IndexOf('     $passed++',$start)
$block=[scriptblock]::Create($source.Substring($start,$end-$start))
foreach($case in @('utc_recent','local_recent','local_23_hours')) {
 $stampValue=[DateTime]::UtcNow.AddHours(-1)
 if($case -eq 'local_recent') {$stampValue=$stampValue.ToLocalTime()}
 if($case -eq 'local_23_hours') {$stampValue=[DateTime]::UtcNow.AddHours(-23).ToLocalTime()}
 $values=@('Microsoft-Windows-Security-Auditing','Security',4624,[long]123,$stampValue,'2')
 $id=4624;$seen=[Collections.Generic.HashSet[long]]::new();$failed=0
 $event=[pscustomobject]@{Bookmark=[pscustomobject]@{BookmarkXml='<BookmarkList><Bookmark Channel="Security" RecordId="123" IsCurrent="true" /></BookmarkList>'}}
 $result='passed'
 try {. $block} catch {$result='validation_failed'}
 [pscustomobject]@{synthetic_case=$case;original_result=$result;validation_failures=$failed;timestamp_kind=$stampValue.Kind.ToString()} | ConvertTo-Json -Compress
}
