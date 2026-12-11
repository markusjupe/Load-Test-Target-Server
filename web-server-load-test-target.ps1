#Requires -Version 5.1
<#
web-server-load-test-target.ps1 - high-performance static web server with a Windows Forms window.
Runs on Windows PowerShell 5.1 and on PowerShell 7 (Windows).

  powershell -ExecutionPolicy Bypass -File .\web-server-load-test-target.ps1

The server runs inside this window. Choose the listen address, port and root folder, optionally
"Use HTTPS (TLS)", then press Start. Closing the window stops the server.

HTTPS: without a PFX file a self-signed certificate is created (localhost + this computer's name) and
reused. TLS needs Administrator rights, because the certificate is bound to the port with netsh.
#>
param([switch]$SelfTest)   # test mode: start the server on port 8091 (HTTP) and 8443 (HTTPS, Administrator only), check it, stop, exit

# WinForms needs a single-threaded apartment (STA). PowerShell 7 can start MTA, so restart
# this script in the same host with -STA and run it there; the GUI then runs in that process.
if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    $exe = (Get-Process -Id $PID).Path
    $childArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-File', ('"' + $PSCommandPath + '"'))
    if ($SelfTest) { $childArgs += '-SelfTest' }
    & $exe @childArgs
    return
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$DefaultRoot   = Join-Path $PSScriptRoot 'www'
$CertDir       = Join-Path $PSScriptRoot 'certs'
$LocalBinds    = @('127.0.0.1', 'localhost', '::1', '[::1]')
$SslAppId      = '{5b2e7c1a-3f4d-4a8e-9c61-2d7f0b8e4a13}'   # identifies this app in the HTTP.SYS certificate bindings
$CertFriendly  = 'Web Server - Load Test Target self-signed'
$AppName       = 'Web Server - Load Test Target'
$AppVersion    = '1.0.0'

if (-not ('WebStats' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Diagnostics;
using System.IO;
using System.Threading;
public static class WebStats {
    public static long Requests;
    public static long Errors;
    public static long Bytes;
    public static long Hit()  { return Interlocked.Increment(ref Requests); }
    public static long Fail() { return Interlocked.Increment(ref Errors); }
    public static long AddBytes(long n) { return Interlocked.Add(ref Bytes, n); }
}

// Bandwidth limiter shared by all workers: one global cap in bytes per second (0 = unlimited).
// Every chunk reserves its share of time on one schedule, so the total stays at the cap.
// Bytes are counted per chunk as they are sent, so the throughput graph moves during a slow download.
public static class Limiter {
    static readonly object Gate = new object();
    static readonly Stopwatch Clock = Stopwatch.StartNew();
    static double nextFree;
    static long rate;
    public static void SetRate(double mbPerSec) { Interlocked.Exchange(ref rate, (long)(mbPerSec * 1048576.0)); }
    public static void Take(long n) {
        long r = Interlocked.Read(ref rate);
        if (r <= 0 || n <= 0) return;
        double wait;
        lock (Gate) {
            double now = Clock.Elapsed.TotalSeconds;
            // Allow up to 100 ms of catch-up: Windows often sleeps longer than asked (about 15 ms),
            // and without this the schedule restarts from "now" and the average falls below the cap.
            if (nextFree < now - 0.1) nextFree = now - 0.1;
            wait = nextFree - now;
            nextFree += (double)n / r;
        }
        if (wait > 0) Thread.Sleep(TimeSpan.FromSeconds(wait));
    }
    public static void CopyPaced(Stream src, Stream dst) {
        byte[] buf = new byte[65536];
        int n;
        while ((n = src.Read(buf, 0, buf.Length)) > 0) { Take(n); dst.Write(buf, 0, n); WebStats.AddBytes(n); }
    }
    public static void WritePaced(byte[] data, Stream dst) {
        for (int o = 0; o < data.Length; o += 65536) {
            int n = Math.Min(65536, data.Length - o);
            Take(n);
            dst.Write(data, o, n);
            WebStats.AddBytes(n);
        }
    }
}
'@
}

# ---------- server state ----------
$script:Listener   = $null
$script:Pool       = $null
$script:Jobs       = @()
$script:Cache      = New-Object 'System.Collections.Concurrent.ConcurrentDictionary[string, object]'
$script:LogQueue   = New-Object 'System.Collections.Concurrent.ConcurrentQueue[string]'
$script:StartedUtc = [DateTime]::UtcNow
$script:Bind       = ''
$script:Port       = 0
$script:Tls        = $false
$script:AllowClose = $false

# Request handler: serves /health, /stats and static files; one log line per request.
$Worker = {
    param($listener, $root, $prefix, $cache, $started, $log)
    $utf8  = [Text.Encoding]::UTF8
    $types = @{
        '.html' = 'text/html; charset=utf-8';  '.htm' = 'text/html; charset=utf-8'
        '.css'  = 'text/css; charset=utf-8';   '.js'  = 'application/javascript; charset=utf-8'
        '.json' = 'application/json';          '.txt' = 'text/plain; charset=utf-8'
        '.svg'  = 'image/svg+xml';             '.png' = 'image/png';  '.jpg' = 'image/jpeg'
        '.jpeg' = 'image/jpeg';                '.gif' = 'image/gif';  '.ico' = 'image/x-icon'
        '.woff2'= 'font/woff2';                '.wasm' = 'application/wasm'
    }

    while ($listener.IsListening) {
        try { $ctx = $listener.GetContext() } catch { break }   # listener stopped -> exit worker
        $req = $ctx.Request; $res = $ctx.Response
        $code = 0; $path = ''
        try {
            [void][WebStats]::Hit()
            $path = [Uri]::UnescapeDataString($req.Url.AbsolutePath)
            $code = 200; $type = 'text/plain; charset=utf-8'; $body = $null; $file = $null

            if ($req.HttpMethod -notin 'GET', 'HEAD') {
                $code = 405; $body = $utf8.GetBytes('Method Not Allowed')
            }
            elseif ($path -eq '/health') {
                $type = 'application/json'; $body = $utf8.GetBytes('{"status":"ok"}')
            }
            elseif ($path -eq '/stats') {
                $up = [int]([DateTime]::UtcNow - $started).TotalSeconds
                $type = 'application/json'
                $body = $utf8.GetBytes('{"requests":' + [WebStats]::Requests + ',"errors":' + [WebStats]::Errors + ',"uptime_s":' + $up + '}')
            }
            else {
                $rel = $path.TrimStart('/')
                if (-not $rel -or $path.EndsWith('/')) { $rel += 'index.html' }
                $full = [IO.Path]::GetFullPath([IO.Path]::Combine($root, $rel))
                if (-not $full.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) -or -not [IO.File]::Exists($full)) {
                    $code = 404; $body = $utf8.GetBytes('Not Found')
                }
                else {
                    $t = $types[[IO.Path]::GetExtension($full).ToLowerInvariant()]
                    $type = if ($t) { $t } else { 'application/octet-stream' }
                    $info = [IO.FileInfo]::new($full)
                    if ($info.Length -le 8MB) {
                        $entry = $null
                        if ($cache.TryGetValue($full, [ref]$entry) -and $entry.Stamp -eq $info.LastWriteTimeUtc.Ticks) {
                            $body = $entry.Bytes
                        }
                        else {
                            $body = [IO.File]::ReadAllBytes($full)
                            $cache[$full] = [pscustomobject]@{ Stamp = $info.LastWriteTimeUtc.Ticks; Bytes = $body }
                        }
                    }
                    else { $file = $full }
                }
            }

            $res.StatusCode = $code
            $res.ContentType = $type
            $res.Headers['Cache-Control'] = 'public, max-age=60'
            if ($file) {
                $fs = [IO.File]::OpenRead($file)
                try {
                    $res.ContentLength64 = $fs.Length
                    if ($req.HttpMethod -eq 'GET') { [Limiter]::CopyPaced($fs, $res.OutputStream) }
                } finally { $fs.Dispose() }
            }
            elseif ($body) {
                $res.ContentLength64 = $body.Length
                if ($req.HttpMethod -eq 'GET') { [Limiter]::WritePaced($body, $res.OutputStream) }
            }
        }
        catch {
            [void][WebStats]::Fail()
            try { $res.StatusCode = 500 } catch {}
            $code = 500
        }
        finally {
            try { $res.Close() } catch {}
            $log.Enqueue(('{0}  {1,-4} {2}  {3}' -f (Get-Date -Format 'HH:mm:ss'), $req.HttpMethod, $code, $path))
        }
    }
}

# ---------- server control ----------

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# GET over HTTPS to a self-signed certificate: Windows PowerShell 5.1 and PowerShell 7 handle the check differently.
function Get-HttpsText([string]$Uri) {
    if ($PSVersionTable.PSEdition -eq 'Core') {
        return (Invoke-WebRequest -UseBasicParsing -SkipCertificateCheck -Uri $Uri -TimeoutSec 5).Content
    }
    [System.Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }
    try { return (Invoke-WebRequest -UseBasicParsing -Uri $Uri -TimeoutSec 5).Content }
    finally { [System.Net.ServicePointManager]::ServerCertificateValidationCallback = $null }
}

function Test-Running {
    return ($null -ne $script:Listener) -and $script:Listener.IsListening
}

# Binds the certificate to ip:port in HTTP.SYS (replaces an older binding on that address).
function Set-SslBinding([string]$IpPort, [string]$Thumbprint) {
    & netsh http delete sslcert ipport=$IpPort | Out-Null
    $out = & netsh http add sslcert ipport=$IpPort certhash=$Thumbprint appid=$SslAppId 2>&1
    if ($LASTEXITCODE -ne 0) { throw "netsh could not bind the certificate to $IpPort. $($out -join ' ')" }
}

# Certificate for HTTPS: the PFX file if one is chosen, otherwise the self-signed one (created once, then reused).
function Get-TlsCertificate {
    $pfx = if ($rbPfx.Checked) { $txtPfx.Text.Trim() } else { '' }
    if ($rbPfx.Checked -and $pfx -eq '') { throw 'Choose a PFX file, or select "Self-signed (created automatically)".' }
    if ($pfx -ne '') {
        if (-not (Test-Path -LiteralPath $pfx)) { throw "PFX file not found: $pfx" }
        $secure = ConvertTo-SecureString $txtPfxPass.Text -AsPlainText -Force
        $imported = @(Import-PfxCertificate -FilePath $pfx -CertStoreLocation Cert:\LocalMachine\My -Password $secure)
        $cert = $imported | Where-Object { $_.HasPrivateKey } | Select-Object -First 1
        if (-not $cert) { throw 'The PFX file does not contain a certificate with a private key.' }
        return $cert
    }
    $cert = Get-ChildItem Cert:\LocalMachine\My |
        Where-Object { $_.FriendlyName -eq $CertFriendly -and $_.NotAfter -gt (Get-Date) } | Select-Object -First 1
    if (-not $cert) {
        $cert = New-SelfSignedCertificate -DnsName @('localhost', $env:COMPUTERNAME) -CertStoreLocation Cert:\LocalMachine\My `
            -FriendlyName $CertFriendly -NotAfter (Get-Date).AddYears(3)
        $script:LogQueue.Enqueue('Created a self-signed certificate for localhost and ' + $env:COMPUTERNAME + '.')
    }
    return $cert
}

# Starts the listener and the worker runspaces. Throws with a readable message on failure.
function Start-ServerCore([string]$Bind, [int]$Port, [string]$Root, [bool]$Tls, $Cert, [int]$Workers) {
    $parsed = $null
    if ($Bind -in '*', '+', 'localhost') {
        $listenHost = $Bind
    }
    elseif ([Net.IPAddress]::TryParse($Bind, [ref]$parsed)) {
        $listenHost = if ($parsed.AddressFamily -eq [Net.Sockets.AddressFamily]::InterNetworkV6) { "[$($parsed.IPAddressToString)]" } else { $parsed.IPAddressToString }
    }
    else {
        throw "'$Bind' is not an IP address, 'localhost', '*' or '+'."
    }
    $scheme = if ($Tls) { 'https' } else { 'http' }
    $prefix = "${scheme}://${listenHost}:${Port}/"

    $rootFull = [IO.Path]::GetFullPath($Root).TrimEnd([IO.Path]::DirectorySeparatorChar)
    if (-not (Test-Path -LiteralPath $rootFull)) { New-Item -ItemType Directory -Path $rootFull | Out-Null }
    if (-not (Test-Path -LiteralPath (Join-Path $rootFull 'index.html'))) {
        Set-Content -Path (Join-Path $rootFull 'index.html') -Value '<!doctype html><meta charset="utf-8"><title>Web Server - Load Test Target</title><h1>It works</h1>' -Encoding utf8
    }
    $rootPrefix = $rootFull + [IO.Path]::DirectorySeparatorChar

    if ($Tls) {
        $addr = if ($Bind -in '*', '+') { '0.0.0.0' } elseif ($Bind -eq 'localhost') { '127.0.0.1' } else { $Bind }
        if ($addr.Contains(':')) { $addr = "[$addr]" }
        Set-SslBinding "${addr}:${Port}" $Cert.Thumbprint
    }

    $listener = [System.Net.HttpListener]::new()
    $listener.Prefixes.Add($prefix)
    try { $listener.Start() }
    catch {
        throw "Cannot listen on $prefix : $($_.Exception.Message). Access denied usually means: run this window as Administrator, or reserve the address once (see Info)."
    }

    [WebStats]::Requests = 0
    [WebStats]::Errors = 0
    $workers = [math]::Min(256, [math]::Max(1, $Workers))
    $pool = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspacePool(1, $workers)
    $pool.Open()
    $jobs = @(for ($i = 0; $i -lt $workers; $i++) {
        $ps = [System.Management.Automation.PowerShell]::Create()
        $ps.RunspacePool = $pool
        [void]$ps.AddScript($Worker).AddArgument($listener).AddArgument($rootFull).AddArgument($rootPrefix).AddArgument($script:Cache).AddArgument($script:StartedUtc).AddArgument($script:LogQueue)
        [pscustomobject]@{ PS = $ps; Handle = $ps.BeginInvoke() }
    })

    $script:Listener = $listener
    $script:Pool = $pool
    $script:Jobs = $jobs
    $script:Bind = $Bind
    $script:Port = $Port
    $script:Tls = $Tls
    $script:StartedUtc = [DateTime]::UtcNow
    $script:LogQueue.Enqueue("Listening on $prefix  root=$rootFull  workers=$workers")
}

function Stop-ServerCore {
    if ($script:Listener) {
        try { $script:Listener.Stop(); $script:Listener.Close() } catch {}
    }
    foreach ($j in $script:Jobs) {
        # workers leave GetContext as soon as the listener is closed; wait briefly for them
        if ($j.Handle.AsyncWaitHandle.WaitOne(2000)) {
            try { [void]$j.PS.EndInvoke($j.Handle) } catch {}
            $j.PS.Dispose()
        }
    }
    if ($script:Pool) { try { $script:Pool.Close() } catch {} }
    if ($script:Listener) { $script:LogQueue.Enqueue('Server stopped.') }
    $script:Listener = $null; $script:Pool = $null; $script:Jobs = @()
}

# ---------- helpers for the window ----------

function Show-Message([string]$Text, [string]$Icon = 'Information') {
    [void][System.Windows.Forms.MessageBox]::Show($Text, $AppName, 'OK', $Icon)
}

function Get-BindText {
    $text = $cmbAddr.Text.Trim()
    if ($text -eq '') { return '127.0.0.1' }
    return ($text -split '\s+')[0]
}

function Get-PortValue {
    $port = 0
    if ([int]::TryParse($txtPort.Text.Trim(), [ref]$port) -and $port -ge 1 -and $port -le 65535) { return $port }
    return 0
}

function Initialize-Addresses {
    $cmbAddr.Items.Clear()
    [void]$cmbAddr.Items.Add('127.0.0.1   (this machine only)')
    [void]$cmbAddr.Items.Add('*   (all interfaces)')
    foreach ($nic in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        if ($nic.OperationalStatus -ne 'Up') { continue }
        foreach ($addr in $nic.GetIPProperties().UnicastAddresses) {
            $ip = $addr.Address
            if ([Net.IPAddress]::IsLoopback($ip) -or $ip.IsIPv6LinkLocal) { continue }
            [void]$cmbAddr.Items.Add(('{0}   ({1})' -f $ip.IPAddressToString, $nic.Name))
        }
    }
    $cmbAddr.SelectedIndex = 0
}

function Restart-Elevated {
    try {
        Start-Process -FilePath (Get-Process -Id $PID).Path -Verb RunAs `
            -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $PSCommandPath + '"'))
        $script:AllowClose = $true
        $form.Close()
    }
    catch { Show-Message 'Administrator relaunch was cancelled or failed.' 'Warning' }
}

function Invoke-Start {
    if (Test-Running) { Show-Message 'The server is already running.' 'Warning'; return }
    $bind = Get-BindText
    $port = Get-PortValue
    $tls = $chkTls.Checked
    if ($port -eq 0) { Show-Message 'Port must be a number from 1 to 65535.' 'Warning'; return }
    if (($tls -or ($LocalBinds -notcontains $bind)) -and -not (Test-Admin)) {
        $reason = if ($tls) { 'HTTPS needs Administrator rights (the certificate is bound to the port).' } else { "Listening on $bind needs Administrator rights." }
        $answer = [System.Windows.Forms.MessageBox]::Show("$reason`n`nRelaunch this window as Administrator now?",
            'Administrator needed', 'YesNo', 'Warning')
        if ($answer -eq 'Yes') { Restart-Elevated }
        return
    }
    try {
        $cert = if ($tls) { Get-TlsCertificate } else { $null }
        [Limiter]::SetRate([double]$numLimit.Value)
        Start-ServerCore $bind $port $txtRoot.Text.Trim() $tls $cert ([int]$numWorkers.Value)
    }
    catch { Show-Message $_.Exception.Message 'Cannot start' 'Error' }
    Update-View
}

function Invoke-Stop {
    Stop-ServerCore
    Update-View
}

function Save-CertificateFile {
    try {
        $cert = Get-TlsCertificate
        New-Item -ItemType Directory -Force -Path $CertDir | Out-Null
        $file = Join-Path $CertDir 'web-server-load-test-target.cer'
        Export-Certificate -Cert $cert -FilePath $file -Type CERT | Out-Null
        Show-Message ("Saved the certificate to:`n$file`n`nInstall it in 'Trusted Root Certification Authorities' to stop the browser warning.")
    }
    catch {
        if (-not (Test-Admin)) { Show-Message 'Creating or reading the certificate needs Administrator rights. Use "Relaunch as Administrator".' 'Warning' }
        else { Show-Message $_.Exception.Message 'Error' 'Error' }
    }
}

# ---------- bandwidth test files (background job; progress goes to the log) ----------

$SampleWriter = {
    param($folder, $sizesMb, $log, $root)
    New-Item -ItemType Directory -Force -Path $folder | Out-Null
    $buffer = [byte[]]::new(1MB)
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        foreach ($mb in $sizesMb) {
            $path = Join-Path $folder "${mb}mb.bin"
            $log.Enqueue("Writing $path ...")
            $fs = [IO.File]::Create($path)
            try {
                # random bytes so no compression or caching layer can shortcut the transfer
                for ($i = 0; $i -lt $mb; $i++) {
                    $rng.GetBytes($buffer)
                    $fs.Write($buffer, 0, $buffer.Length)
                }
            }
            finally { $fs.Dispose() }
            $log.Enqueue(('Created {0}  ({1:N0} bytes)' -f $path, (Get-Item -LiteralPath $path).Length))
        }
    }
    finally { $rng.Dispose() }

    # index.html in the web root: download links to the files above, in the app's dark blue theme.
    $rows = ($sizesMb | ForEach-Object {
        '<tr><td>{0} MB</td><td>{0}mb.bin</td><td><a class="btn" href="bandwidth/{0}mb.bin" download>Download</a></td></tr>' -f $_
    }) -join "`n"
    $logo = @'
<svg viewBox="0 0 64 64" width="56" height="56" aria-hidden="true">
  <rect x="2" y="2" width="60" height="60" rx="14" fill="#142644" stroke="#2c4a76" stroke-width="2"/>
  <path d="M12 44 A20 20 0 0 1 52 44" fill="none" stroke="#5fa8ff" stroke-width="5" stroke-linecap="round"/>
  <path d="M32 44 L44 26" stroke="#e6f0ff" stroke-width="4" stroke-linecap="round"/>
  <circle cx="32" cy="44" r="4.5" fill="#e6f0ff"/>
</svg>
'@
    $template = @'
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Web Server - Load Test Target - Downloads</title>
<style>
  body { font-family: "Segoe UI", Arial, sans-serif; margin: 0; background: #0c182c; color: #e6f0ff; }
  main { max-width: 46rem; margin: 0 auto; padding: 2rem 1.25rem; }
  header { display: flex; align-items: center; gap: 1rem; margin-bottom: 1.5rem; }
  h1 { font-size: 1.5rem; margin: 0; }
  .sub { margin: .15rem 0 0; color: #82a5d2; }
  .lead { color: #82a5d2; }
  table { width: 100%; border-collapse: collapse; background: #142644; border: 1px solid #2c4a76; border-radius: 6px; }
  th, td { text-align: left; padding: .65rem .8rem; border-bottom: 1px solid #2c4a76; }
  th { font-size: .8rem; text-transform: uppercase; color: #82a5d2; }
  tr:last-child td { border-bottom: 0; }
  a { color: #5fa8ff; }
  a.btn { display: inline-block; padding: .35rem .9rem; background: #203a60; border: 1px solid #2c4a76; color: #e6f0ff; border-radius: 4px; text-decoration: none; }
  a.btn:hover { background: #2c4a76; }
  .note { color: #82a5d2; font-size: .9rem; margin-top: 1.5rem; }
</style>
</head>
<body>
<main>
<header>
{{LOGO}}
<div>
<h1>Web Server - Load Test Target</h1>
<p class="sub">Download test files</p>
</div>
</header>
<p class="lead">Random data, so compression cannot shorten the transfer. Click Download to start a file.</p>
<table>
<thead><tr><th>Size</th><th>File</th><th></th></tr></thead>
<tbody>
{{ROWS}}
</tbody>
</table>
<p class="note">Server status: <a href="health">/health</a> &middot; <a href="stats">/stats</a></p>
</main>
</body>
</html>
'@
    $html = $template.Replace('{{LOGO}}', $logo.Trim()).Replace('{{ROWS}}', $rows)
    $indexPath = Join-Path $root 'index.html'
    [System.IO.File]::WriteAllText($indexPath, $html, (New-Object System.Text.UTF8Encoding($false)))
    $log.Enqueue("Created $indexPath")
}

function Start-Samples {
    if ($script:SampleJob) { Show-Message 'Bandwidth files are already being created.' 'Information'; return }
    $root = $txtRoot.Text.Trim()
    $folder = Join-Path $root 'bandwidth'
    $ps = [System.Management.Automation.PowerShell]::Create()
    [void]$ps.AddScript($SampleWriter).AddArgument($folder).AddArgument(@(1, 10, 100, 1000)).AddArgument($script:LogQueue).AddArgument($root)
    $script:SampleJob = [pscustomobject]@{ PS = $ps; Handle = $ps.BeginInvoke() }
    $script:LogQueue.Enqueue("Preparing files in $root ...")
}

# Called from the timer: reports errors and the end of the sample job.
function Update-Samples {
    $job = $script:SampleJob
    if (-not $job -or -not $job.Handle.IsCompleted) { return }
    try { [void]$job.PS.EndInvoke($job.Handle) }
    catch { $script:LogQueue.Enqueue('ERROR: ' + $_.Exception.Message) }
    foreach ($err in $job.PS.Streams.Error) { $script:LogQueue.Enqueue('ERROR: ' + $err.Exception.Message) }
    $script:LogQueue.Enqueue('Bandwidth job finished.')
    $job.PS.Dispose()
    $script:SampleJob = $null
}

function Update-Log {
    $line = ''
    $count = 0
    # The queue is always drained so it cannot grow; lines are only shown while logging is on.
    while ($count -lt 300 -and $script:LogQueue.TryDequeue([ref]$line)) {
        if ($script:LogOn) { $txtLog.AppendText($line + "`r`n") }
        $count++
    }
    if (-not $script:LogOn) { return }
    if ($txtLog.Lines.Count -gt 1000) { $txtLog.Lines = @($txtLog.Lines | Select-Object -Last 600) }
}

function Update-View {
    $running = Test-Running
    if ($running) {
        $scheme = if ($script:Tls) { 'HTTPS' } else { 'HTTP' }
        $lblState.Text = "Running ($scheme) on $($script:Bind), port $($script:Port)"
        $lblState.ForeColor = [System.Drawing.Color]::LightGreen
        $up = [int]([DateTime]::UtcNow - $script:StartedUtc).TotalSeconds
        $lblStats.Text = ('Requests: {0}    Errors: {1}    Uptime: {2} s    Throughput: {3:N2} MB/s' -f [WebStats]::Requests, [WebStats]::Errors, $up, $script:LastMbps)
    }
    else {
        $lblState.Text = 'Stopped'
        $lblState.ForeColor = [System.Drawing.Color]::FromArgb(130, 165, 210)
        $lblStats.Text = ''
    }
    $btnStart.Enabled = -not $running
    $btnStop.Enabled = $running
    $btnOpen.Enabled = $running
    $cmbAddr.Enabled = -not $running
    $txtPort.Enabled = -not $running
    $txtRoot.Enabled = -not $running
    $btnBrowse.Enabled = -not $running
    $chkTls.Enabled = -not $running
    $numWorkers.Enabled = -not $running
    $tlsOn = $chkTls.Checked -and -not $running
    $rbSelf.Enabled = $tlsOn
    $rbPfx.Enabled = $tlsOn
    $pfxOn = $tlsOn -and $rbPfx.Checked
    $txtPfx.Enabled = $pfxOn
    $btnPfx.Enabled = $pfxOn
    $txtPfxPass.Enabled = $pfxOn
    $btnExport.Enabled = $tlsOn
    Set-EnabledLook
}

# ---------- charts and metrics ----------

$script:HistCap       = 120
$script:HistProc      = New-Object 'System.Collections.Generic.List[double]'
$script:HistSys       = New-Object 'System.Collections.Generic.List[double]'
$script:HistNet       = New-Object 'System.Collections.Generic.List[double]'
$script:CoreValues    = @()
$script:Cores         = @()
$script:TotalCtr      = $null
$script:LastMbps      = 0.0
$script:Proc          = [System.Diagnostics.Process]::GetCurrentProcess()
$script:LastCpu       = $script:Proc.TotalProcessorTime
$script:LastBytes     = [WebStats]::Bytes
$script:LastSampleUtc = [DateTime]::UtcNow
$script:FontSmall     = New-Object System.Drawing.Font('Segoe UI', 8)

function New-Brush([System.Drawing.Color]$Color) {
    return New-Object System.Drawing.SolidBrush($Color)
}

function Add-Sample($List, [double]$Value) {
    $List.Add($Value)
    while ($List.Count -gt $script:HistCap) { $List.RemoveAt(0) }
}

# One PerformanceCounter per logical CPU (plus the total), read once a second.
function Initialize-Counters {
    try {
        $script:Cores = @(0..([Environment]::ProcessorCount - 1) | ForEach-Object {
            New-Object System.Diagnostics.PerformanceCounter('Processor', '% Processor Time', [string]$_, $true)
        })
        $script:TotalCtr = New-Object System.Diagnostics.PerformanceCounter('Processor', '% Processor Time', '_Total', $true)
        foreach ($c in $script:Cores) { [void]$c.NextValue() }
        [void]$script:TotalCtr.NextValue()
    }
    catch {
        $script:Cores = @()
        $script:TotalCtr = $null
    }
}

function Update-Metrics {
    $now = [DateTime]::UtcNow
    $dt = ($now - $script:LastSampleUtc).TotalSeconds
    if ($dt -lt 0.2) { return }
    $script:LastSampleUtc = $now

    # CPU of this process (window + server); divided by the logical CPU count
    $script:Proc.Refresh()
    $cpu = $script:Proc.TotalProcessorTime
    $procPct = ($cpu - $script:LastCpu).TotalSeconds / $dt / [Environment]::ProcessorCount * 100
    $script:LastCpu = $cpu
    Add-Sample $script:HistProc ([Math]::Min(100, [Math]::Max(0, $procPct)))

    # throughput: bytes sent since the last sample
    $bytes = [WebStats]::Bytes
    $script:LastMbps = ($bytes - $script:LastBytes) / $dt / 1MB
    $script:LastBytes = $bytes
    Add-Sample $script:HistNet $script:LastMbps

    # whole-system CPU and every logical CPU
    $sysPct = 0
    if ($script:TotalCtr) { $sysPct = $script:TotalCtr.NextValue() }
    Add-Sample $script:HistSys ([Math]::Min(100, [Math]::Max(0, [double]$sysPct)))
    $script:CoreValues = @($script:Cores | ForEach-Object { [double]$_.NextValue() })
}

# Line chart: $series is a list of @{ Name; Data; Color }; the newest sample is at the right edge.
function Show-LineChart($g, [System.Drawing.Rectangle]$rect, [string]$title, $series, [double]$maxY) {
    $fill = New-Brush $ColField
    $g.FillRectangle($fill, $rect)
    $fill.Dispose()

    $textBrush = New-Brush $ColText
    $mutedBrush = New-Brush $ColMuted
    $g.DrawString($title, $script:FontSmall, $textBrush, 6, 4)

    $left = 42; $top = 42
    $w = $rect.Width - $left - 10
    $h = $rect.Height - $top - 14
    $gridPen = New-Object System.Drawing.Pen($ColBorder)
    for ($k = 0; $k -le 4; $k++) {
        $y = $top + $h * $k / 4
        $g.DrawLine($gridPen, $left, $y, $left + $w, $y)
        $g.DrawString(([string][int]($maxY * (4 - $k) / 4)), $script:FontSmall, $mutedBrush, 4, ($y - 7))
    }
    $gridPen.Dispose()

    $legendX = $left + 4
    foreach ($ser in $series) {
        $data = @($ser.Data)
        $n = $data.Count
        if ($n -ge 2) {
            $pen = New-Object System.Drawing.Pen($ser.Color, 2)
            $pts = New-Object 'System.Drawing.PointF[]' $n
            for ($i = 0; $i -lt $n; $i++) {
                $x = $left + $w * ($script:HistCap - $n + $i) / ($script:HistCap - 1)
                $v = [Math]::Min([double]$data[$i], $maxY)
                $y = $top + $h - ($v / $maxY) * $h
                $pts[$i] = New-Object System.Drawing.PointF([single]$x, [single]$y)
            }
            $g.DrawLines($pen, $pts)
            $pen.Dispose()
        }
        $lb = New-Brush $ser.Color
        $g.FillRectangle($lb, [single]$legendX, 25.0, 10.0, 10.0)
        $lb.Dispose()
        $g.DrawString($ser.Name, $script:FontSmall, $textBrush, [single]($legendX + 14), 22.0)
        $legendX += 110
    }
    $textBrush.Dispose()
    $mutedBrush.Dispose()
}

# Bar chart: one bar per logical CPU, orange at 80 % and above.
function Show-CoreChart($g, [System.Drawing.Rectangle]$rect) {
    $fill = New-Brush $ColField
    $g.FillRectangle($fill, $rect)
    $fill.Dispose()

    $textBrush = New-Brush $ColText
    $mutedBrush = New-Brush $ColMuted
    $vals = @($script:CoreValues)
    $n = $vals.Count
    $avg = 0
    if ($n -gt 0) { $avg = ($vals | Measure-Object -Average).Average }
    $g.DrawString(('CPU per logical core ({0} CPUs, average {1:N0} %)' -f [Environment]::ProcessorCount, $avg), $script:FontSmall, $textBrush, 6, 4)

    if ($n -eq 0) {
        $g.DrawString('per-core counters are not available', $script:FontSmall, $mutedBrush, 6, 30)
    }
    else {
        $left = 8; $top = 30
        $w = $rect.Width - 16
        $h = $rect.Height - $top - 22
        $slot = $w / $n
        $barW = [Math]::Max(3, $slot - 4)
        for ($i = 0; $i -lt $n; $i++) {
            $v = [Math]::Min(100, [Math]::Max(0, [double]$vals[$i]))
            $bh = [Math]::Max(1, $h * $v / 100)
            $x = $left + $slot * $i + ($slot - $barW) / 2
            $color = if ($v -ge 80) { [System.Drawing.Color]::Orange } else { [System.Drawing.Color]::LightGreen }
            $b = New-Brush $color
            $g.FillRectangle($b, [single]$x, [single]($top + $h - $bh), [single]$barW, [single]$bh)
            $b.Dispose()
            if ($slot -ge 22) { $g.DrawString([string]$i, $script:FontSmall, $mutedBrush, [single]$x, [single]($top + $h + 3)) }
        }
    }
    $textBrush.Dispose()
    $mutedBrush.Dispose()
}

# Semicircular gauge: the needle and the coloured arc show $value on a scale from 0 to $maxScale.
function Show-Gauge($g, [System.Drawing.Rectangle]$rect, [double]$value, [double]$maxScale, [string]$unit) {
    $fill = New-Brush $ColField
    $g.FillRectangle($fill, $rect)
    $fill.Dispose()

    $textBrush = New-Brush $ColText
    $mutedBrush = New-Brush $ColMuted
    $frac = [Math]::Min(1, [Math]::Max(0, $value / $maxScale))
    $r = [Math]::Min(($rect.Width - 24) / 2, $rect.Height - 62)
    $cx = $rect.X + $rect.Width / 2
    $cy = $rect.Y + 30 + $r

    $g.DrawString('Now', $script:FontSmall, $textBrush, [single]($rect.X + 6), [single]($rect.Y + 4))

    # background arc (top half), then the value arc
    $back = New-Object System.Drawing.Pen($ColBorder, 10)
    $g.DrawArc($back, [single]($cx - $r), [single]($cy - $r), [single](2 * $r), [single](2 * $r), 180.0, 180.0)
    $back.Dispose()
    $color = if ($frac -ge 0.8) { [System.Drawing.Color]::Orange } else { [System.Drawing.Color]::LightGreen }
    $arc = New-Object System.Drawing.Pen($color, 10)
    $g.DrawArc($arc, [single]($cx - $r), [single]($cy - $r), [single](2 * $r), [single](2 * $r), 180.0, [single](180.0 * $frac))
    $arc.Dispose()

    # needle: angle 180 = scale minimum (left), 360 = scale maximum (right)
    $theta = [Math]::PI * (1 + $frac)
    $needleLen = $r - 12
    $needle = New-Object System.Drawing.Pen($ColText, 2)
    $g.DrawLine($needle, [single]$cx, [single]$cy, [single]($cx + $needleLen * [Math]::Cos($theta)), [single]($cy + $needleLen * [Math]::Sin($theta)))
    $needle.Dispose()
    $hub = New-Brush $ColText
    $g.FillEllipse($hub, [single]($cx - 4), [single]($cy - 4), 8.0, 8.0)
    $hub.Dispose()

    # scale ends
    $g.DrawString('0', $script:FontSmall, $mutedBrush, [single]($cx - $r - 2), [single]($cy + 4))
    $maxText = [string][int]$maxScale
    $maxSize = $g.MeasureString($maxText, $script:FontSmall)
    $g.DrawString($maxText, $script:FontSmall, $mutedBrush, [single]($cx + $r - $maxSize.Width + 2), [single]($cy + 4))

    # value and unit under the hub
    $valueText = '{0:N2}' -f $value
    $valueSize = $g.MeasureString($valueText, $script:FontSmall)
    $g.DrawString($valueText, $script:FontSmall, $textBrush, [single]($cx - $valueSize.Width / 2), [single]($cy + 12))
    $unitSize = $g.MeasureString($unit, $script:FontSmall)
    $g.DrawString($unit, $script:FontSmall, $mutedBrush, [single]($cx - $unitSize.Width / 2), [single]($cy + 26))

    $textBrush.Dispose()
    $mutedBrush.Dispose()
}

# Ping: time to open a TCP connection to the server's own port (measured by this window, once a second).
$script:HistPing  = New-Object 'System.Collections.Generic.List[double]'
$script:PingFails = 0

function Get-PingTarget {
    $b = $script:Bind
    if ($b -in '*', '+', '0.0.0.0', 'localhost', '') { return '127.0.0.1' }
    if ($b -eq '::') { return '::1' }
    return $b
}

function Measure-Ping {
    if (-not (Test-Running)) { return }
    $tcp = $null
    $ms = -1.0
    try {
        $ip = [System.Net.IPAddress]::Parse((Get-PingTarget))
        $tcp = New-Object System.Net.Sockets.TcpClient($ip.AddressFamily)
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $ar = $tcp.BeginConnect($ip, $script:Port, $null, $null)
        if ($ar.AsyncWaitHandle.WaitOne(300) -and $tcp.Connected) {
            $tcp.EndConnect($ar)
            $ms = $sw.Elapsed.TotalMilliseconds
        }
    }
    catch { $ms = -1.0 }
    finally { if ($tcp) { $tcp.Close() } }

    if ($ms -ge 0) { Add-Sample $script:HistPing $ms } else { $script:PingFails++ }
}

# Last value, average and jitter. Jitter = average change between consecutive pings (last 30 samples).
function Get-PingStats {
    $vals = @($script:HistPing | Select-Object -Last 30)
    $stats = @{ Last = 0.0; Avg = 0.0; Jitter = 0.0 }
    if ($vals.Count -eq 0) { return $stats }
    $stats.Last = [double]$vals[-1]
    $stats.Avg = [double](($vals | Measure-Object -Average).Average)
    if ($vals.Count -ge 2) {
        $diffs = @()
        for ($i = 1; $i -lt $vals.Count; $i++) { $diffs += [Math]::Abs($vals[$i] - $vals[$i - 1]) }
        $stats.Jitter = [double](($diffs | Measure-Object -Average).Average)
    }
    return $stats
}

function New-ChartPanel([int]$X, [int]$Y, [int]$W, [int]$H) {
    $p = New-Object System.Windows.Forms.Panel
    $p.Location = New-Object System.Drawing.Point($X, $Y)
    $p.Size = New-Object System.Drawing.Size($W, $H)
    $p.Anchor = 'Top, Right'
    # no flicker while the charts repaint once a second
    $p.GetType().GetProperty('DoubleBuffered', [Reflection.BindingFlags]'NonPublic, Instance').SetValue($p, $true, $null)
    return $p
}

# ---------- form ----------

$form = New-Object System.Windows.Forms.Form
$form.Text = $AppName
$form.StartPosition = 'CenterScreen'
$form.Font = New-Object System.Drawing.Font('Segoe UI', 9)
$form.ClientSize = New-Object System.Drawing.Size(1000, 620)
$form.MinimumSize = New-Object System.Drawing.Size(1000, 620)

function New-Label([string]$Text, [int]$X, [int]$Y) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $Text
    $l.Location = New-Object System.Drawing.Point($X, $Y)
    $l.AutoSize = $true
    return $l
}

function New-Button([string]$Text, [int]$X, [int]$Y, [int]$W = 120) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $Text
    $b.Location = New-Object System.Drawing.Point($X, $Y)
    $b.Size = New-Object System.Drawing.Size($W, 30)
    return $b
}

$form.Controls.Add((New-Label 'Listen on:' 12 17))
$cmbAddr = New-Object System.Windows.Forms.ComboBox
$cmbAddr.DropDownStyle = 'DropDown'
$cmbAddr.Location = New-Object System.Drawing.Point(105, 13)
$cmbAddr.Size = New-Object System.Drawing.Size(380, 23)
$cmbAddr.Anchor = 'Top, Left, Right'
$form.Controls.Add($cmbAddr)

$lblAdmin = New-Label '' 105 40
$lblAdmin.ForeColor = [System.Drawing.Color]::DimGray
$form.Controls.Add($lblAdmin)

$form.Controls.Add((New-Label 'Port:' 12 72))
$txtPort = New-Object System.Windows.Forms.TextBox
$txtPort.Location = New-Object System.Drawing.Point(105, 69)
$txtPort.Size = New-Object System.Drawing.Size(80, 23)
$txtPort.Text = '8080'
$form.Controls.Add($txtPort)

$chkTls = New-Object System.Windows.Forms.CheckBox
$chkTls.Text = 'Use HTTPS (TLS)'
$chkTls.Location = New-Object System.Drawing.Point(200, 70)
$chkTls.AutoSize = $true
$form.Controls.Add($chkTls)

$form.Controls.Add((New-Label 'Workers:' 345 72))
$numWorkers = New-Object System.Windows.Forms.NumericUpDown
$numWorkers.Location = New-Object System.Drawing.Point(420, 69)
$numWorkers.Size = New-Object System.Drawing.Size(70, 23)
$numWorkers.Minimum = 1
$numWorkers.Maximum = 256
$numWorkers.Value = [Math]::Min(256, [Math]::Max(1, [Environment]::ProcessorCount * 4))
$form.Controls.Add($numWorkers)

$form.Controls.Add((New-Label 'Root folder:' 12 104))
$txtRoot = New-Object System.Windows.Forms.TextBox
$txtRoot.Location = New-Object System.Drawing.Point(105, 101)
$txtRoot.Size = New-Object System.Drawing.Size(365, 23)
$txtRoot.Anchor = 'Top, Left, Right'
$txtRoot.Text = $DefaultRoot
$form.Controls.Add($txtRoot)

$btnBrowse = New-Button 'Browse...' 480 99 108
$btnBrowse.Anchor = 'Top, Right'
$form.Controls.Add($btnBrowse)

$form.Controls.Add((New-Label 'Certificate:' 12 139))
$rbSelf = New-Object System.Windows.Forms.RadioButton
$rbSelf.Text = 'Self-signed (created automatically)'
$rbSelf.Location = New-Object System.Drawing.Point(105, 136)
$rbSelf.AutoSize = $true
$rbSelf.Checked = $true
$form.Controls.Add($rbSelf)

$rbPfx = New-Object System.Windows.Forms.RadioButton
$rbPfx.Text = 'PFX file'
$rbPfx.Location = New-Object System.Drawing.Point(375, 136)
$rbPfx.AutoSize = $true
$form.Controls.Add($rbPfx)

$form.Controls.Add((New-Label 'PFX file:' 12 171))
$txtPfx = New-Object System.Windows.Forms.TextBox
$txtPfx.Location = New-Object System.Drawing.Point(105, 168)
$txtPfx.Size = New-Object System.Drawing.Size(365, 23)
$txtPfx.Anchor = 'Top, Left, Right'
$form.Controls.Add($txtPfx)

$btnPfx = New-Button 'Browse PFX...' 480 166 108
$btnPfx.Anchor = 'Top, Right'
$form.Controls.Add($btnPfx)

$form.Controls.Add((New-Label 'PFX password:' 12 203))
$txtPfxPass = New-Object System.Windows.Forms.TextBox
$txtPfxPass.Location = New-Object System.Drawing.Point(105, 200)
$txtPfxPass.Size = New-Object System.Drawing.Size(160, 23)
$txtPfxPass.UseSystemPasswordChar = $true
$form.Controls.Add($txtPfxPass)

$btnExport = New-Button 'Save certificate (.cer)' 275 198 190
$form.Controls.Add($btnExport)

$btnStart    = New-Button 'Start' 12 240 86
$btnStop     = New-Button 'Stop' 104 240 86
$btnOpen     = New-Button 'Open download page' 196 240 140
$btnSamples  = New-Button 'Prepare files (Bandwidth files and index.html)' 338 240 262
$btnRelaunch = New-Button 'Relaunch as Administrator' 12 278 190
foreach ($b in @($btnStart, $btnStop, $btnOpen, $btnSamples, $btnRelaunch)) { $form.Controls.Add($b) }

# Bandwidth limit in MB/s (0 = unlimited). Can be changed while the server runs.
$form.Controls.Add((New-Label 'Realtime Limiter (MB/s):' 212 281))
$numLimit = New-Object System.Windows.Forms.NumericUpDown
$numLimit.Location = New-Object System.Drawing.Point(352, 278)
$numLimit.Size = New-Object System.Drawing.Size(80, 23)
$numLimit.DecimalPlaces = 1
$numLimit.Increment = 0.5
$numLimit.Minimum = 0
$numLimit.Maximum = 10000
$numLimit.Value = 0
$numLimit.Add_ValueChanged({ [Limiter]::SetRate([double]$numLimit.Value) })
$form.Controls.Add($numLimit)
$form.Controls.Add((New-Label '0 = unlimited' 438 281))

# Log output on/off. Hiding the log keeps the server running; lines logged while it is off are not shown later.
$script:LogOn = $true
$chkLog = New-Object System.Windows.Forms.CheckBox
$chkLog.Text = 'Show log'
$chkLog.Location = New-Object System.Drawing.Point(440, 346)
$chkLog.AutoSize = $true
$chkLog.Checked = $true
$chkLog.Add_CheckedChanged({
    $script:LogOn = $chkLog.Checked
    $txtLog.Visible = $chkLog.Checked
})
$form.Controls.Add($chkLog)

$lblState = New-Label '' 12 320
$lblState.Font = New-Object System.Drawing.Font('Segoe UI', 11, [System.Drawing.FontStyle]::Bold)
$form.Controls.Add($lblState)

$lblStats = New-Label '' 12 350
$lblStats.ForeColor = [System.Drawing.Color]::DimGray
$form.Controls.Add($lblStats)

$txtLog = New-Object System.Windows.Forms.TextBox
$txtLog.Multiline = $true
$txtLog.ReadOnly = $true
$txtLog.ScrollBars = 'Vertical'
$txtLog.WordWrap = $false
$txtLog.Font = New-Object System.Drawing.Font('Consolas', 9)
$txtLog.Location = New-Object System.Drawing.Point(12, 376)
$txtLog.Size = New-Object System.Drawing.Size(576, 200)
$txtLog.Anchor = 'Top, Bottom, Left, Right'
$form.Controls.Add($txtLog)

$lblFooter = New-Label 'Closing this window stops the server.' 12 592
$lblFooter.ForeColor = [System.Drawing.Color]::DimGray
$lblFooter.Anchor = 'Bottom, Left'
$form.Controls.Add($lblFooter)

# About: name, version and what the tool runs on.
function Show-AppInfo {
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = 'About'
    $dlg.StartPosition = 'CenterParent'
    $dlg.FormBorderStyle = 'FixedDialog'
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false
    $dlg.ShowInTaskbar = $false
    $dlg.ClientSize = New-Object System.Drawing.Size(460, 396)
    $dlg.BackColor = $ColBack
    $dlg.ForeColor = $ColText
    $dlg.Font = $form.Font

    $lblName = New-Object System.Windows.Forms.Label
    $lblName.Text = $AppName
    $lblName.Font = New-Object System.Drawing.Font($form.Font.FontFamily, 13, [System.Drawing.FontStyle]::Bold)
    $lblName.Location = New-Object System.Drawing.Point(20, 18)
    $lblName.AutoSize = $true
    $dlg.Controls.Add($lblName)

    $lblVersion = New-Object System.Windows.Forms.Label
    $lblVersion.Text = "Version $AppVersion"
    $lblVersion.ForeColor = $ColMuted
    $lblVersion.Location = New-Object System.Drawing.Point(20, 56)
    $lblVersion.AutoSize = $true
    $dlg.Controls.Add($lblVersion)

    $divider = New-Object System.Windows.Forms.Panel
    $divider.BackColor = $ColBorder
    $divider.Location = New-Object System.Drawing.Point(20, 82)
    $divider.Size = New-Object System.Drawing.Size(420, 1)
    $dlg.Controls.Add($divider)

    $lblFeatHead = New-Object System.Windows.Forms.Label
    $lblFeatHead.Text = 'Features'
    $lblFeatHead.Font = New-Object System.Drawing.Font($form.Font.FontFamily, 10, [System.Drawing.FontStyle]::Bold)
    $lblFeatHead.Location = New-Object System.Drawing.Point(20, 94)
    $lblFeatHead.AutoSize = $true
    $dlg.Controls.Add($lblFeatHead)

    $lblText = New-Object System.Windows.Forms.Label
    $lblText.Text = (@(
        'Serves static files over HTTP and HTTPS (self-signed certificate or PFX file)',
        'Live charts: CPU, per-core CPU, throughput, ping and jitter',
        'Throughput gauge and an optional bandwidth limit in MB/s',
        'Choice of listen address, port and worker threads, with a request log',
        'Generates test files of 1, 10, 100 and 1000 MB for download tests',
        'Runs on Windows PowerShell 5.1 and PowerShell 7'
    ) | ForEach-Object { [string][char]0x2022 + '  ' + $_ }) -join "`n"
    $lblText.Location = New-Object System.Drawing.Point(20, 120)
    $lblText.Size = New-Object System.Drawing.Size(420, 170)
    $dlg.Controls.Add($lblText)

    $lblAuthor = New-Object System.Windows.Forms.Label
    $lblAuthor.Text = 'Author: Markus Jupe'
    $lblAuthor.Location = New-Object System.Drawing.Point(20, 350)
    $lblAuthor.ForeColor = $ColMuted
    $lblAuthor.AutoSize = $true
    $dlg.Controls.Add($lblAuthor)

    $btnOk = New-Object System.Windows.Forms.Button
    $btnOk.Text = 'OK'
    $btnOk.Size = New-Object System.Drawing.Size(90, 28)
    $btnOk.Location = New-Object System.Drawing.Point(350, 344)
    $btnOk.FlatStyle = 'Flat'
    $btnOk.BackColor = $ColField
    $btnOk.ForeColor = $ColText
    $btnOk.FlatAppearance.BorderColor = $ColBorder
    $btnOk.FlatAppearance.MouseOverBackColor = $ColHover
    $btnOk.DialogResult = 'OK'
    $dlg.Controls.Add($btnOk)
    $dlg.AcceptButton = $btnOk

    [void]$dlg.ShowDialog($form)
    $dlg.Dispose()
}
$btnAbout = New-Button 'About' 522 278 78
$btnAbout.Add_Click({ Show-AppInfo })
$form.Controls.Add($btnAbout)

$pnlCpu   = New-ChartPanel 612 12 376 130
$pnlNet   = New-ChartPanel 612 150 376 120
$pnlPing  = New-ChartPanel 612 278 376 120
$pnlCores = New-ChartPanel 612 406 376 170
foreach ($p in @($pnlCpu, $pnlNet, $pnlPing, $pnlCores)) { $form.Controls.Add($p) }

# ---------- wiring ----------

$btnBrowse.Add_Click({
    $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
    $dialog.Description = 'Choose the folder the server should serve'
    if (Test-Path -LiteralPath $txtRoot.Text) { $dialog.SelectedPath = $txtRoot.Text }
    if ($dialog.ShowDialog() -eq 'OK') { $txtRoot.Text = $dialog.SelectedPath }
})

$btnPfx.Add_Click({
    $dialog = New-Object System.Windows.Forms.OpenFileDialog
    $dialog.Filter = 'Certificates (*.pfx;*.p12)|*.pfx;*.p12|All files (*.*)|*.*'
    if ($dialog.ShowDialog() -eq 'OK') { $txtPfx.Text = $dialog.FileName }
})

$chkTls.Add_CheckedChanged({ Update-View })
$btnStart.Add_Click({ Invoke-Start })
$btnStop.Add_Click({ Invoke-Stop })
$btnExport.Add_Click({ Save-CertificateFile })

$btnOpen.Add_Click({
    if (-not (Test-Running)) { return }
    $h = $script:Bind
    if ($h -in '*', '+', '0.0.0.0', '::') { $h = '127.0.0.1' }
    if ($h.Contains(':') -and -not $h.StartsWith('[')) { $h = '[' + $h + ']' }
    $scheme = if ($script:Tls) { 'https' } else { 'http' }
    Start-Process ('{0}://{1}:{2}/' -f $scheme, $h, $script:Port)
})

$btnRelaunch.Add_Click({ Restart-Elevated })
$btnSamples.Add_Click({ Start-Samples })
$rbSelf.Add_CheckedChanged({ Update-View })
$rbPfx.Add_CheckedChanged({ Update-View })

$form.Add_FormClosing({
    param($source, $e)
    if ((Test-Running) -and -not $script:AllowClose) {
        $answer = [System.Windows.Forms.MessageBox]::Show('The server is running. Stop it and close the window?', $AppName, 'YesNo', 'Question')
        if ($answer -ne 'Yes') { $e.Cancel = $true; return }
    }
    Stop-ServerCore
})

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 1000
$timer.Add_Tick({
    Update-View
    Update-Log
    Update-Samples
    Update-Metrics
    Measure-Ping
    $pnlPing.Invalidate()
    $pnlCpu.Invalidate()
    $pnlNet.Invalidate()
    $pnlCores.Invalidate()
})

# ---------- dark theme ----------

# Dark blue theme: navy background, slightly lighter blue fields and borders, pale blue text.
$ColBack   = [System.Drawing.Color]::FromArgb(12, 24, 44)
$ColField  = [System.Drawing.Color]::FromArgb(20, 38, 68)
$ColText   = [System.Drawing.Color]::FromArgb(230, 240, 255)
$ColMuted  = [System.Drawing.Color]::FromArgb(130, 165, 210)
$ColBorder = [System.Drawing.Color]::FromArgb(44, 74, 118)
$ColHover  = [System.Drawing.Color]::FromArgb(32, 58, 96)

$form.BackColor = $ColBack
$form.ForeColor = $ColText
foreach ($c in $form.Controls) {
    switch ($c.GetType().Name) {
        'Button' {
            $c.FlatStyle = 'Flat'
            $c.BackColor = $ColField
            $c.ForeColor = $ColText
            $c.FlatAppearance.BorderColor = $ColBorder
            $c.FlatAppearance.MouseOverBackColor = $ColHover
            $c.FlatAppearance.MouseDownBackColor = $ColBorder
        }
        'TextBox' {
            $c.BackColor = $ColField
            $c.ForeColor = $ColText
            $c.BorderStyle = 'FixedSingle'
        }
        'ComboBox' {
            $c.BackColor = $ColField
            $c.ForeColor = $ColText
        }
        'CheckBox' {
            $c.BackColor = $ColBack
            $c.ForeColor = $ColText
        }
        'NumericUpDown' {
            $c.BackColor = $ColField
            $c.ForeColor = $ColText
        }
        'RadioButton' {
            $c.BackColor = $ColBack
            $c.ForeColor = $ColText
        }
        'Label' {
            $c.ForeColor = $ColText
        }
    }
}
$lblAdmin.ForeColor  = $ColMuted
$lblStats.ForeColor  = $ColMuted
$lblFooter.ForeColor = $ColMuted
$txtLog.BackColor = $ColField
$txtLog.ForeColor = $ColText

# Disabled controls get grey text so they read as unavailable (for example Relaunch when already elevated).
$ColDisabled = [System.Drawing.Color]::FromArgb(158, 170, 190)

# WinForms draws the text of a disabled flat button in the system grey and ignores ForeColor,
# so a disabled button is painted here: same background and border, text in $ColDisabled.
$DisabledButtonPaint = {
    param($s, $e)
    if ($s.Enabled) { return }
    $g = $e.Graphics
    $r = $s.ClientRectangle
    $g.Clear($ColBack)
    $pen = New-Object System.Drawing.Pen($ColBorder)
    $g.DrawRectangle($pen, 0, 0, $r.Width - 1, $r.Height - 1)
    $pen.Dispose()
    $flags = [System.Windows.Forms.TextFormatFlags]::HorizontalCenter -bor [System.Windows.Forms.TextFormatFlags]::VerticalCenter
    [System.Windows.Forms.TextRenderer]::DrawText($g, $s.Text, $s.Font, $r, $ColDisabled, $flags)
}
foreach ($c in $form.Controls) {
    if ($c -is [System.Windows.Forms.Button]) { $c.Add_Paint($DisabledButtonPaint) }
}

function Set-EnabledLook {
    foreach ($c in $form.Controls) {
        if ($c -is [System.Windows.Forms.ButtonBase] -or $c -is [System.Windows.Forms.TextBoxBase] -or
            $c -is [System.Windows.Forms.ComboBox] -or $c -is [System.Windows.Forms.NumericUpDown]) {
            $want = if ($c.Enabled) { $ColText } else { $ColDisabled }
            if ($c.ForeColor -ne $want) { $c.ForeColor = $want; $c.Invalidate() }
        }
    }
}
Set-EnabledLook

# ---------- start-up ----------

Initialize-Addresses
Initialize-Counters
$pnlCpu.Add_Paint({
    param($s, $e)
    Show-LineChart $e.Graphics $s.ClientRectangle 'CPU usage (%)' @(
        @{ Name = 'server process'; Data = $script:HistProc; Color = [System.Drawing.Color]::LightGreen },
        @{ Name = 'system total';   Data = $script:HistSys;  Color = [System.Drawing.Color]::LightSkyBlue }
    ) 100
})
$pnlNet.Add_Paint({
    param($s, $e)
    $peak = 0
    if ($script:HistNet.Count -gt 0) { $peak = ($script:HistNet | Measure-Object -Maximum).Maximum }
    $maxY = [Math]::Max(1, [Math]::Ceiling($peak * 1.2))
    $gaugeW = 124
    $w = $s.ClientRectangle.Width
    $h = $s.ClientRectangle.Height
    Show-LineChart $e.Graphics (New-Object System.Drawing.Rectangle(0, 0, ($w - $gaugeW), $h)) 'Throughput (MB/s)' @(
        @{ Name = 'sent'; Data = $script:HistNet; Color = [System.Drawing.Color]::Khaki }
    ) $maxY
    Show-Gauge $e.Graphics (New-Object System.Drawing.Rectangle(($w - $gaugeW), 0, $gaugeW, $h)) $script:LastMbps $maxY 'MB/s'
})
$pnlPing.Add_Paint({
    param($s, $e)
    $st = Get-PingStats
    $peak = 0
    if ($script:HistPing.Count -gt 0) { $peak = ($script:HistPing | Measure-Object -Maximum).Maximum }
    $maxY = [Math]::Max(1, [Math]::Ceiling($peak * 1.3))
    $title = 'Ping {0:N2} ms   jitter {1:N2} ms   avg {2:N2} ms   failed {3}' -f $st.Last, $st.Jitter, $st.Avg, $script:PingFails
    Show-LineChart $e.Graphics $s.ClientRectangle $title @(
        @{ Name = 'TCP connect'; Data = $script:HistPing; Color = [System.Drawing.Color]::Plum }
    ) $maxY
})
$pnlCores.Add_Paint({
    param($s, $e)
    Show-CoreChart $e.Graphics $s.ClientRectangle
})
if (Test-Admin) {
    $lblAdmin.Text = 'Administrator: yes - any address and HTTPS can be used.'
    $btnRelaunch.Enabled = $false
}
else {
    $lblAdmin.Text = 'Administrator: no - only HTTP on 127.0.0.1 works without a URL reservation.'
}
Update-View

if ($SelfTest) {
    # Start the server, check it over HTTP (and HTTPS when Administrator), stop it, and print the results.
    $results = @()
    try {
        Start-ServerCore '127.0.0.1' 8091 $DefaultRoot $false $null 16
        Start-Sleep -Milliseconds 300
        $results += 'http started: ' + (Test-Running)
        $results += 'health: ' + (Invoke-WebRequest -UseBasicParsing -Uri 'http://127.0.0.1:8091/health' -TimeoutSec 5).Content
        $results += 'index bytes: ' + (Invoke-WebRequest -UseBasicParsing -Uri 'http://127.0.0.1:8091/' -TimeoutSec 5).RawContentLength
        Stop-ServerCore
        $results += 'http stopped: ' + (-not (Test-Running))
    }
    catch { $results += 'http failed: ' + $_.Exception.Message }

    if (Test-Admin) {
        try {
            $cert = Get-TlsCertificate
            Start-ServerCore '127.0.0.1' 8443 $DefaultRoot $true $cert 16
            Start-Sleep -Milliseconds 300
            $results += 'https health: ' + (Get-HttpsText 'https://127.0.0.1:8443/health')
            Stop-ServerCore
            $results += 'https stopped: ' + (-not (Test-Running))
        }
        catch { $results += 'https failed: ' + $_.Exception.Message }
        finally { [System.Net.ServicePointManager]::ServerCertificateValidationCallback = $null; Stop-ServerCore }
    }
    else { $results += 'https: skipped (needs Administrator)' }

    $results += 'log lines queued: ' + $script:LogQueue.Count
    $results | ForEach-Object { Write-Output $_ }
    $form.Dispose()
    return
}

$timer.Start()
[void]$form.ShowDialog()
$timer.Dispose()
