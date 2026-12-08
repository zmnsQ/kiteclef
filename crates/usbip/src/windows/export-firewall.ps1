# Run once as Administrator with -Configure before installing usbipd-win.
# Without parameters this only verifies the effective policy.
param([switch]$Configure)
$ErrorActionPreference = 'Stop'
$name = 'Kiteclef-USBIP-LoopbackOnly-v1'
$program = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'usbipd-win\usbipd.exe'
$remote = @('0.0.0.0-126.255.255.255', '128.0.0.0-255.255.255.255', '::2-ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff')

if ($Configure -and !(Get-NetFirewallRule -PolicyStore PersistentStore -Name $name -ErrorAction SilentlyContinue)) {
    New-NetFirewallRule -PolicyStore PersistentStore -Name $name -DisplayName 'Kiteclef USB/IP - block remote clients' -Program $program -Profile Any -Direction Inbound -Action Block -Protocol TCP -LocalPort 3240 -RemoteAddress $remote | Out-Null
}
$profiles = @(Get-NetFirewallProfile -PolicyStore ActiveStore)
if ($profiles.Count -ne 3 -or @($profiles | Where-Object Enabled -ne True).Count) { throw 'USB_EXPORT_FIREWALL_PROFILE_DISABLED' }
if (@($profiles | Where-Object AllowLocalFirewallRules -eq 'False').Count) { throw 'USB_EXPORT_FIREWALL_LOCAL_POLICY_DISABLED' }
$rule = Get-NetFirewallRule -PolicyStore ActiveStore -Name $name
$port = $rule | Get-NetFirewallPortFilter
$addr = $rule | Get-NetFirewallAddressFilter
$app = $rule | Get-NetFirewallApplicationFilter
$svc = $rule | Get-NetFirewallServiceFilter
$iface = $rule | Get-NetFirewallInterfaceFilter
$kind = $rule | Get-NetFirewallInterfaceTypeFilter
if ($rule.PrimaryStatus -ne 'OK' -or $rule.Enabled -ne 'True' -or $rule.Action -ne 'Block' -or $rule.Direction -ne 'Inbound' -or $rule.Profile -ne 'Any' -or
    $port.Protocol -ne 'TCP' -or ($port.LocalPort -join ',') -ne '3240' -or ($port.RemotePort -join ',') -ne 'Any' -or
    ($addr.LocalAddress -join ',') -ne 'Any' -or (Compare-Object $remote $addr.RemoteAddress) -or
    [Environment]::ExpandEnvironmentVariables($app.Program) -ne $program -or $svc.Service -ne 'Any' -or
    ($iface.InterfaceAlias -join ',') -ne 'Any' -or ($kind.InterfaceType -join ',') -ne 'Any') { throw 'USB_EXPORT_FIREWALL_RULE_MISMATCH' }
