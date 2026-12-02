[CmdletBinding()]
param([Parameter(Mandatory)][ValidateSet('x64','arm64')][string]$Arch)
$ErrorActionPreference = 'Stop'
$Arch = $Arch.ToLowerInvariant()
$client = (Resolve-Path (Join-Path $PSScriptRoot '../../apps/client')).Path
function Invoke-Build([string]$File, [string[]]$Arguments) {
    & $File @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$File exited with $LASTEXITCODE" }
}
Push-Location $client
try {
    Invoke-Build flutter @('pub','get','--enforce-lockfile')
    $sdk = (Get-Item (Get-Command flutter.bat -CommandType Application | Select-Object -First 1).Source).Directory.Parent.FullName
    $dart = Join-Path $sdk 'bin/cache/dart-sdk/bin/dart.exe'
    $dartVersion = (& $dart --version | Out-String)
    if ($LASTEXITCODE -ne 0 -or $dartVersion -notmatch 'windows_(arm64|x64)') { throw "Unknown Flutter SDK architecture: $dartVersion" }
    $hostArch = $Matches[1]
    if ($hostArch -eq $Arch) {
        Invoke-Build flutter @('build','windows','--release','--no-pub')
        return
    }

    # 3.50.1 selects build windows' target from Dart's host architecture. Let Flutter
    # generate the project/plugin configuration, then run its CMake/assemble path for the target.
    $info = Get-Content (Join-Path $sdk 'bin/cache/flutter.version.json') -Raw | ConvertFrom-Json
    if ($info.frameworkVersion -ne '3.50.1') { throw "Cross-build validated for Flutter 3.50.1; found $($info.frameworkVersion)." }
    Invoke-Build flutter @('build','windows','--release','--no-pub','--config-only')
    # The pinned SDK can populate both architecture trees without changing the
    # host Dart SDK. Its ARM64 Release archive includes an x64-hosted gen_snapshot.
    Invoke-Build flutter @('precache','--windows',"--host-arch=$Arch")
    $engine = Join-Path $sdk 'bin/cache/artifacts/engine'
    foreach ($artifact in "windows-$Arch/cpp_client_wrapper","windows-$Arch/icudtl.dat",
                         "windows-$Arch-release/flutter_windows.dll","windows-$Arch-release/gen_snapshot.exe") {
        if (!(Test-Path -LiteralPath (Join-Path $engine $artifact))) {
            throw "Missing Flutter artifact $artifact after precache. Repair the SDK with flutter precache --windows --host-arch=$Arch --force."
        }
    }
    $cache = Get-Content "build/windows/$hostArch/CMakeCache.txt"
    $generator = ($cache -match '^CMAKE_GENERATOR:INTERNAL=') -replace '^CMAKE_GENERATOR:INTERNAL=',''
    $cmake = ($cache -match '^CMAKE_COMMAND:INTERNAL=') -replace '^CMAKE_COMMAND:INTERNAL=',''
    if (!$generator -or !$cmake) { throw 'Flutter CMake configuration missing generator or executable' }
    $build = "build/windows/$Arch"
    $platform = if ($Arch -eq 'arm64') { 'ARM64' } else { 'x64' }
    Invoke-Build $cmake @('-S','windows','-B',$build,'-G',$generator,'-A',$platform,"-DFLUTTER_TARGET_PLATFORM=windows-$Arch")
    Invoke-Build $cmake @('--build',$build,'--config','Release','--target','INSTALL')
} finally { Pop-Location }
