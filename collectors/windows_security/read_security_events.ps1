# Independent source gate. Integration/synthetic tests do not enable this.
$Phase3BRealCollectionApproved = $false
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
try {
    if (-not $Phase3BRealCollectionApproved) { throw 'real_collection_disabled' }
    [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
    . (Join-Path $PSScriptRoot 'security_metadata.ps1')
    $config = [Console]::In.ReadToEnd() | ConvertFrom-Json
    if ($config.phase -eq '3e' -or $config.phase -eq '3e_preflight') {
        . (Join-Path $PSScriptRoot 'phase3e_metadata.ps1')
        if ($config.phase -eq '3e_preflight') {
            $directoryOk = Test-SecurityTrialDirectory $config.parent
            if ($null -ne $config.state_path) { $directoryOk = $directoryOk -and (Test-SecurityTrialDirectory $config.state_path $true) }
            @{token_ok=(Test-SecurityToken);directory_ok=$directoryOk} | ConvertTo-Json -Compress
            exit
        }
        $records = Invoke-SecurityTrialCapture $config
    } else {
        $records = Invoke-SecurityCapture $config
    }
    ConvertTo-Json -InputObject @($records) -Depth 5 -Compress
} catch {
    # Never render native exceptions or selected metadata to diagnostics.
    [Console]::Error.WriteLine('security_metadata_reader_stopped')
    exit 1
}
