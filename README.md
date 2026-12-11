# Web-Server Load Testing Tool

![Web-Server Load Testing Tool window](docs/screenshot.png)

A high-performance static web server for Windows with a graphical control panel. The server runs inside the window: choose the listen address, port and root folder, press **Start**, and watch requests, throughput, ping and CPU load live.

## Screenshots

| | |
|---|---|
| **The tool, stopped.** Settings, buttons and empty charts. | **The tool under load.** Live CPU, throughput with gauge, ping and per-core CPU while three downloads run at a 10 MB/s limit. |
| ![Stopped](docs/screenshot.png) | ![Under load](docs/under-load.png) |
| **The generated download page** (`index.html`) with links to the test files. | **About.** Name, version, features and author. |
| ![Download page](docs/index-page.png) | ![About](docs/about.png) |

## About

| | |
|---|---|
| **Name** | Web-Server Load Testing Tool |
| **Version** | 1.0.0 |
| **Author** | Markus Jupe |
| **Type** | Static web server with Windows Forms GUI (single PowerShell script) |
| **Runs on** | Windows 10 / 11 with Windows PowerShell 5.1 (`powershell.exe`) or PowerShell 7 (`pwsh`) |
| **Uses** | `System.Net.HttpListener`, runspace pool workers, WinForms, `netsh http` for HTTPS bindings |
| **Script** | `web-server-load-testing-tool.ps1` |

## Features

- **Serves static files** from any folder, with `index.html` for directory requests.
- **Multi-CPU:** request handling runs on a pool of worker runspaces. The default is 4 workers per logical CPU (up to 256); change it with the *Workers* setting.
- **Caching:** files up to 8 MB are cached in memory and revalidated by last-write time; larger files are streamed.
- **HTTP or HTTPS (TLS):** use a self-signed certificate created automatically, or your own `.pfx` file. The certificate can be saved as `.cer` for trust.
- **Live charts:** server and system CPU, throughput in MB/s with a gauge for the current rate, ping (TCP connect time to the server's own port) with jitter, and CPU usage for each logical core.
- **Realtime Limiter:** an optional cap in MB/s for all downloads together (0 = unlimited). It can be changed while the server runs.
- **Log on/off:** the request log can be hidden with "Show log". The server keeps running either way.
- **Request log:** one line per request with method, status and path.
- **Prepare files:** creates random-data test files (1, 10, 100 and 1000 MB) in `www\bandwidth`, so compression cannot shorten transfers, and writes `www\index.html` with a download link for each file.
- **Dark blue theme:** the window, the download page and the About dialog share one colour scheme. Disabled controls are shown in grey.
- **Administrator relaunch:** one button restarts the window elevated when a bind address or HTTPS needs it.

## Endpoints

| Path | Response |
|---|---|
| `/health` | `{"status":"ok"}` |
| `/stats` | JSON with request count, error count and uptime |
| any other path | a file from the root folder (`index.html` for folders), or 404 |

Only `GET` and `HEAD` are accepted; other methods return 405.

## Quick start

```powershell
powershell -ExecutionPolicy Bypass -File .\web-server-load-testing-tool.ps1
```

1. Choose **Listen on** (`127.0.0.1` works without Administrator rights).
2. Set the **Port** (default 8080) and the **Root folder** (default `www`).
3. Optional: press **Prepare files (Bandwidth files and index.html)** to create the test files and the download page.
4. Press **Start**, then **Open download page**.

Closing the window stops the server.

## HTTPS

Tick **Use HTTPS (TLS)** and choose a certificate:

- **Self-signed (created automatically):** created once for `localhost` and this computer's name, then reused.
- **PFX file:** pick the file and enter its password.

HTTPS needs Administrator rights, because the certificate is bound to the port with `netsh http add sslcert`. Browsers warn about a self-signed certificate until you install the saved `certs\web-server.cer` in *Trusted Root Certification Authorities*.

## Listening on other addresses

Addresses other than `127.0.0.1` need Administrator rights, or a one-time URL reservation in an Administrator shell:

```
netsh http add urlacl url=http://IP-ADDRESS:8080/ user=DOMAIN\USER
```

## Bandwidth test files

Press **Prepare files (Bandwidth files and index.html)**. The files are written to `www\bandwidth\` as `1mb.bin`, `10mb.bin`, `100mb.bin` and `1000mb.bin`, and `www\index.html` is created with a download link for each one. The bandwidth files are not committed to git (see `.gitignore`); `index.html` is.

## Folder layout

```
web-server-load-testing-tool.ps1   the server and its window (the only script)
www/                 default root folder; index.html is the download page
www/bandwidth/       generated test files (ignored by git)
certs/               exported certificates (ignored by git)
docs/                screenshots for this README
```

## Requirements and limits

- Works in Windows PowerShell 5.1 and in PowerShell 7 on Windows. Run it with `pwsh -File .\web-server-load-testing-tool.ps1` for PowerShell 7.
- HTTPS and the Administrator relaunch are the parts least covered by testing so far.
- The server runs in the window's process, so it stops when the window closes.
- Written for a single machine; there is no authentication, so only publish what you intend to share.
