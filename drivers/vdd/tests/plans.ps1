#requires -Version 5.1
# Offline, read-only acceptance against the two official 25.7.23 ZIP files.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$X64Zip, [Parameter(Mandatory)][string]$Arm64Zip)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'vdd-common.ps1')
Initialize-VddSetup

function Assert-Rejected([scriptblock]$Action, [string]$Pattern) {
    try { $null = & $Action } catch {
        if ($_.Exception.Message -match $Pattern) { return }
        throw
    }
    throw "Expected rejection: $Pattern"
}

$work = Join-Path ([IO.Path]::GetTempPath()) ('vdd-plan-test-' + [Guid]::NewGuid().ToString('N'))
try {
    foreach ($arch in 'X64','Arm64') {
        $dir = Join-Path $work $arch
        $null = [IO.Directory]::CreateDirectory($dir)
        $zip = if ($arch -eq 'X64') { $X64Zip } else { $Arm64Zip }
        Get-VddDriverArchive $dir (Get-VddRelease $arch) $zip
    }
    $isArm = (Get-VddRelease).Architecture -eq 'Arm64'
    $local = if ($isArm) { $Arm64Zip } else { $X64Zip }
    $foreign = if ($isArm) { $X64Zip } else { $Arm64Zip }
    $install = Join-Path $root 'install-vdd.ps1'
    $null = & $install -PackagePath $local -PlanOnly
    $null = & $install -PackagePath $local -WhatIf
    Assert-Rejected { & $install -PackagePath $foreign -PlanOnly } 'SHA-256 mismatch'
    $bad = Join-Path $work 'invalid.zip'
    [IO.File]::WriteAllText($bad,'invalid ZIP fixture')
    Assert-Rejected { & $install -PackagePath $bad -PlanOnly } 'SHA-256 mismatch'
    Assert-Rejected { Get-VddRelease X86 } 'Unsupported Windows architecture'
    $release = Get-VddRelease Arm64
    $badCat = Join-Path $work 'Arm64\mttvdd.cat'
    [IO.File]::WriteAllText($badCat,'unsigned catalog fixture')
    $release.Files['mttvdd.cat'] = (Get-FileHash -LiteralPath $badCat).Hash
    Assert-Rejected { Assert-VddDriverFiles (Split-Path $badCat) $release } 'Signature check failed'
    Assert-Rejected { & (Join-Path $root 'uninstall-vdd.ps1') -PlanOnly -InstanceId '*' } 'not uniquely bound'

    $pkg = [pscustomobject]@{Published='oem101.inf'}
    $a = [pscustomobject]@{InstanceId='ROOT\MTTVDD\0010'; Published=$pkg.Published}
    $b = [pscustomobject]@{InstanceId='ROOT\MTTVDD\0011'; Published=$pkg.Published}
    $other = [pscustomobject]@{InstanceId='ROOT\MTTVDD\0012'; Published='oem201.inf'}
    $one = Get-VddRemovalPlan @($pkg) @($a) ''
    $unused = Get-VddRemovalPlan @($pkg) @() ''
    $shared = Get-VddRemovalPlan @($pkg) @($a,$b) $b.InstanceId
    if ($one.Devices.Count -ne 1 -or !$one.DeletePackage -or $unused.Devices.Count -or !$unused.DeletePackage) { throw 'Incorrect final package selection.' }
    if ($shared.Devices.Count -ne 1 -or $shared.Devices[0].InstanceId -ne $b.InstanceId -or $shared.DeletePackage) { throw 'Incorrect shared package selection.' }
    Assert-Rejected { Get-VddRemovalPlan @($pkg) @($a,$b) '' } 'Select exactly one'
    Assert-Rejected { Get-VddRemovalPlan @($pkg) @($other) '' } 'bound to another'
    Assert-Rejected { Get-VddRemovalPlan @($pkg) @($other) $other.InstanceId } 'not uniquely bound'
    'PASS: both archives, native install plans, integrity/signature rejection and exact removal selection.'
} finally {
    if ([IO.Directory]::Exists($work)) { [IO.Directory]::Delete($work,$true) }
}
