#requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param([string]$PackagePath, [switch]$PlanOnly)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'vdd-common.ps1')
Initialize-VddSetup
$release = Get-VddRelease
$caller = $PSCmdlet
$apply = -not ($PlanOnly -or $WhatIfPreference)
if ($apply) { Assert-VddAdministrator }
# A local archive can be in an ordinary user's directory. Work on a private
# copy and only open the ZIP after checking the complete release digest.
$work = Join-Path ([IO.Path]::GetTempPath()) ('kiteclef-vdd-' + [Guid]::NewGuid().ToString('N'))
$null = [IO.Directory]::CreateDirectory($work)
try {
    Get-VddDriverArchive $work $release $PackagePath
    Invoke-VddLocked {
        $packages = @(Get-VddPackages $release)
        $devices = @(Get-VddDevices)
        if ($packages.Count -gt 1 -or $devices.Count -gt 1) { throw 'Ambiguous MttVDD installation. Inspect the driver store and device instances.' }
        if ($devices.Count -and (!$packages.Count -or $devices[0].Published -ne $packages[0].Published -or -not $devices[0].Present)) {
            throw 'Existing MttVDD instance is absent or bound to a different package. Inspect it before installing.'
        }
        $reg = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\MikeTheTech\VirtualDisplayDriver' -ErrorAction SilentlyContinue
        $configDir = if ($reg.VDDPATH) { $reg.VDDPATH } else { 'C:\VirtualDisplayDriver' }
        $settings = Join-Path $configDir 'vdd_settings.xml'
        $hasSettings = [IO.File]::Exists($settings)
        $action = if ($devices.Count) { 'Already bound to the pinned package' } else { 'Register and bind one Root\MttVDD display' }
        [pscustomobject]@{ Release='25.7.23'; Architecture=$release.Architecture; Action=$action
            ArchiveSHA256=$release.Hash; Settings=$settings; ExistingSettings=$hasSettings; PublishedInf=($packages.Published -join ',') }
        if (-not $apply -or -not $caller.ShouldProcess($settings,$action)) { return }
        if (-not $hasSettings) {
            # Use the default directory for a fresh system. A preconfigured
            # path may have a different owner or be a network/reparse target.
            if ($reg.VDDPATH -or [IO.Directory]::Exists($configDir)) {
                throw "Place the verified vdd_settings.xml in the existing configuration directory first: $configDir"
            }
            # Publish by a same-volume rename; never follow an existing directory
            # that might appear at the default path between the check and copy.
            $staged = Join-Path ([IO.Path]::GetPathRoot($configDir)) ('kiteclef-vdd-' + [Guid]::NewGuid().ToString('N'))
            $null = [IO.Directory]::CreateDirectory($staged)
            try {
                [IO.File]::Copy((Join-Path $work 'vdd_settings.xml'),(Join-Path $staged 'vdd_settings.xml'),$false)
                [IO.Directory]::Move($staged,$configDir)
            } finally {
                if ([IO.Directory]::Exists($staged)) { [IO.Directory]::Delete($staged,$true) }
            }
        }
        if ($devices.Count) {
            if ($devices[0].Status -ne 'OK') { throw "Pinned device $($devices[0].InstanceId) reports $($devices[0].Status). Inspect Device Manager." }
            Write-Output "Pinned device $($devices[0].InstanceId), PnP status OK."
            return
        }
        if (!$packages.Count) {
            # Stage only. SetupAPI below selects a single verified INF and a single devnode.
            Invoke-VddPnP @('/add-driver',(Join-Path $work 'MttVDD.inf'))
            $packages = @(Get-VddPackages $release)
            if ($packages.Count -ne 1) { throw 'The pinned driver package was not uniquely published.' }
        }
        $reboot = $false
        $id = [Kiteclef.Vdd.Setup]::Install($packages[0].StoreInf,[ref]$reboot)
        if ($reboot) { Write-Warning "Restart Windows to finish binding $id to $($packages[0].Published)." }
        else {
            $timer = [Diagnostics.Stopwatch]::StartNew()
            do {
                $bound = @(Get-VddDevices | Where-Object { $_.InstanceId -eq $id -and $_.Published -eq $packages[0].Published -and $_.Status -eq 'OK' })
                if ($bound.Count -eq 1) { break }
                Start-Sleep -Milliseconds 500
            } while ($timer.Elapsed.TotalSeconds -lt 10)
            if ($bound.Count -ne 1) { throw "Could not confirm $id is running $($packages[0].Published). Inspect Device Manager." }
            Write-Output "Installed $id using $($bound[0].Published), PnP status OK."
        }
    }
} finally {
    if ([IO.Directory]::Exists($work)) { [IO.Directory]::Delete($work,$true) }
}
