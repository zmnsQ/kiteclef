# Invoked only by the local --install-driver action. Never accept a URL or command from a peer.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$url = 'https://github.com/nefarius/ViGEmBus/releases/download/v1.22.0/ViGEmBus_1.22.0_x64_x86_arm64.exe'
$expected = '89220A7865076B342892F98865F3499FB7C4CFD673159E89D352C360FD014C6A'
$mutex = New-Object Threading.Mutex($false, 'Local\Kiteclef.ViGEmBus.Install')
$locked = $false
$folder = $null
$file = $null
$stream = $null
$sha = $null
$result = 1
try {
    try { $locked = $mutex.WaitOne(0) }
    catch [Threading.AbandonedMutexException] { $locked = $true }
    if (!$locked) { throw 'Another install is active' }
    $folder = New-Item -ItemType Directory -Path ([IO.Path]::Combine([IO.Path]::GetTempPath(), [guid]::NewGuid().ToString('N')))
    $file = Join-Path $folder.FullName 'ViGEmBus.exe'
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    Invoke-WebRequest -UseBasicParsing -TimeoutSec 120 -Uri $url -OutFile $file
    # Retain the read-only sharing handle through verification and installer exit.
    $stream = [IO.File]::Open($file, 'Open', 'Read', 'Read')
    $sha = [Security.Cryptography.SHA256]::Create()
    $actual = [BitConverter]::ToString($sha.ComputeHash($stream)).Replace('-', '')
    if ($actual -ne $expected) { throw 'Package integrity check failed' }
    $signature = Get-AuthenticodeSignature -LiteralPath $file
    if ($signature.Status -ne 'Valid' -or
        $signature.SignerCertificate.GetNameInfo('SimpleName', $false) -ne 'Nefarius Software Solutions e.U.') {
        throw 'Package publisher verification failed'
    }
    $installer = Start-Process -FilePath $file -Verb RunAs -ArgumentList '/exenoui','/qn','/norestart' -Wait -PassThru
    try {
        $result = switch ($installer.ExitCode) {
            0 { 0 }
            1641 { 3010 }
            3010 { 3010 }
            1223 { 1223 }
            1602 { 1223 }
            default { 1 }
        }
    } finally { $installer.Dispose() }
} catch {
    $exception = $_.Exception
    while ($null -ne $exception) {
        if ($exception -is [ComponentModel.Win32Exception] -and $exception.NativeErrorCode -eq 1223) {
            $result = 1223
            break
        }
        $exception = $exception.InnerException
    }
} finally {
    if ($sha) { $sha.Dispose() }
    if ($stream) { $stream.Dispose() }
    if ($file) { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }
    if ($folder) { [IO.Directory]::Delete($folder.FullName, $false) }
    if ($locked) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
exit $result
