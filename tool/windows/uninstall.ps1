$ErrorActionPreference = 'Stop'
$expected = [IO.Path]::GetFullPath((Join-Path $env:LOCALAPPDATA 'Programs\Bloat'))
if ([IO.Path]::GetFullPath($PSScriptRoot) -ne $expected) {
    throw 'Run the installed copy of uninstall.ps1 from LocalAppData\Programs\Bloat.'
}
if ((Get-Item -LiteralPath $expected).Attributes -band [IO.FileAttributes]::ReparsePoint) {
    throw 'Refusing to remove an installation through a directory link.'
}
$registration = Start-Process -FilePath (Join-Path $PSScriptRoot 'bloat.exe') -ArgumentList '--unregister' -Wait -PassThru
if ($registration.ExitCode -ne 0) { throw 'Registration could not be fully removed. Close Bloat and retry. Account data was retained.' }
# The native command removes only this executable's owned protocol, shortcut
# and COM registration. The vault and encrypted Matrix data are kept separately.
Remove-Item -LiteralPath $expected -Recurse
Write-Output 'Removed Bloat application files. Saved accounts and encrypted local data were retained.'
