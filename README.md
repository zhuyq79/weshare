# Home Fileshare

LAN photo and video server for iPhone (Safari / PWA) and future native iOS apps. Per-user folders with read/write ACLs, fast parallel uploads, and streaming downloads.

## Features

- Web UI for iPhone Safari (Add to Home Screen supported)
- JWT login; admin-managed users and folder grants
- TFTP-like semantics: authenticated upload (PUT) and download (GET) per assigned folder
- Simple upload for small files; **parallel chunked upload** for large videos (8 MiB chunks, up to 6 parallel connections)
- Windows-friendly: firewall script, optional scheduled-task service

## Quick start (Windows, no Python needed)

1. Download `weshare.exe` (or build it, see below) and put it in a folder of its own, e.g. `C:\WeShare`.
2. Double-click `weshare.exe`. The admin window opens. On the very first start it creates
   `config.yaml`, `data\` and `certs\` next to the exe and shows the generated **admin password**
   in a yellow banner. Copy it, then press **I saved it**.
3. Go to **Server Control** and press **Start**. Click **Open firewall** once (UAC prompt) so phones
   on the LAN can reach the PC.
4. On your iPhone/iPad/Mac, install the WeShare app and let it find the server, or open the HTTPS
   address shown in the **Connection** tab in Safari and sign in as `admin` with the generated password.
5. Optional: **Install autostart** in Server Control registers a scheduled task that runs
   `weshare.exe --serve` at boot, even before anyone logs in.

Everything the server owns lives next to the exe (`config.yaml`, `data\files` for the shared
files, `data\fileshare.db`, `data\jwt_secret`, `certs\`). Copy the folder to move the install;
back it up to keep users and files. You can point `data_root` at another drive in **Settings**.

Full walkthrough with screenshots-in-words: **[DEPLOY.md](DEPLOY.md)**.

### Command line

```bat
weshare.exe --serve                 rem headless server, config next to the exe
weshare.exe --serve --home D:\WS    rem use another folder for config/data/certs
weshare.exe --serve --port 9443     rem override the port from config.yaml
```

`WESHARE_HOME` in the environment does the same as `--home`.

### Build `weshare.exe` yourself

On a Windows PC with Python 3.10+ installed:

```powershell
powershell -ExecutionPolicy Bypass -File scripts\build_exe.ps1
```

This creates a `venv`, installs `requirements.txt` + `admin_app\requirements-admin.txt`, runs
PyInstaller with `build.spec`, and writes `dist\weshare.exe` (one file: GUI + server + web UI +
helper scripts). `scripts\make_deploy_zip.ps1` wraps it with a quick-start note.

## Running from source (developers)

```bat
run_admin.bat     rem GUI + embedded server, same as weshare.exe
run_server.bat    rem headless server only (python -m server)
```

Both create a local `venv` on first use. The repo root is the home folder, so `config.yaml`,
`data\` and `certs\` appear there (all gitignored).

## Admin app

A point-and-click control panel. Tabs:

- **Connection** — the first-run admin password banner, the LAN URL (large, copyable) and all network addresses.
- **Settings** — `data_root` (folder picker), `host`, `port`, **Use HTTPS**, session length, registration, chunk sizes, IP allowlist, CORS. Saves to `config.yaml`. The session secret is managed by the server; **Reset…** regenerates it, which signs everyone out.
- **Users** — add/delete users, change passwords, promote/demote admins. Works even when the server is stopped (writes directly to SQLite).
- **Grants** — give each user a logical path mapped to a physical folder, with Read/Write checkboxes.
- **Server Control** — Start/Stop/Restart the embedded server, live logs (the TLS fingerprint is printed there), open the firewall, install/uninstall autostart, open the data folder or `config.yaml`.

## Admin: second user and folder

After login as admin, use API or curl from a PC:

```powershell
$token = (Invoke-RestMethod -Uri http://127.0.0.1:8443/api/v1/auth/login -Method Post -ContentType "application/json" -Body '{"username":"admin","password":"changeme"}').access_token
$h = @{ Authorization = "Bearer $token" }

Invoke-RestMethod -Uri http://127.0.0.1:8443/api/v1/admin/users -Method Post -Headers $h -ContentType "application/json" -Body '{"username":"alice","password":"secret123","is_admin":false}'

# Create folder on disk, then grant
New-Item -ItemType Directory -Force -Path D:\FileShareData\alice
Invoke-RestMethod -Uri http://127.0.0.1:8443/api/v1/admin/grants -Method Put -Headers $h -ContentType "application/json" -Body (@{
  username = "alice"
  logical_path = "/alice"
  physical_path = "D:\FileShareData\alice"
  can_read = $true
  can_write = $true
} | ConvertTo-Json)
```

`logical_path` is what users see in the app; `physical_path` must live under `data_root`.

## API overview

| Method | Path | Description |
|--------|------|-------------|
| GET | `/api/v1/server-info` | Version, features, TLS fingerprint (no auth) |
| POST | `/api/v1/auth/login` | Login (returns access + refresh token) |
| POST | `/api/v1/auth/refresh` | Rotate refresh token, new access token |
| POST | `/api/v1/auth/logout` | Revoke refresh token |
| POST | `/api/v1/auth/register` | Register (if enabled) |
| GET | `/api/v1/auth/me` | Current user + roots |
| GET | `/api/v1/files?path=` | List directory |
| GET | `/api/v1/files/stat?path=&hash=1` | Entry metadata, optional SHA-256 |
| GET | `/api/v1/files/thumbnail?path=&size=` | JPEG thumbnail (HEIC supported) |
| GET | `/api/v1/files/download?path=` | Download file (Range supported) |
| POST | `/api/v1/files/upload?path=` | Simple upload |
| POST | `/api/v1/files/uploads` | Start parallel upload (chunk_size, if_exists) |
| GET | `/api/v1/files/uploads/{id}` | Upload status for resume |
| PUT | `/api/v1/files/uploads/{id}/parts/{n}` | Upload part |
| POST | `/api/v1/files/uploads/{id}/complete` | Finish upload (optional sha256) |
| DELETE | `/api/v1/files/uploads/{id}` | Abort upload |
| POST | `/api/v1/files/move` | Move / rename |
| DELETE | `/api/v1/files?path=` | Delete file/folder |
| POST | `/api/v1/files/mkdir?path=` | Create folder |

Admin: `/api/v1/admin/users`, `/api/v1/admin/grants`.

The server advertises itself over Bonjour as `_weshare._tcp` and prints its TLS certificate fingerprint at startup; see `docs/IOS_CLIENT.md` for how a native app pairs with it.

Full spec: run `venv\Scripts\python scripts\export_openapi.py` → `docs/openapi.yaml`.

Native iOS notes: [docs/IOS_CLIENT.md](docs/IOS_CLIENT.md).

## Maximum transfer speed

- Connect the Windows PC to the router with **Ethernet (Gigabit+)**.
- Use iPhone **5 GHz Wi‑Fi** close to the AP.
- Exclude `data_root` from real-time antivirus scanning.
- Do not enable NTFS compression on the share folder.
- Tune in `config.yaml`: `chunk_size_mb` (8–16), `max_parallel_parts` (4–6).
- Large videos use parallel upload automatically in the web UI.

## Run at boot (Windows scheduled task)

Press **Install autostart** in the admin app, or as Administrator:

```powershell
.\scripts\install_service.ps1 -Port 8443 -InstallDir C:\WeShare
```

The task runs `weshare.exe --serve --home C:\WeShare --port 8443` as SYSTEM at startup.
Remove it with `.\scripts\uninstall_service.ps1`. Developers can pass
`-Exe <python.exe> -ExeArgs "-m server"` to run from source instead.

## HTTPS (iPhone "Save to Photos")

Saving photos/videos straight into the iPhone **Photos** app goes through the
iOS Share Sheet, which browsers expose **only over HTTPS** (a secure context).
Enable it with the **Use HTTPS** switch in the admin app, or set
`use_https: true` in `config.yaml`. A self-signed certificate covering the PC's
LAN IPs is generated automatically on first start.

On the iPhone, open `https://<PC-LAN-IP>:8443` and trust the certificate once
(**Settings → General → VPN & Device Management**, then **Certificate Trust
Settings**). Full walkthrough: **[DEPLOY.md](DEPLOY.md)**.

Without HTTPS the app still works — the "Get" button just downloads into the
Files app instead of offering one-tap "Save to Photos".

## Security

- Change the default admin password before use.
- The token signing secret lives in `data/jwt_secret` (auto-generated, random, never in `config.yaml`). Back up `data/` if you want sessions to survive a reinstall; delete the file to force every user to log in again.
- Use `ip_allowlist` in config to limit to LAN subnets.
- Do not port-forward to the internet without VPN (e.g. Tailscale).
- HTTP is acceptable on a trusted LAN; enable `use_https` for stricter setups
  (and for iPhone "Save to Photos").

## Project layout

```
weshare/
  weshare.py       # Entry point: GUI by default, --serve for the headless server
  build.spec       # PyInstaller spec for the single weshare.exe
  server/          # FastAPI backend (paths.py = home/bundle dirs, bootstrap.py = first start)
  admin_app/       # customtkinter admin GUI
  web/             # Safari PWA client (bundled into the exe)
  scripts/         # build_exe, firewall, autostart, OpenAPI export (bundled into the exe)
  apple/           # iOS / macOS client (SwiftUI)
  docs/            # OpenAPI + iOS guide
  config.yaml      # Generated on first start (gitignored)
  data/, certs/    # Generated on first start (gitignored)
```

## License

Private / home use.
