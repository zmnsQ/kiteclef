#requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param([string]$InstanceId, [switch]$PlanOnly)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'vdd-common.ps1')
Initialize-VddSetup
$release = Get-VddRelease
$caller = $PSCmdlet
$apply = -not ($PlanOnly -or $WhatIfPreference)
if ($apply) { Assert-VddAdministrator }
Invoke-VddLocked {
    $packages = @(Get-VddPackages $release)
    $plan = Get-VddRemovalPlan $packages @(Get-VddDevices) $InstanceId
    $remove = $plan.Devices
    $deletePackage = $plan.DeletePackage
    [pscustomobject]@{ Release='25.7.23'; Architecture=$release.Architecture; RemoveInstance=($remove.InstanceId -join ',')
        DeletePublishedInf=if ($deletePackage) { $packages[0].Published } else { $null }; PreserveSettings=$true }
    if (-not $apply) { return }
    foreach ($device in $remove) {
        if (-not $caller.ShouldProcess($device.InstanceId,'Remove pinned MttVDD device')) { return }
        $current = @(Get-VddDevices | Where-Object { $_.InstanceId -eq $device.InstanceId -and $_.Published -eq $device.Published })
        if ($current.Count -ne 1) { throw 'Selected device binding changed before removal.' }
        Invoke-VddPnP @('/remove-device',$device.InstanceId)
    }
    # Without /uninstall or /force, Windows refuses to delete a package still in use.
    if ($deletePackage -and $caller.ShouldProcess($packages[0].Published,'Delete verified MttVDD package')) {
        $verified = @(Get-VddPackages $release)
        if ($verified.Count -ne 1 -or $verified[0].Published -ne $packages[0].Published) { throw 'Published INF changed before deletion.' }
        Invoke-VddPnP @('/delete-driver',$verified[0].Published)
    }
}
