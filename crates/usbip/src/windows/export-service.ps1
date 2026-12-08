$ErrorActionPreference = 'Stop'
$service = Get-CimInstance Win32_Service -Filter "Name='usbipd'"
if (!$service -or $service.State -ne 'Running') { throw 'USB_EXPORT_SERVICE_STOPPED' }
$listeners = @(Get-NetTCPConnection -State Listen -LocalPort 3240 -ErrorAction SilentlyContinue)
if (!$listeners.Count -or @($listeners | Where-Object OwningProcess -ne $service.ProcessId).Count) { throw 'USB_EXPORT_LISTENER_MISMATCH' }
$expected = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'usbipd-win\usbipd.exe'
if ($service.PathName -notmatch ('^"'+[regex]::Escape($expected)+'"\s+server(?:\s|$)')) { throw 'USB_EXPORT_SERVICE_PATH_MISMATCH' }
