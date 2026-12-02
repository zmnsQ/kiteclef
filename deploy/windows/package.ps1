[CmdletBinding()]
param(
    [ValidateSet('Portable','Inno','MSIX','All')][string[]]$Format = @('Portable'),
    [ValidateSet('x64','arm64','All')][string]$Arch = 'x64',
    [ValidatePattern('^\d+\.\d+\.\d+\.\d+$')][string]$Version = '0.1.0.0',
    [string]$Publisher = 'CN=Kiteclef',
    [string]$SigningThumbprint,
    [string]$TimestampUrl,
    [string]$BundleDir,
    [string]$VCRedistDir,
    [string]$FFmpeg,
    [string]$WindowsSdkBinDir,
    [string]$OutputDir = (Join-Path $PSScriptRoot 'build')
)
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
$client = Join-Path $repo 'apps/client'
if (([version]$Version) -eq [version]'0.0.0.0') { throw 'Choose a nonzero package version' }
foreach ($component in $Version.Split('.')) {
    if ([int]$component -gt 65535) { throw 'Each version component must fit in 16 bits' }
}
$machine = @{x64 = 0x8664; arm64 = 0xAA64}
$runArchitecture = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString().ToLowerInvariant()
$architectures = if ($Arch -eq 'All') { 'x64','arm64' } else { $Arch.ToLowerInvariant() }
$extensions = @(switch ($Format) { 'Portable' {'zip'} 'Inno' {'exe'} 'MSIX' {'msix'} 'All' {'zip'; 'exe'; 'msix'} }) | Select-Object -Unique

function Invoke-Tool([string]$File, [string[]]$Arguments) {
    & $File @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$File exited with $LASTEXITCODE" }
}
function Assert-PeMachine([string]$File, [string]$Architecture) {
    $reader = [IO.BinaryReader]::new([IO.File]::OpenRead($File))
    try {
        if ($reader.BaseStream.Length -lt 64 -or $reader.ReadUInt16() -ne 0x5A4D) { throw "Missing MZ header: $File" }
        $reader.BaseStream.Position = 0x3C
        $offset = $reader.ReadUInt32()
        if ($offset -lt 64 -or $offset -gt $reader.BaseStream.Length - 6) { throw "Invalid PE offset: $File" }
        $reader.BaseStream.Position = $offset
        if ($reader.ReadUInt32() -ne 0x4550) { throw "Missing PE signature: $File" }
        $actual = $reader.ReadUInt16()
        if ($actual -ne $machine[$Architecture]) {
            throw ('Wrong PE Machine for {0}: expected 0x{1:X4}, got 0x{2:X4}: {3}' -f $Architecture,$machine[$Architecture],$actual,$File)
        }
    } finally { $reader.Dispose() }
}
function Assert-BundleImages([string]$Directory, [string]$Architecture) {
    Get-ChildItem -LiteralPath $Directory -Recurse -File -Force | Where-Object { $_.Extension -in '.dll','.exe' } |
        ForEach-Object { Assert-PeMachine $_.FullName $Architecture }
}
function Assert-Aot([string]$File, [string]$Architecture) {
    # Flutter Windows Release stores the Dart AOT snapshot as a 64-bit little-endian ELF.
    $reader = [IO.BinaryReader]::new([IO.File]::OpenRead($File))
    try {
        if ($reader.BaseStream.Length -lt 64 -or $reader.ReadUInt32() -ne 0x464C457F -or
            $reader.ReadByte() -ne 2 -or $reader.ReadByte() -ne 1) { throw "Invalid Flutter Release AOT ELF: $File" }
        $reader.BaseStream.Position = 18
        $elfMachine = @{x64=62; arm64=183}
        if ($reader.ReadUInt16() -ne $elfMachine[$Architecture]) { throw "Wrong AOT ELF architecture; expected $Architecture in $File" }
    } finally { $reader.Dispose() }
}
function Get-ArchInput([string]$Path, [string]$Architecture, [string]$AllSuffix) {
    if (!$Path) { return }
    if ($Arch -eq 'All') { $Path = Join-Path (Join-Path $Path $Architecture) $AllSuffix }
    return (Resolve-Path -LiteralPath $Path).Path
}
function Find-Inno {
    $cmd = Get-Command ISCC.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    foreach ($root in "${env:ProgramFiles(x86)}\Inno Setup 6", "$env:LOCALAPPDATA\Programs\Inno Setup 6") {
        $tool = Join-Path $root 'ISCC.exe'
        if (Test-Path -LiteralPath $tool -PathType Leaf) { return $tool }
    }
    throw 'Install Inno Setup 6.3+ or add ISCC.exe to PATH.'
}
function Get-SdkTool([string]$Name, [string]$Architecture) {
    # x64 hosts cannot execute ARM64 SDK utilities. MakeAppx and SignTool support cross-packaging.
    $toolArch = if ($runArchitecture -eq 'arm64') { $Architecture } else { $runArchitecture }
    $bins = if ($WindowsSdkBinDir) { (Resolve-Path -LiteralPath $WindowsSdkBinDir).Path } else {
        Get-ChildItem -Path "${env:ProgramFiles(x86)}\Windows Kits\10\bin" -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match '^\d+(\.\d+){3}$' } | Sort-Object { [version]$_.Name } -Descending |
            Select-Object -ExpandProperty FullName
    }
    $paths = @($bins | Where-Object { $_ } | ForEach-Object { Join-Path $_ "$toolArch/$Name" })
    if (!$WindowsSdkBinDir) {
        $paths += @(Get-Command $Name -CommandType Application -All -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Source)
    }
    foreach ($path in $paths) {
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            Assert-PeMachine $path $toolArch
            Write-Host "SDK $toolArch -> $Architecture : $path"
            return $path
        }
    }
    throw "Missing $toolArch $Name; install the Windows SDK or pass -WindowsSdkBinDir (version directory containing x64/arm64)."
}
function Find-Crt([string]$Architecture) {
    $vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
    if (!(Test-Path -LiteralPath $vswhere)) { throw "Missing $Architecture CRT. Pass -VCRedistDir." }
    $roots = & $vswhere -products '*' -property installationPath
    $candidates = foreach ($root in $roots) {
        Get-ChildItem -Path (Join-Path $root "VC/Redist/MSVC/*/$Architecture/Microsoft.VC*.CRT") -Directory -ErrorAction SilentlyContinue
    }
    $crt = $candidates | Sort-Object { [version]$_.Parent.Parent.Name } -Descending | Select-Object -First 1
    if (!$crt) { throw "Missing $Architecture VC redistributables. Pass -VCRedistDir." }
    return $crt.FullName
}

$null = New-Item -ItemType Directory -Force -Path $OutputDir
$OutputDir = (Resolve-Path -LiteralPath $OutputDir).Path
$names = foreach ($target in $architectures) { foreach ($ext in $extensions) { "Kiteclef-$Version-$target.$ext" } }
foreach ($name in $names) {
    if (Test-Path -LiteralPath (Join-Path $OutputDir $name)) { throw "Output already exists: $name" }
}
# Stage on the output volume so each finished file can be published by a no-overwrite rename.
$scratch = Join-Path $OutputDir ('.kiteclef-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $scratch
$published = @()
try {
    foreach ($target in $architectures) {
        $bundle = Get-ArchInput $BundleDir $target '.'
        if (!$bundle) {
            & (Join-Path $PSScriptRoot 'build-release.ps1') -Arch $target
            $bundle = Join-Path $client "build/windows/$target/runner/Release"
        }
        foreach ($name in 'remote_desktop.exe','rd-host.exe','rd-viewer.exe','rd-platform.exe','rd-gamepad-win.exe',
                         'rd-seamless-window.exe','flutter_windows.dll','data/icudtl.dat','data/app.so') {
            $file = Join-Path $bundle $name
            if (!(Test-Path -LiteralPath $file -PathType Leaf) -or !(Get-Item -LiteralPath $file).Length) { throw "Incomplete $target bundle: $file" }
        }
        $assetsDir = Join-Path $bundle 'data/flutter_assets'
        if (!(Test-Path -LiteralPath $assetsDir -PathType Container) -or
            !(Get-ChildItem -LiteralPath $assetsDir -Recurse -File -Force | Select-Object -First 1)) { throw "Missing Flutter assets: $assetsDir" }
        Assert-BundleImages $bundle $target
        Assert-Aot (Join-Path $bundle 'data/app.so') $target
        $stage = Join-Path $scratch $target
        $null = New-Item -ItemType Directory -Path $stage
        Get-ChildItem -LiteralPath $bundle -Force | Copy-Item -Destination $stage -Recurse
        $requiredCrt = @('msvcp140.dll','vcruntime140.dll')
        if ($target -eq 'x64') { $requiredCrt += 'vcruntime140_1.dll' }
        $crt = Get-ArchInput $VCRedistDir $target '.'
        if (!$crt -and ($requiredCrt | Where-Object { !(Test-Path -LiteralPath (Join-Path $stage $_) -PathType Leaf) })) { $crt = Find-Crt $target }
        if ($crt) {
            # Microsoft's ARM64 redist also ships an AMD64 vcruntime140_1.dll for
            # x64 emulation. Native ARM64 uses vcruntime140.dll for these handlers.
            Get-ChildItem -LiteralPath $crt -Filter '*.dll' -File |
                Where-Object { $target -ne 'arm64' -or $_.Name -ne 'vcruntime140_1.dll' } |
                Copy-Item -Destination $stage -Force
        }
        foreach ($dll in $requiredCrt) {
            if (!(Test-Path -LiteralPath (Join-Path $stage $dll) -PathType Leaf)) { throw "Missing app-local $target CRT: $dll" }
        }
        $encoder = Get-ArchInput $FFmpeg $target 'ffmpeg.exe'
        if ($encoder) { Copy-Item -LiteralPath $encoder -Destination (Join-Path $stage 'ffmpeg.exe') -Force }
        Assert-BundleImages $stage $target
        Copy-Item -LiteralPath (Join-Path $repo 'LICENSE') -Destination $stage
        Copy-Item -LiteralPath (Join-Path $repo 'assets/brand/exports/windows/kiteclef.ico') -Destination (Join-Path $stage 'Kiteclef.ico') -Force
        $vddStage = Join-Path $stage 'drivers/vdd'
        $null = New-Item -ItemType Directory -Force -Path $vddStage
        foreach ($vddFile in 'install-vdd.ps1','uninstall-vdd.ps1','vdd-common.ps1','MttVddSetup.cs','README.md') {
            $vddSrc = Join-Path (Join-Path $repo 'drivers/vdd') $vddFile
            if (!(Test-Path -LiteralPath $vddSrc -PathType Leaf)) { throw "Missing Windows VDD helper: $vddSrc" }
            Copy-Item -LiteralPath $vddSrc -Destination $vddStage -Force
        }
        $stem = "Kiteclef-$Version-$target"
        if ($extensions -contains 'zip') {
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            [IO.Compression.ZipFile]::CreateFromDirectory($stage,(Join-Path $scratch "$stem.zip"))
        }
        if ($extensions -contains 'exe') {
            Invoke-Tool (Find-Inno) @("/DArch=$target","/DSourceDir=$stage","/DProductVersion=$Version","/O$scratch","/F$stem",(Join-Path $PSScriptRoot 'installer.iss'))
        }
        if ($extensions -contains 'msix') {
            $manifest = [System.Xml.XmlDocument]::new()
            $manifest.Load((Join-Path $PSScriptRoot 'AppxManifest.xml'))
            $identity = $manifest.Package.Identity
            $identity.SetAttribute('ProcessorArchitecture',$target)
            $identity.SetAttribute('Version',$Version)
            $identity.SetAttribute('Publisher',$Publisher)
            $manifest.Save((Join-Path $stage 'AppxManifest.xml'))
            Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Assets') -Destination $stage -Recurse
            $msix = Join-Path $scratch "$stem.msix"
            Invoke-Tool (Get-SdkTool 'makeappx.exe' $target) @('pack','/d',$stage,'/p',$msix)
            if ($SigningThumbprint) {
                $sign = Get-SdkTool 'signtool.exe' $target
                $sigArgs = @('sign','/fd','SHA256','/sha1',$SigningThumbprint)
                if ($TimestampUrl) { $sigArgs += @('/tr',$TimestampUrl,'/td','SHA256') }
                Invoke-Tool $sign ($sigArgs + $msix)
                Invoke-Tool $sign @('verify','/pa',$msix)
            }
        }
    }
    foreach ($name in $names) {
        $file = Join-Path $OutputDir $name
        [IO.File]::Move((Join-Path $scratch $name),$file)
        $published += $file
    }
    $published | ForEach-Object { Get-FileHash -LiteralPath $_ -Algorithm SHA256 }
} catch {
    foreach ($file in $published) { Remove-Item -LiteralPath $file -Force }
    throw
} finally { Remove-Item -LiteralPath $scratch -Recurse -Force }
