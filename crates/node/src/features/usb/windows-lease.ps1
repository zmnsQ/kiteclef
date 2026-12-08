# Runs locally. The named pipe carries only readiness and lease lifetime.
# $request is a base64-encoded JSON value supplied by the local node.
$ErrorActionPreference = 'Stop'
$env:PSModulePath = Join-Path $PSHOME 'Modules'
$r = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($request)) | ConvertFrom-Json
if ($r.pipe -notmatch '^kiteclef-usb-[a-f0-9-]{36}$' -or $r.bus -notmatch '^[1-9][0-9]*-[1-9][0-9]*$' -or !$r.instance) { exit 2 }
function State {
    $json = & $tool state
    if ($LASTEXITCODE -ne 0) { throw 'USB_EXPORT_STATE_FAILED' }
    ($json -join "`n" | ConvertFrom-Json).Devices
}
function Selected {
    $rows = @(State | Where-Object BusId -eq $r.bus)
    if ($rows.Count -ne 1 -or $rows[0].InstanceId -ne $r.instance) { throw 'USB_DEVICE_CHANGED' }
    $rows[0]
}
$pipe = [IO.Pipes.NamedPipeClientStream]::new('.', $r.pipe, 'InOut', 'None', 'Identification')
$created = $null
$held = $false
$mutex = $null
try {
    $pipe.Connect(4000)
    $output = [IO.StreamWriter]::new($pipe,[Text.UTF8Encoding]::new($false))
    $output.AutoFlush = $true
    $output.WriteLine($r.nonce)
    if ($pipe.ReadByte() -ne 1) { throw 'USB_CANCELLED' }
    $mutex = [Threading.Mutex]::new($false, ('Global\Kiteclef-USB-Export-' + $r.bus))
    try { $held = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $held = $true }
    if (!$held) { throw 'USB_DEVICE_BUSY' }
    & $verifyExport
    $device = Selected
    if ($device.ClientIPAddress) { throw 'USB_DEVICE_BUSY' }
    if (!$device.PersistedGuid) {
        # An earlier bound state may have changed while the user selected the device.
        if (!$r.bind) { throw 'USB_DEVICE_CHANGED' }
        $bindOutput = & {
            $ErrorActionPreference = 'Continue'
            $lines = & $tool bind --busid $r.bus 2>&1
            if ($LASTEXITCODE -ne 0) { throw 'USB_BIND_FAILED' }
            $lines
        }
        $device = Selected
        if (!$device.PersistedGuid) { throw 'USB_BIND_NOT_CONFIRMED' }
        if (($bindOutput -join ' ') -notmatch 'already shared') {
            $created = [guid]::Parse($device.PersistedGuid)
        }
    }
    $output.WriteLine('READY')
    # Explicit release sends a byte; process exit or window closure also closes the pipe.
    [void]$pipe.ReadByte()
} catch {
    if ($output) { try { $output.WriteLine(('ERROR ' + $_.Exception.Message)) } catch {} }
} finally {
    $result = 'RELEASED'
    if ($created) {
        try {
            # Never unbind by a reused bus number. Also works after physical unplug.
            $ours = @(State | Where-Object { $_.PersistedGuid -eq $created.ToString() -and $_.InstanceId -eq $r.instance })
            if ($ours.Count -eq 1) {
                & $tool unbind --guid $created.ToString() | Out-Null
                if ($LASTEXITCODE -ne 0) { throw 'USB_UNBIND_FAILED' }
            }
            if (@(State | Where-Object PersistedGuid -eq $created.ToString()).Count) { throw 'USB_UNBIND_NOT_CONFIRMED' }
        } catch { $result = 'ERROR ' + $_.Exception.Message }
    }
    if ($held) { $mutex.ReleaseMutex() }
    if ($mutex) { $mutex.Dispose() }
    if ($output) { try { $output.WriteLine($result) } catch {} }
    $pipe.Dispose()
}
