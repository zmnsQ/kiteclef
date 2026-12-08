# Run with Windows PowerShell. Exercises the production guardian and its named pipe
# against a synthetic usbipd state file. No installed drivers or hardware are used.
param([string]$GuardianPath = (Join-Path $PSScriptRoot '..\src\features\usb\windows-lease.ps1'))
$ErrorActionPreference = 'Stop'
$guardian = Get-Content -Raw $GuardianPath
$root = New-Item -ItemType Directory (Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString()))
function Check($condition, $message) { if (!$condition) { throw $message } }
try {
    foreach ($mode in 'new','existing','busy','changed','disconnected','replaced') {
        $path = Join-Path $root.FullName ($mode+'.json')
        $old = '1f47789c-4000-412b-beeb-fdb067a0c018'
        $new = '95bbefdd-e3d7-4bc3-9744-4676859f85d9'
        $row = @{ BusId='249-249'; InstanceId='USB\TEST_ONLY'; PersistedGuid=$null; ClientIPAddress=$null }
        if ($mode -eq 'existing') { $row.PersistedGuid=$old }
        if ($mode -eq 'busy') { $row.ClientIPAddress='127.0.0.1' }
        if ($mode -eq 'changed') { $row.InstanceId='OTHER' }
        @{Devices=@($row)} | ConvertTo-Json -Depth 3 | Set-Content $path
        $name='kiteclef-usb-'+[guid]::NewGuid()
        $nonce=[guid]::NewGuid().ToString()
        $json=@{bus=$row.BusId;instance='USB\TEST_ONLY';bind=$true;pipe=$name;nonce=$nonce}|ConvertTo-Json
        $request=[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json))
        $server=[IO.Pipes.NamedPipeServerStream]::new($name,'InOut',1,'Byte','Asynchronous')
        $job=Start-Job -ArgumentList $guardian,$request,$path,$new -ScriptBlock {
            param($source,$request,$path,$new)
            $verifyExport={}
            $tool={
                param($op,$flag,$value)
                $global:LASTEXITCODE=0
                $state=Get-Content -Raw $path | ConvertFrom-Json
                switch ($op) {
                    state { $state | ConvertTo-Json -Depth 3 }
                    bind {
                        if ($flag -ne '--busid' -or $value -ne $state.Devices[0].BusId) { throw 'wrong bind' }
                        $state.Devices[0].PersistedGuid=$new
                        $state | ConvertTo-Json -Depth 3 | Set-Content $path
                    }
                    unbind {
                        if ($flag -ne '--guid' -or $value -ne $state.Devices[0].PersistedGuid) { throw 'wrong unbind' }
                        $state.Devices[0].PersistedGuid=$null
                        $state | ConvertTo-Json -Depth 3 | Set-Content $path
                    }
                }
            }
            & ([scriptblock]::Create($source))
        }
        try {
            $connect=$server.WaitForConnectionAsync()
            Check ($connect.Wait(15000)) "connect timed out: $mode"
            $reader=[IO.StreamReader]::new($server)
            function ReadReply {
                $task=$reader.ReadLineAsync()
                Check ($task.Wait(10000)) "reply timed out: $mode"
                $task.Result
            }
            Check ((ReadReply) -eq $nonce) 'invalid guardian identity'
            $server.WriteByte(1)
            $reply=ReadReply
            if ($mode -in 'busy','changed') {
                $reason=if($mode -eq 'busy'){'USB_DEVICE_BUSY'}else{'USB_DEVICE_CHANGED'}
                Check ($reply -eq "ERROR $reason") "$mode unexpected reply $reply"
                $server.Dispose()
            } else {
                Check ($reply -eq 'READY') "$mode not ready: $reply"
                $middle=Get-Content -Raw $path | ConvertFrom-Json
                Check ($middle.Devices[0].PersistedGuid -eq $(if($mode -eq 'existing'){$old}else{$new})) "wrong binding: $mode"
                if ($mode -eq 'replaced') {
                    $middle.Devices[0].PersistedGuid=$old
                    $middle | ConvertTo-Json -Depth 3 | Set-Content $path
                }
                if ($mode -eq 'disconnected') { $server.Dispose() } else {
                    $server.WriteByte(0)
                    Check ((ReadReply) -eq 'RELEASED') "release failed: $mode"
                }
            }
            Check ($null -ne (Wait-Job $job -Timeout 10)) "guardian stuck: $mode"
            Receive-Job $job -ErrorAction Stop
            $after=(Get-Content -Raw $path | ConvertFrom-Json).Devices[0]
            if ($mode -in 'existing','replaced') { Check ($after.PersistedGuid -eq $old) "foreign binding removed" }
            else { Check (!$after.PersistedGuid) "temporary binding retained: $mode" }
            "PASS $mode"
        } finally { $server.Dispose(); Remove-Job $job -Force }
    }
} finally { Remove-Item $root.FullName -Recurse -Force }
