$ErrorActionPreference = 'Stop'
if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { throw 'Bloat removal requires Windows.' }
. (Join-Path $PSScriptRoot 'install_lib.ps1')
$local = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
$programs = Join-Path $local 'Programs'
# Windows holds the process working directory open. Release the installed
# directory before renaming it, including when launched from inside Bloat.
Set-Location -LiteralPath $programs
[Environment]::CurrentDirectory = $programs
Invoke-BloatUninstall -Source $PSScriptRoot -Destination (Join-Path $local 'Programs/Bloat') -LockPath (Join-Path $local 'dev.slopbot.Bloat/application.lock')
Write-Output 'Removed Bloat application files. Saved accounts and encrypted local data were retained.'
