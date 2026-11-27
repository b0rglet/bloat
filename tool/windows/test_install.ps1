# Actual filesystem/PowerShell transactions with synthetic application files.
# No registry, shortcuts, credentials or real native executable are used here.
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'install_lib.ps1')

$root = Join-Path ([IO.Path]::GetTempPath()) ('Bloat installer tests é ' + [Guid]::NewGuid().ToString('N'))
$null = [IO.Directory]::CreateDirectory($root)
$script:passed = 0
function Assert { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw $Message } }
function Fails {
    param([scriptblock]$Action, [string]$Pattern)
    try { & $Action } catch {
        if ($Pattern -and $_.Exception.Message -notmatch $Pattern) { throw }
        return
    }
    throw 'Expected an operation to fail.'
}
function Write-Manifest {
    param([string]$Directory, [object]$Manifest)
    [IO.File]::WriteAllText((Join-Path $Directory 'bloat-install.json'), ($Manifest | ConvertTo-Json -Depth 8), (New-Object Text.UTF8Encoding($false)))
}
function Candidate {
    param([string]$Directory, [string]$Version, [switch]$Uninstaller)
    $null = [IO.Directory]::CreateDirectory((Join-Path $Directory 'data/flutter_assets'))
    $files = [ordered]@{}
    $names = @('bloat.exe', 'bloat_core.dll', 'flutter_windows.dll', 'data/app.so', 'data/icudtl.dat', 'data/flutter_assets/font with spaces.ttf', 'install.ps1', 'uninstall.ps1', 'install_lib.ps1')
    if ($Uninstaller) { $names += 'uninstall.exe' }
    foreach ($name in $names) {
        $path = Join-Path $Directory $name
        [IO.File]::WriteAllText($path, $Version, (New-Object Text.UTF8Encoding($false)))
        $files[$name] = @{ size = (Get-Item -LiteralPath $path).Length; sha256 = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant() }
    }
    Write-Manifest $Directory @{ installer = 'bloat-windows-v1'; schema = 1; architecture = 'arm64'; files = $files }
    $Directory
}
function Fixture {
    $base = Join-Path $root ([Guid]::NewGuid().ToString('N'))
    $null = [IO.Directory]::CreateDirectory((Join-Path $base 'Programs'))
    $null = [IO.Directory]::CreateDirectory((Join-Path $base 'private data'))
    $fixture = [pscustomobject]@{
        Old = (Candidate (Join-Path $base 'old candidate') 'old')
        New = (Candidate (Join-Path $base 'new candidate') 'new')
        Destination = (Join-Path $base 'Programs/Bloat')
        Lock = (Join-Path $base 'private data/application.lock')
        Secret = (Join-Path $base 'private data/account.sentinel')
        Commands = (New-Object 'System.Collections.Generic.List[string]')
        FailRegister = ''
        FailUnregister = $false
        Run = $null
    }
    [IO.File]::WriteAllText($fixture.Secret, 'fixture account must survive')
    [IO.File]::WriteAllBytes($fixture.Lock, [byte[]]@())
    $fixture.Run = {
        param($executable, $action)
        $version = [IO.File]::ReadAllText($executable)
        $fixture.Commands.Add($version + ':' + $action)
        if (($action -eq '--register' -and $version -eq $fixture.FailRegister) -or
            ($action -eq '--unregister' -and $fixture.FailUnregister)) { throw 'Synthetic native registration failure.' }
    }.GetNewClosure()
    $fixture
}
function Install { param($f, $Source) Invoke-BloatInstall $Source $f.Destination $f.Lock $f.Run }
function Version { param($f) [IO.File]::ReadAllText((Join-Path $f.Destination 'bloat.exe')) }
function Clean {
    param($f)
    Assert ([IO.File]::ReadAllText($f.Secret) -eq 'fixture account must survive') 'Saved account was changed.'
    foreach ($suffix in @('.previous', '.pending', '.transaction.json')) {
        Assert (-not (Test-Path -LiteralPath ($f.Destination + $suffix))) 'Transaction was not cleaned up.'
    }
}
function Journal {
    param($f, [string]$Phase, [string]$Operation = 'install', [switch]$Fresh)
    $old = if ($Fresh) { $null } else { (Read-BloatInstallation $f.Old).Hash }
    $new = if ($Operation -eq 'install') { (Read-BloatInstallation $f.New).Hash } else { $null }
    Write-BloatTransaction ($f.Destination + '.transaction.json') @{ installer = 'bloat-windows-v1'; operation = $Operation; phase = $Phase; oldHash = $old; newHash = $new }
}
function Recover { param($f) Restore-BloatTransaction (Get-BloatSlots $f.Destination) $f.Run }
function Test {
    param([string]$Name, [scriptblock]$Action)
    & $Action
    $script:passed++
    Write-Output ('PASS ' + $Name)
}
try {
    Test 'fresh install, upgrade, uninstall preserve accounts' {
        $f = Fixture
        Install $f $f.Old
        Assert ((Version $f) -eq 'old') 'Initial install failed.'
        Install $f $f.New
        Assert ((Version $f) -eq 'new') 'Upgrade failed.'
        Invoke-BloatUninstall $f.Destination $f.Destination $f.Lock $f.Run
        Assert (-not (Test-Path -LiteralPath $f.Destination)) 'Uninstall left application files.'
        Clean $f
    }
    Test 'NSIS candidate installs and removes its uninstaller as an owned file' {
        $f = Fixture
        $nsis = Candidate (Join-Path $root ([Guid]::NewGuid().ToString('N'))) 'nsis' -Uninstaller
        Install $f $f.Old
        Install $f $nsis
        Assert (Test-Path -LiteralPath (Join-Path $f.Destination 'uninstall.exe')) 'Uninstaller was not installed.'
        Install $f $f.New
        Assert (-not (Test-Path -LiteralPath (Join-Path $f.Destination 'uninstall.exe'))) 'Upgrade kept the previous uninstaller.'
        Install $f $nsis
        Invoke-BloatUninstall $f.Destination $f.Destination $f.Lock $f.Run
        Assert (-not (Test-Path -LiteralPath $f.Destination)) 'Uninstall left application files.'
        Assert (@($f.Commands | Where-Object { $_ -eq 'nsis:--unregister' }).Count -eq 1) 'Uninstaller installation was not unregistered.'
        Clean $f
    }
    Test 'Installed apps entry only points at the NSIS uninstaller' {
        $f = Fixture
        Assert ($null -eq (Get-BloatUninstallValues (Read-BloatInstallation $f.Old) '1.0.0+1' 'Publisher')) 'Script-only installation got an entry.'
        $nsis = Read-BloatInstallation (Candidate (Join-Path $root ([Guid]::NewGuid().ToString('N'))) 'nsis' -Uninstaller)
        $values = Get-BloatUninstallValues $nsis '1.2.3+4' 'dev.slopbot'
        $uninstaller = '"' + (Join-Path $nsis.Root 'uninstall.exe') + '"'
        Assert ($values.UninstallString -eq $uninstaller) 'Wrong uninstall command.'
        Assert ($values.QuietUninstallString -eq ($uninstaller + ' /S')) 'Wrong quiet uninstall command.'
        Assert ($values.InstallLocation -eq $nsis.Root) 'Wrong installation location.'
        Assert ($values.DisplayIcon -eq (Join-Path $nsis.Root 'bloat.exe')) 'Wrong icon.'
        Assert ($values.DisplayVersion -eq '1.2.3+4' -and $values.Publisher -eq 'dev.slopbot') 'Wrong version metadata.'
        Assert ($values.NoModify -is [int] -and $values.NoRepair -is [int] -and $values.EstimatedSize -ge 1) 'Wrong DWORD values.'
        $unversioned = Get-BloatUninstallValues $nsis '' $null
        Assert (-not $unversioned.Contains('DisplayVersion') -and -not $unversioned.Contains('Publisher')) 'Empty metadata was written.'
    }
    Test 'installation refuses SYSTEM and elevated tokens under UAC' {
        Assert ($null -eq (Get-BloatTokenRefusal $false $false $true)) 'An ordinary user was refused.'
        Assert ((Get-BloatTokenRefusal $false $true $true) -like '*without administrator rights*') 'An elevated token was accepted.'
        Assert ($null -eq (Get-BloatTokenRefusal $false $true $false)) 'An administrator without UAC was refused.'
        Assert ((Get-BloatTokenRefusal $true $true $true) -like '*SYSTEM account*') 'The SYSTEM account was accepted.'
        Assert ((Get-BloatTokenRefusal $true $false $false) -like '*SYSTEM account*') 'The SYSTEM account was accepted without UAC.'
        if ($env:OS -eq 'Windows_NT') { Assert-BloatUserToken }
    }
    if ($env:OS -eq 'Windows_NT') {
        Test 'a partly written Installed apps entry is completed by the next registration' {
            $saved = $script:BloatUninstallKey
            $parent = 'HKCU:\Software\BloatInstallerTest-' + [Guid]::NewGuid().ToString('N')
            $script:BloatUninstallKey = Join-Path $parent 'dev.slopbot.Bloat'
            try {
                $nsis = Candidate (Join-Path $root ([Guid]::NewGuid().ToString('N'))) 'nsis' -Uninstaller
                $exe = Join-Path $nsis 'bloat.exe'
                $values = Get-BloatUninstallValues (Read-BloatInstallation $nsis) '1.0.0+1' 'dev.slopbot'
                Assert (@($values.Keys)[0] -eq 'InstallLocation') 'The installation is not the first value written.'
                # An interrupted registration: the key and its first value only.
                $null = New-Item -Path $script:BloatUninstallKey -Force
                $null = New-ItemProperty -LiteralPath $script:BloatUninstallKey -Name InstallLocation -Value ([IO.Path]::GetFullPath($nsis)) -PropertyType String
                Update-BloatUninstallEntry $exe '--register'
                $entry = Get-ItemProperty -LiteralPath $script:BloatUninstallKey
                Assert ($entry.DisplayName -eq 'Bloat' -and $entry.UninstallString -eq ('"' + (Join-Path ([IO.Path]::GetFullPath($nsis)) 'uninstall.exe') + '"')) 'The partly written entry was not completed.'
                Update-BloatUninstallEntry $exe '--unregister'
                Assert (-not (Test-Path -LiteralPath $script:BloatUninstallKey)) 'Unregistration left the entry.'
            } finally {
                $script:BloatUninstallKey = $saved
                Remove-Item -LiteralPath $parent -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }
    Test 'Installed apps entry ownership follows the installation directory' {
        $location = Join-Path ([IO.Path]::GetTempPath()) 'Programs/Bloat'
        Assert ((Get-BloatUninstallOwner $null $location) -eq 'absent') 'Missing entry was claimed.'
        Assert ((Get-BloatUninstallOwner ([pscustomobject]@{ InstallLocation = $location.ToUpperInvariant() + '\' }) $location) -eq 'owned') 'Own entry was not recognized.'
        Assert ((Get-BloatUninstallOwner ([pscustomobject]@{ InstallLocation = $location + '.previous' }) $location) -eq 'foreign') 'Another directory was claimed.'
        Assert ((Get-BloatUninstallOwner ([pscustomobject]@{ DisplayName = 'Bloat' }) $location) -eq 'foreign') 'Entry without location was claimed.'
        Assert ((Get-BloatUninstallOwner ([pscustomobject]@{ InstallLocation = 7 }) $location) -eq 'foreign') 'Non-string location was claimed.'
    }
    Test 'failed upgrade restores files and registration' {
        $f = Fixture; Install $f $f.Old; $f.FailRegister = 'new'
        Fails { Install $f $f.New } 'Synthetic'
        Assert ((Version $f) -eq 'old') 'Rollback failed.'
        Assert ($f.Commands[$f.Commands.Count - 1] -eq 'old:--register') 'Old registration was not restored.'
        Clean $f
    }
    Test 'failed initial registration removes the failed installation' {
        $f = Fixture; $f.FailRegister = 'new'
        Fails { Install $f $f.New } 'Synthetic'
        Assert (-not (Test-Path -LiteralPath $f.Destination)) 'Failed install was left active.'
        Assert ($f.Commands.Contains('new:--unregister')) 'Partial registration was not removed.'
        Clean $f
    }
    Test 'a shortcut conflict is named and leaves nothing to recover' {
        # bloat.exe refuses to register over another program's "Bloat" shortcut and
        # still unregisters cleanly, so a fresh install rolls back completely.
        Assert ((Get-BloatNativeFailure 3) -match 'Start menu' -and (Get-BloatNativeFailure 3) -notmatch 'Close Bloat') 'A shortcut conflict was not named.'
        Assert ((Get-BloatNativeFailure 1) -match 'Close Bloat') 'An ordinary registration failure lost its advice.'
        $f = Fixture
        $run = $f.Run
        $conflict = {
            param($executable, $action)
            & $run $executable $action
            if ($action -eq '--register') { throw (Get-BloatNativeFailure 3) }
        }.GetNewClosure()
        Fails { Invoke-BloatInstall $f.New $f.Destination $f.Lock $conflict } 'Start menu'
        Assert (-not (Test-Path -LiteralPath $f.Destination)) 'A conflicting install was left active.'
        Assert ($f.Commands[$f.Commands.Count - 1] -eq 'new:--unregister') 'The conflicting registration was not rolled back.'
        Clean $f
        Install $f $f.New
        Assert ((Version $f) -eq 'new') 'Install after resolving the conflict failed.'; Clean $f
    }
    Test 'failed uninstall retains usable old installation' {
        $f = Fixture; Install $f $f.Old; $f.FailUnregister = $true
        Fails { Invoke-BloatUninstall $f.Destination $f.Destination $f.Lock $f.Run } 'Synthetic'
        Assert ((Version $f) -eq 'old') 'Uninstall failure lost old files.'
        Assert ($f.Commands[$f.Commands.Count - 1] -eq 'old:--register') 'Uninstall rollback lost registration.'
        Clean $f
    }
    foreach ($point in @('journal', 'empty', 'partial receipt', 'partial payload', 'complete')) {
        Test ('interrupted staging: ' + $point) {
            $f = Fixture; Install $f $f.Old; Journal $f 'staging'
            $pending = $f.Destination + '.pending'
            if ($point -ne 'journal') { $null = [IO.Directory]::CreateDirectory($pending) }
            if ($point -eq 'partial receipt') { [IO.File]::WriteAllText((Join-Path $pending 'bloat-install.json'), '{') }
            if ($point -eq 'partial payload') { [IO.File]::WriteAllText((Join-Path $pending 'bloat.exe'), 'n') }
            if ($point -eq 'complete') {
                [IO.Directory]::Delete($pending)
                Copy-BloatCandidate (Read-BloatInstallation $f.New) $pending
            }
            Recover $f; Assert ((Version $f) -eq 'old') 'Staging recovery changed the old version.'; Clean $f
        }
    }
    foreach ($point in @('before rename', 'old renamed', 'new promoted')) {
        Test ('interrupted upgrade: ' + $point) {
            $f = Fixture; Install $f $f.Old
            Copy-BloatCandidate (Read-BloatInstallation $f.New) ($f.Destination + '.pending')
            Journal $f 'promoting'
            if ($point -ne 'before rename') { [IO.Directory]::Move($f.Destination, $f.Destination + '.previous') }
            if ($point -eq 'new promoted') { [IO.Directory]::Move($f.Destination + '.pending', $f.Destination) }
            Recover $f; Assert ((Version $f) -eq 'old') 'Interrupted upgrade did not restore old version.'; Clean $f
        }
    }
    Test 'interrupted initial registration rolls back' {
        $f = Fixture; Copy-BloatCandidate (Read-BloatInstallation $f.New) $f.Destination
        Journal $f 'promoting' -Fresh; Recover $f
        Assert (-not (Test-Path -LiteralPath $f.Destination)) 'Initial recovery left a partial install.'; Clean $f
    }
    Test 'failed rollback retains journal and can retry' {
        $f = Fixture; Install $f $f.Old
        [IO.Directory]::Move($f.Destination, $f.Destination + '.previous')
        Copy-BloatCandidate (Read-BloatInstallation $f.New) $f.Destination
        Journal $f 'promoting'; $f.FailRegister = 'old'
        Fails { Recover $f } 'Synthetic'
        Assert ((Version $f) -eq 'old') 'Rollback did not restore files before registration.'
        Assert (Test-Path -LiteralPath ($f.Destination + '.transaction.json')) 'Recovery receipt was lost.'
        $f.FailRegister = ''; Recover $f; Clean $f
    }
    foreach ($point in @('full', 'partial', 'empty')) {
        Test ('committed upgrade cleanup: ' + $point) {
            $f = Fixture; Install $f $f.Old
            [IO.Directory]::Move($f.Destination, $f.Destination + '.previous')
            Copy-BloatCandidate (Read-BloatInstallation $f.New) $f.Destination
            Journal $f 'committed'
            if ($point -eq 'partial') { [IO.File]::Delete((Join-Path ($f.Destination + '.previous') 'bloat.exe')) }
            if ($point -eq 'empty') {
                Remove-Item -LiteralPath ($f.Destination + '.previous') -Recurse
                $null = [IO.Directory]::CreateDirectory($f.Destination + '.previous')
            }
            Recover $f; Assert ((Version $f) -eq 'new') 'Committed upgrade was rolled back.'; Clean $f
        }
    }
    foreach ($phase in @('promoting', 'committed')) {
        Test ('interrupted uninstall: ' + $phase) {
            $f = Fixture; Install $f $f.Old
            [IO.Directory]::Move($f.Destination, $f.Destination + '.previous')
            Journal $f $phase 'uninstall'; Recover $f
            if ($phase -eq 'promoting') { Assert ((Version $f) -eq 'old') 'Uninstall rollback failed.' }
            else { Assert (-not (Test-Path -LiteralPath $f.Destination)) 'Committed uninstall was restored.' }
            Clean $f
        }
    }
    foreach ($damage in @('modified', 'extra', 'missing receipt')) {
        Test ('existing installation preserved: ' + $damage) {
            $f = Fixture; Install $f $f.Old
            if ($damage -eq 'modified') { [IO.File]::WriteAllText((Join-Path $f.Destination 'bloat.exe'), 'user modification') }
            if ($damage -eq 'extra') { [IO.File]::WriteAllText((Join-Path $f.Destination 'user file.txt'), 'keep') }
            if ($damage -eq 'missing receipt') { [IO.File]::Delete((Join-Path $f.Destination 'bloat-install.json')) }
            Fails { Install $f $f.New }
            Fails { Invoke-BloatUninstall $f.Old $f.Destination $f.Lock $f.Run }
            Assert (Test-Path -LiteralPath $f.Destination) 'Unowned/modified installation was removed.'; Clean $f
        }
    }
    Test 'candidate tampering is rejected before native execution' {
        $f = Fixture; [IO.File]::WriteAllText((Join-Path $f.New 'bloat.exe'), 'tampered')
        Fails { Install $f $f.New } 'differs'
        Assert ($f.Commands.Count -eq 0) 'Tampered candidate executed.'; Clean $f
    }
    foreach ($name in @('../escape', '/absolute', 'C:/drive', 'data/alt:stream', 'data\backslash', 'data/CON.txt', 'data/NUL', 'data/COM1.bin', 'data/trailing.', 'data/trailing ', 'data//empty', 'data/../escape', 'bloat-install.json')) {
        Test ('invalid manifest path: ' + $name) {
            $f = Fixture
            $manifest = [IO.File]::ReadAllText((Join-Path $f.New 'bloat-install.json')) | ConvertFrom-Json
            $manifest.files | Add-Member -MemberType NoteProperty -Name $name -Value @{ size = 0; sha256 = ('0' * 64) }
            Write-Manifest $f.New $manifest
            Fails { Install $f $f.New } 'Invalid installation'
            Assert ($f.Commands.Count -eq 0) 'Invalid path candidate executed.'; Clean $f
        }
    }
    Test 'unknown staging/previous directories are preserved' {
        $f = Fixture; $null = [IO.Directory]::CreateDirectory($f.Destination + '.pending')
        Fails { Install $f $f.New } 'no transaction receipt'
        Assert (Test-Path -LiteralPath ($f.Destination + '.pending')) 'Unknown staging directory was removed.'
    }
    Test 'self-install is rejected' {
        $f = Fixture; Install $f $f.Old
        Fails { Install $f $f.Destination } 'separately extracted'
        Assert ((Version $f) -eq 'old') 'Self-install changed files.'; Clean $f
    }
    Test 'installation lock excludes another installer' {
        $f = Fixture
        $lease = [IO.File]::Open($f.Lock, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
        try { Fails { Install $f $f.New } 'used by another process' } finally { $lease.Dispose() }
        Assert (-not (Test-Path -LiteralPath $f.Destination)) 'Locked installation was changed.'; Clean $f
    }
    Test 'shared running-app lease excludes replacement' {
        $f = Fixture; Install $f $f.Old
        $lease = [IO.File]::Open($f.Lock, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        try { Fails { Install $f $f.New } 'used by another process' } finally { $lease.Dispose() }
        Assert ((Version $f) -eq 'old') 'Running app files were changed.'; Clean $f
    }
    Test 'links in candidate and staging are preserved' {
        $f = Fixture
        $link = Join-Path $f.New 'linked-account'
        # Junctions need no symlink privilege/developer mode on Windows.
        $type = if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) { 'Junction' } else { 'SymbolicLink' }
        $null = New-Item -ItemType $type -Path $link -Target ([IO.Path]::GetDirectoryName($f.Secret))
        Fails { Install $f $f.New } 'links'
        [IO.Directory]::Delete($link)
        Journal $f 'staging'
        $null = [IO.Directory]::CreateDirectory($f.Destination + '.pending')
        $link = Join-Path ($f.Destination + '.pending') 'linked-account'
        $null = New-Item -ItemType $type -Path $link -Target ([IO.Path]::GetDirectoryName($f.Secret))
        Fails { Recover $f } 'links'
        Assert ([IO.File]::ReadAllText($f.Secret) -eq 'fixture account must survive') 'Link target was changed.'
        [IO.Directory]::Delete($link)
        Recover $f; Clean $f
    }
    Write-Output ('Installer transaction tests: ' + $script:passed + ' passed.')
} finally { Remove-Item -LiteralPath $root -Recurse -Force }
