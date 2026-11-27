$ErrorActionPreference = 'Stop'
if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { throw 'Bloat installation requires Windows.' }
. (Join-Path $PSScriptRoot 'install_lib.ps1')
Assert-BloatUserToken
$local = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
$programs = Join-Path $local 'Programs'
$null = [IO.Directory]::CreateDirectory($programs)
$destination = Join-Path $programs 'Bloat'
Set-Location -LiteralPath $programs
[Environment]::CurrentDirectory = $programs
Invoke-BloatInstall -Source $PSScriptRoot -Destination $destination -LockPath (Join-Path $local 'dev.slopbot.Bloat/application.lock')
Write-Output ('Installed Bloat in ' + $destination + '. Saved accounts and encrypted data were retained.')
