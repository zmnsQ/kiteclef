# Shared by the two entry points. Windows PowerShell 5.1, native 64-bit process.
function Get-VddRelease {
    param([string]$Architecture = [Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString())
    switch ($Architecture) {
        'X64' {
            $asset = 'VirtualDisplayDriver-x86.Driver.Only.zip'
            $zip = 'e24210692b442b39af763536330ce78b423f19342b7a7792c26de3944e418b3a'
            $files = @{
                'MttVDD.inf' = '550d211fe481e74dfe3f9d724ed78be48b3a9113405965d683d9373e8d672f5d'
                'mttvdd.cat' = '08a0093fc9b2e32b287a6f8a77ca4de0a31830d29fc33d2b13a918dc859468f6'
                'MttVDD.dll' = 'c9ca837f57a98fbd43bc416a7f535a95843626e7759eaf85cf0cd7ce334dbb05'
                'vdd_settings.xml' = 'edb2501d6d5da17f66d15d4b97a6f4a3f0d8963165ac4a6a6259d95118288020'
            }
        }
        'Arm64' {
            $asset = 'VirtualDisplayDriver-ARM64.Driver.Only.zip'
            $zip = 'dcd487161469c726bab60f174a7e7f70ee02afd437cad0d5c0e6755953de5a25'
            $files = @{
                'MttVDD.inf' = 'a8b8d1c939ee49bb44b4cc3ef9a820b9943b1dbfa456d5b6880b6f106b51011b'
                'mttvdd.cat' = '9e62dd01de5d80773819e6c92c76dacb175b4632e0d551026975da5f815b5a97'
                'MttVDD.dll' = '9bd5429a71f2103309b291c18d97daa5e2d8e1a35794f375ae718f1f1eb27c4f'
                'vdd_settings.xml' = 'c023e471dd760b1f2e17e38e1eb6139b05b6e5fad2952f9f34de678fda981723'
            }
        }
        default { throw "Unsupported Windows architecture: $Architecture. The pinned release supports x64 and ARM64." }
    }
    [pscustomobject]@{ Architecture=$Architecture; Asset=$asset; Hash=$zip; Files=$files
        Url="https://github.com/VirtualDrivers/Virtual-Display-Driver/releases/download/25.7.23/$asset" }
}

function Initialize-VddSetup {
    if ($env:OS -ne 'Windows_NT' -or [Environment]::OSVersion.Version.Build -lt 19041) {
        throw 'Windows 10 version 2004 (build 19041) or later is required.'
    }
    if ([Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ne [Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture) {
        throw 'Run native PowerShell for this Windows architecture.'
    }
    if (-not ('Kiteclef.Vdd.Setup' -as [type])) { Add-Type -Path (Join-Path $PSScriptRoot 'MttVddSetup.cs') }
}

function Assert-VddAdministrator {
    $user = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($user)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Open native PowerShell with Run as administrator, or use -PlanOnly.'
    }
}

function Assert-VddHash($Path, $Expected) {
    if ((Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash -ne $Expected) {
        throw "SHA-256 mismatch: $Path"
    }
}

function Assert-VddDriverFiles($Directory, $Release) {
    foreach ($name in 'MttVDD.inf','mttvdd.cat','MttVDD.dll') {
        $file = Join-Path $Directory $name
        Assert-VddHash $file $Release.Files[$name]
        if ($name -ne 'MttVDD.inf') {
            $sig = Get-AuthenticodeSignature -LiteralPath $file
            if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Thumbprint -ne '3CF8CF26D8BA266C3A483AB7D26D4A818E317D76') {
                throw "Signature check failed for $file ($($sig.Status))."
            }
        }
    }
}

function Get-VddDriverArchive($Work, $Release, $LocalZip) {
    $archive = Join-Path $Work $Release.Asset
    if ($LocalZip) { [IO.File]::Copy((Get-Item -LiteralPath $LocalZip).FullName,$archive,$false) }
    else { Invoke-WebRequest -UseBasicParsing -Uri $Release.Url -OutFile $archive }
    Assert-VddHash $archive $Release.Hash
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [IO.Compression.ZipFile]::OpenRead($archive)
    try {
        foreach ($name in $Release.Files.Keys) {
            $entry = $zip.GetEntry("VirtualDisplayDriver/$name")
            if (-not $entry) { throw "Missing pinned entry $name in the archive." }
            [IO.Compression.ZipFileExtensions]::ExtractToFile($entry,(Join-Path $Work $name))
        }
    } finally { $zip.Dispose() }
    Assert-VddDriverFiles $Work $Release
    Assert-VddHash (Join-Path $Work 'vdd_settings.xml') $Release.Files['vdd_settings.xml']
}

function Get-VddPackages($Release) {
    $directory = Join-Path $env:SystemRoot 'INF'
    foreach ($inf in Get-ChildItem -LiteralPath $directory -Filter 'oem*.inf' -File) {
        if ($inf.Name -notmatch '^oem[0-9]+\.inf$' -or (Get-FileHash -LiteralPath $inf.FullName).Hash -ne $Release.Files['MttVDD.inf']) { continue }
        $store = [Kiteclef.Vdd.Setup]::StoreInf($inf.FullName)
        if ([IO.Path]::GetFileName($store) -ne 'MttVDD.inf') { throw "Unexpected driver store path: $store" }
        Assert-VddDriverFiles ([IO.Path]::GetDirectoryName($store)) $Release
        [pscustomobject]@{ Published=$inf.Name; StoreInf=$store }
    }
}

function Get-VddDevices {
    foreach ($device in Get-PnpDevice | Where-Object { $_.ClassGuid -eq '{4d36e968-e325-11ce-bfc1-08002be10318}' }) {
        $ids = @((Get-PnpDeviceProperty -InstanceId $device.InstanceId -KeyName 'DEVPKEY_Device_HardwareIds').Data)
        if (-not ($ids -contains 'Root\MttVDD' -or $ids -contains 'MttVDD')) { continue }
        if (@($ids | Where-Object { $_ -notin 'Root\MttVDD','MttVDD' }).Count) { throw "Mixed hardware IDs on $($device.InstanceId)." }
        $binding = (Get-PnpDeviceProperty -InstanceId $device.InstanceId -KeyName 'DEVPKEY_Device_DriverInfPath').Data
        [pscustomobject]@{ InstanceId=$device.InstanceId; Published=$binding; Present=$device.Present; Status=$device.Status }
    }
}

function Get-VddRemovalPlan([object[]]$Packages, [object[]]$Devices, [string]$InstanceId) {
    if ($packages.Count -gt 1) { throw 'Multiple published copies of the pinned driver. Inspect the store.' }
    $allowed = @($devices | Where-Object { $packages.Count -eq 1 -and $_.Published -eq $packages[0].Published })
    if ($InstanceId) {
        $remove = @($allowed | Where-Object { $_.InstanceId -eq $InstanceId })
        if ($remove.Count -ne 1) { throw "Instance is not uniquely bound to the pinned MttVDD package: $InstanceId" }
    } else {
        if ($devices.Count -ne $allowed.Count) { throw 'A display with the MttVDD hardware ID is bound to another package.' }
        if ($allowed.Count -gt 1) { throw "Select exactly one instance with -InstanceId: $($allowed.InstanceId -join ', ')" }
        $remove = $allowed
    }
    $deletePackage = $packages.Count -eq 1 -and $allowed.Count -eq $remove.Count
    [pscustomobject]@{ Devices=@($remove); DeletePackage=$deletePackage }
}

function Invoke-VddPnP([string[]]$Arguments) {
    $pnp = Join-Path $env:SystemRoot 'System32\pnputil.exe'
    & $pnp @Arguments | Out-Host
    if ($LASTEXITCODE -notin 0,3010) { throw "PnPUtil exited $LASTEXITCODE ($Arguments)." }
    if ($LASTEXITCODE -eq 3010) { Write-Warning 'Windows requests a restart to finish the change.' }
}

function Invoke-VddLocked([scriptblock]$Action) {
    $lock = [Threading.Mutex]::new($false, 'Global\Kiteclef-MttVDD-Setup')
    try {
        try { $owned = $lock.WaitOne(30000) } catch [Threading.AbandonedMutexException] { $owned = $true }
        if (-not $owned) { throw 'Another VDD operation is running.' }
        try { & $Action } finally { $lock.ReleaseMutex() }
    } finally { $lock.Dispose() }
}
