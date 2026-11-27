# Filesystem transactions shared by installation and disposable local tests.
# Windows PowerShell 5.1 compatible. Only the registration boundary is injected:
# native bloat.exe commands plus the Installed apps entry that follows them.
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

function Assert-BloatPath {
    param([string]$Path, [bool]$Directory)
    $item = Get-Item -LiteralPath $Path -Force
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $item.PSIsContainer -ne $Directory) {
        throw 'Expected an ordinary installation file/directory, without links.'
    }
}

function Read-BloatInstallation {
    param([string]$Directory, [switch]$AllowMissing)
    $root = [IO.Path]::GetFullPath($Directory).TrimEnd([IO.Path]::DirectorySeparatorChar)
    Assert-BloatPath $root $true
    $receipt = Join-Path $root 'bloat-install.json'
    Assert-BloatPath $receipt $false
    if ((Get-Item -LiteralPath $receipt).Length -gt 2097152) { throw 'Installation manifest is too large.' }
    $bytes = [IO.File]::ReadAllBytes($receipt)
    $manifest = [Text.Encoding]::UTF8.GetString($bytes) | ConvertFrom-Json
    if ($manifest.installer -ne 'bloat-windows-v1' -or $manifest.schema -ne 1 -or
        $manifest.architecture -notin @('x86_64', 'arm64')) { throw 'Unrecognized Bloat installation manifest.' }
    $files = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in $manifest.files.PSObject.Properties) {
        $name = $entry.Name
        if ($name.Length -gt 4096 -or $name -match '[\\:\x00-\x1f<>"|?*]' -or
            $name -eq 'bloat-install.json') { throw 'Invalid installation path.' }
        foreach ($part in $name.Split('/')) {
            if ($part -eq '' -or $part -in @('.', '..') -or $part -match '[. ]$' -or
                $part -match '^(?i:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|$)') { throw 'Invalid installation path component.' }
        }
        if ($files.ContainsKey($name) -or $entry.Value.sha256 -notmatch '^[a-f0-9]{64}$' -or
            [long]$entry.Value.size -lt 0) { throw 'Invalid installation file metadata.' }
        $files.Add($name, $entry.Value)
    }
    foreach ($required in @('bloat.exe', 'bloat_core.dll', 'flutter_windows.dll', 'data/app.so', 'data/icudtl.dat', 'install.ps1', 'uninstall.ps1', 'install_lib.ps1')) {
        if (-not $files.ContainsKey($required)) { throw 'Incomplete Bloat installation manifest.' }
    }
    # Inspect each directory before traversing it; never follow a reparse point.
    $pending = New-Object 'System.Collections.Generic.Stack[string]'
    $pending.Push($root)
    $found = 0
    while ($pending.Count -gt 0) {
        foreach ($item in Get-ChildItem -LiteralPath $pending.Pop() -Force) {
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Installation links are not supported.' }
            if ($item.PSIsContainer) { $pending.Push($item.FullName); continue }
            $name = $item.FullName.Substring($root.Length + 1).Replace('\', '/')
            if ($name -eq 'bloat-install.json') { continue }
            if (-not $files.ContainsKey($name)) { throw 'Installation contains an unowned file; it was preserved.' }
            $expected = $files[$name]
            if ($item.Length -ne [long]$expected.size -or
                (Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256).Hash.ToLowerInvariant() -ne $expected.sha256) {
                throw 'An installation file differs from its manifest; it was preserved.'
            }
            $found++
        }
    }
    if (-not $AllowMissing -and $found -ne $files.Count) { throw 'Installation files are missing.' }
    [pscustomobject]@{ Root = $root; Files = $files; Bytes = $bytes;
        Hash = (Get-FileHash -LiteralPath $receipt -Algorithm SHA256).Hash.ToLowerInvariant() }
}

function Assert-BloatReceipt {
    param([string]$Directory, [string]$Hash, [switch]$AllowMissing)
    $installation = Read-BloatInstallation $Directory -AllowMissing:$AllowMissing
    if ($installation.Hash -ne $Hash) { throw 'Installation transaction does not own these files.' }
    $installation
}

function Remove-BloatInstallation {
    param([string]$Directory, [string]$Hash)
    if (-not (Test-Path -LiteralPath $Directory)) { return }
    Assert-BloatPath $Directory $true
    # A crash can leave an empty directory after deleting the receipt. The
    # caller has already checked the journal; delete only if it is still empty.
    if (@(Get-ChildItem -LiteralPath $Directory -Force).Count -eq 0) {
        [IO.Directory]::Delete($Directory, $false)
        return
    }
    $installation = Assert-BloatReceipt $Directory $Hash -AllowMissing
    # Delete the receipt last so interrupted cleanup can check remaining files.
    foreach ($name in $installation.Files.Keys) {
        $file = Join-Path $Directory $name
        if (Test-Path -LiteralPath $file) { [IO.File]::Delete($file) }
    }
    $directories = @(Get-ChildItem -LiteralPath $Directory -Directory -Recurse -Force | Sort-Object { $_.FullName.Length } -Descending)
    foreach ($item in $directories) { [IO.Directory]::Delete($item.FullName, $false) }
    [IO.File]::Delete((Join-Path $Directory 'bloat-install.json'))
    [IO.Directory]::Delete($Directory, $false)
}

function Write-BloatTransaction {
    param([string]$Path, [object]$Value)
    $temporary = $Path + '.' + [Guid]::NewGuid().ToString('N') + '.tmp'
    $bytes = [Text.Encoding]::UTF8.GetBytes(($Value | ConvertTo-Json -Depth 8))
    $file = [IO.File]::Open($temporary, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try { $file.Write($bytes, 0, $bytes.Length); $file.Flush($true) } finally { $file.Dispose() }
    try {
        if (Test-Path -LiteralPath $Path) { [IO.File]::Replace($temporary, $Path, [NullString]::Value) }
        else { [IO.File]::Move($temporary, $Path) }
    } finally { if (Test-Path -LiteralPath $temporary) { [IO.File]::Delete($temporary) } }
}

function Get-BloatSlots {
    param([string]$Destination)
    $parent = [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($Destination))
    Assert-BloatPath $parent $true
    @{ Current = $Destination; Pending = $Destination + '.pending'; Previous = $Destination + '.previous'; Journal = $Destination + '.transaction.json' }
}

function Restore-BloatTransaction {
    param([hashtable]$Slots, [scriptblock]$Run)
    if (-not (Test-Path -LiteralPath $Slots.Journal)) {
        if ((Test-Path -LiteralPath $Slots.Previous) -or (Test-Path -LiteralPath $Slots.Pending)) {
            throw 'An installation directory has no transaction receipt; it was preserved.'
        }
        return
    }
    Assert-BloatPath $Slots.Journal $false
    if ((Get-Item -LiteralPath $Slots.Journal).Length -gt 16384) { throw 'Invalid installation transaction.' }
    $state = [IO.File]::ReadAllText($Slots.Journal) | ConvertFrom-Json
    if ($state.installer -ne 'bloat-windows-v1' -or $state.phase -notin @('staging', 'promoting', 'committed') -or
        $state.operation -notin @('install', 'uninstall') -or
        ($null -ne $state.oldHash -and $state.oldHash -notmatch '^[a-f0-9]{64}$') -or
        ($state.operation -eq 'install' -and $state.newHash -notmatch '^[a-f0-9]{64}$') -or
        ($state.operation -eq 'uninstall' -and ($state.phase -eq 'staging' -or $null -eq $state.oldHash -or $null -ne $state.newHash))) {
        throw 'Invalid installation transaction receipt.'
    }
    if ($state.phase -eq 'staging') {
        if (Test-Path -LiteralPath $Slots.Previous) { throw 'Unexpected previous installation during staging; it was preserved.' }
        # Staging is a new directory reserved by this journal before copying.
        # A partial copy can contain short files or a partial receipt. Inspect
        # the entire tree without following links before removing owned copies.
        if (Test-Path -LiteralPath $Slots.Pending) {
            Assert-BloatPath $Slots.Pending $true
            $directories = New-Object 'System.Collections.Generic.Stack[string]'
            $directories.Push($Slots.Pending)
            while ($directories.Count -gt 0) {
                foreach ($item in Get-ChildItem -LiteralPath $directories.Pop() -Force) {
                    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Staging links were preserved.' }
                    if ($item.PSIsContainer) { $directories.Push($item.FullName) }
                }
            }
            Remove-Item -LiteralPath $Slots.Pending -Recurse -Force
        }
        [IO.File]::Delete($Slots.Journal)
        return
    } elseif ($state.phase -eq 'promoting') {
        if (Test-Path -LiteralPath $Slots.Previous) {
            $null = Assert-BloatReceipt $Slots.Previous $state.oldHash
            if (Test-Path -LiteralPath $Slots.Current) {
                $null = Assert-BloatReceipt $Slots.Current $state.newHash
                [IO.Directory]::Move($Slots.Current, $Slots.Pending)
            }
            [IO.Directory]::Move($Slots.Previous, $Slots.Current)
        } elseif ($null -eq $state.oldHash -and (Test-Path -LiteralPath $Slots.Current)) {
            $null = Assert-BloatReceipt $Slots.Current $state.newHash
            & $Run (Join-Path $Slots.Current 'bloat.exe') '--unregister'
            [IO.Directory]::Move($Slots.Current, $Slots.Pending)
        }
        if ($null -ne $state.oldHash) {
            $null = Assert-BloatReceipt $Slots.Current $state.oldHash
            & $Run (Join-Path $Slots.Current 'bloat.exe') '--register'
        }
    } elseif ($state.operation -eq 'install') {
        $null = Assert-BloatReceipt $Slots.Current $state.newHash
    } elseif (Test-Path -LiteralPath $Slots.Current) {
        throw 'An unexpected installation appeared during removal; it was preserved.'
    }
    if (Test-Path -LiteralPath $Slots.Previous) { Remove-BloatInstallation $Slots.Previous $state.oldHash }
    if (Test-Path -LiteralPath $Slots.Pending) { Remove-BloatInstallation $Slots.Pending $state.newHash }
    [IO.File]::Delete($Slots.Journal)
}

function Copy-BloatCandidate {
    param([object]$Source, [string]$Destination)
    if (Test-Path -LiteralPath $Destination) { throw 'Staging directory already exists.' }
    $null = [IO.Directory]::CreateDirectory($Destination)
    $receipt = [IO.File]::Open((Join-Path $Destination 'bloat-install.json'), [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try { $receipt.Write($Source.Bytes, 0, $Source.Bytes.Length); $receipt.Flush($true) } finally { $receipt.Dispose() }
    foreach ($name in $Source.Files.Keys) {
        $file = Join-Path $Destination $name
        $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($file))
        [IO.File]::Copy((Join-Path $Source.Root $name), $file, $false)
        $flush = [IO.File]::Open($file, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::Read)
        try { $flush.Flush($true) } finally { $flush.Dispose() }
    }
    $null = Assert-BloatReceipt $Destination $Source.Hash
}

function Get-BloatNativeFailure {
    param([int]$ExitCode)
    # bloat.exe --register exits with 3 when the Start menu already holds something
    # else under Bloat's shortcut name. It never replaces that, and closing Bloat
    # does not help.
    if ($ExitCode -eq 3) {
        return 'Bloat could not register because the Start menu already has a different "Bloat" shortcut. Rename or remove that shortcut and retry; saved accounts are retained.'
    }
    'Bloat could not complete installation registration. Close Bloat and retry; saved accounts are retained.'
}

function Invoke-BloatNativeCommand {
    param([string]$Executable, [string]$Action)
    $process = Start-Process -FilePath $Executable -ArgumentList $Action -Wait -PassThru
    if ($process.ExitCode -ne 0) { throw (Get-BloatNativeFailure $process.ExitCode) }
}

$BloatUninstallKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\dev.slopbot.Bloat'

# Installed apps values for a verified installation. Only installations that
# ship the NSIS uninstaller get an entry; it never points at a script.
# Installation is per user. An elevated token (Run as administrator, or an
# administrator's credentials) or the SYSTEM account would install into that
# account's profile and start Bloat with its rights. With UAC off every
# administrator token is elevated, so elevation is refused only under UAC.
function Get-BloatTokenRefusal {
    param([bool]$IsSystem, [bool]$IsElevated, [bool]$UacEnabled)
    if ($IsSystem) {
        return 'Bloat cannot be installed by the SYSTEM account. Run the installer as the Windows user who will use Bloat.'
    }
    if ($IsElevated -and $UacEnabled) {
        return 'Run the installer without administrator rights. Bloat is installed for the signed-in Windows user, and an elevated installer would install it for the administrator account instead.'
    }
    $null
}

function Assert-BloatUserToken {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $elevated = ([Security.Principal.WindowsPrincipal]$identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    $lua = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' -Name EnableLUA -ErrorAction SilentlyContinue).EnableLUA
    $refusal = Get-BloatTokenRefusal $identity.IsSystem $elevated ($lua -ne 0)
    if ($refusal) { throw $refusal }
}

function Get-BloatUninstallValues {
    param([object]$Installation, [string]$Version, [string]$Publisher)
    if (-not $Installation.Files.ContainsKey('uninstall.exe')) { return $null }
    $size = 0L
    foreach ($file in $Installation.Files.Values) { $size += [long]$file.size }
    $uninstaller = '"' + (Join-Path $Installation.Root 'uninstall.exe') + '"'
    # Values are written in this order. InstallLocation comes first, so that a
    # key left by an interrupted registration still names its installation and
    # is recognized and rewritten by the next one instead of blocking it.
    $values = [ordered]@{
        InstallLocation = $Installation.Root
        DisplayName = 'Bloat'
        DisplayIcon = (Join-Path $Installation.Root 'bloat.exe')
        UninstallString = $uninstaller
        QuietUninstallString = $uninstaller + ' /S'
        NoModify = 1
        NoRepair = 1
        EstimatedSize = [int][Math]::Min([Math]::Ceiling($size / 1024), [int]::MaxValue)
    }
    if ($Version) { $values.DisplayVersion = $Version }
    if ($Publisher) { $values.Publisher = $Publisher }
    $values
}

# 'absent', 'owned' (same installation directory) or 'foreign'.
function Get-BloatUninstallOwner {
    param([object]$Entry, [string]$Root)
    if ($null -eq $Entry) { return 'absent' }
    $location = $Entry.PSObject.Properties['InstallLocation']
    if ($null -ne $location -and $location.Value -is [string] -and
        $location.Value.TrimEnd('\', '/').Equals($Root.TrimEnd('\', '/'), [StringComparison]::OrdinalIgnoreCase)) { return 'owned' }
    'foreign'
}

# Writes or removes the Installed apps entry after the matching native
# registration command. A failure here fails that step, so the transaction
# restores files, native registration and this entry together.
function Update-BloatUninstallEntry {
    param([string]$Executable, [string]$Action)
    $root = [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($Executable))
    $entry = $null
    if (Test-Path -LiteralPath $BloatUninstallKey) { $entry = Get-ItemProperty -LiteralPath $BloatUninstallKey }
    $owner = Get-BloatUninstallOwner $entry $root
    $values = $null
    if ($Action -eq '--register') {
        if ($owner -eq 'foreign') { throw 'Another installation owns the Bloat Installed apps entry; it was preserved.' }
        $version = (Get-Item -LiteralPath $Executable).VersionInfo
        $values = Get-BloatUninstallValues (Read-BloatInstallation $root) $version.ProductVersion $version.CompanyName
    }
    if ($null -eq $values) {
        # Unregistration, or an installation without the NSIS uninstaller.
        if ($owner -eq 'owned') { Remove-Item -LiteralPath $BloatUninstallKey -Recurse }
        return
    }
    if ($owner -eq 'owned') { Remove-Item -LiteralPath $BloatUninstallKey -Recurse }
    # Creates missing parent keys. Only an absent or value-less key reaches here.
    $null = New-Item -Path $BloatUninstallKey -Force
    foreach ($value in $values.GetEnumerator()) {
        $type = if ($value.Value -is [int]) { 'DWord' } else { 'String' }
        $null = New-ItemProperty -LiteralPath $BloatUninstallKey -Name $value.Key -Value $value.Value -PropertyType $type
    }
}

function Invoke-BloatRegistration {
    param([string]$Executable, [string]$Action)
    Invoke-BloatNativeCommand $Executable $Action
    if ($Action -in @('--register', '--unregister')) { Update-BloatUninstallEntry $Executable $Action }
}

function Invoke-BloatInstall {
    param([string]$Source, [string]$Destination, [string]$LockPath,
        [scriptblock]$Run = ${function:Invoke-BloatRegistration})
    $candidate = Read-BloatInstallation $Source
    $slots = Get-BloatSlots $Destination
    foreach ($slot in @($slots.Current, $slots.Pending, $slots.Previous)) {
        $path = [IO.Path]::GetFullPath($slot)
        if ($candidate.Root.Equals($path, [StringComparison]::OrdinalIgnoreCase) -or
            $candidate.Root.StartsWith($path + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
            throw 'Run install.ps1 from a separately extracted candidate.'
        }
    }
    & $Run (Join-Path $candidate.Root 'bloat.exe') '--prepare-install'
    Assert-BloatPath $LockPath $false
    $lease = [IO.File]::Open($LockPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
    try {
        Restore-BloatTransaction $slots $Run
        $old = $null
        if (Test-Path -LiteralPath $slots.Current) { $old = (Read-BloatInstallation $slots.Current).Hash }
        $state = @{ installer = 'bloat-windows-v1'; operation = 'install'; phase = 'staging'; oldHash = $old; newHash = $candidate.Hash }
        Write-BloatTransaction $slots.Journal $state
        try {
            Copy-BloatCandidate $candidate $slots.Pending
            $state.phase = 'promoting'
            Write-BloatTransaction $slots.Journal $state
            if ($null -ne $old) { [IO.Directory]::Move($slots.Current, $slots.Previous) }
            [IO.Directory]::Move($slots.Pending, $slots.Current)
            & $Run (Join-Path $slots.Current 'bloat.exe') '--register'
            $state.phase = 'committed'
            Write-BloatTransaction $slots.Journal $state
        } catch {
            $failure = $_
            Restore-BloatTransaction $slots $Run
            throw $failure
        }
        Restore-BloatTransaction $slots $Run
    } finally { $lease.Dispose() }
}

function Invoke-BloatUninstall {
    param([string]$Source, [string]$Destination, [string]$LockPath,
        [scriptblock]$Run = ${function:Invoke-BloatRegistration})
    $candidate = Read-BloatInstallation $Source
    $slots = Get-BloatSlots $Destination
    & $Run (Join-Path $candidate.Root 'bloat.exe') '--prepare-install'
    Assert-BloatPath $LockPath $false
    $lease = [IO.File]::Open($LockPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
    try {
        Restore-BloatTransaction $slots $Run
        if (-not (Test-Path -LiteralPath $slots.Current)) { return }
        $old = Read-BloatInstallation $slots.Current
        $state = @{ installer = 'bloat-windows-v1'; operation = 'uninstall'; phase = 'promoting'; oldHash = $old.Hash; newHash = $null }
        Write-BloatTransaction $slots.Journal $state
        try {
            & $Run (Join-Path $slots.Current 'bloat.exe') '--unregister'
            [IO.Directory]::Move($slots.Current, $slots.Previous)
            $state.phase = 'committed'
            Write-BloatTransaction $slots.Journal $state
        } catch {
            $failure = $_
            Restore-BloatTransaction $slots $Run
            throw $failure
        }
        Restore-BloatTransaction $slots $Run
    } finally { $lease.Dispose() }
}
