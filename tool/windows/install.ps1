$ErrorActionPreference = 'Stop'
# Run from an extracted, verified candidate. Keep the source folder until this
# succeeds. No elevation, downloads, credential access, or user-data migration.
$source = $PSScriptRoot
$destination = Join-Path $env:LOCALAPPDATA 'Programs\Bloat'
if (Test-Path $destination) {
    throw 'An installation already exists. Close Bloat and run its uninstall.ps1 before installing this candidate. Account data is retained.'
}
New-Item -ItemType Directory -Path $destination | Out-Null
try {
    Get-ChildItem -LiteralPath $source -Force | Copy-Item -Destination $destination -Recurse
    $registration = Start-Process -FilePath (Join-Path $destination 'bloat.exe') -ArgumentList '--register' -Wait -PassThru
    if ($registration.ExitCode -ne 0) { throw 'Windows registration failed. Close other Bloat instances and retry registration with bloat.exe --register.' }
    Write-Output ('Installed Bloat in ' + $destination)
} catch {
    # Keep a failed candidate reviewable; never recursively delete an unknown
    # installation or touch the separate account directory as recovery.
    throw
}
