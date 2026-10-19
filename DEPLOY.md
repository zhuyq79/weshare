# Deploy WeShare on a Windows PC

Run the server on an always-on Windows PC so phones and Macs on the LAN can
upload and download photos. The recommended path is the single
`weshare.exe`; running from source is covered in the appendix.

## What you need

| Item | Notes |
|------|--------|
| Windows 10/11 PC | Always-on or on when you transfer files |
| `weshare.exe` | From a release, or built with `scripts\build_exe.ps1` on any Windows PC with Python |
| Same Wi‑Fi as the phone | PC and phone on the same home network |
| Admin (recommended) | Only for the firewall rule and autostart; the app itself does not need admin |

## 1. Put the exe in its own folder

```
C:\WeShare\weshare.exe
```

Everything the server creates goes next to it:

```
C:\WeShare\
  weshare.exe
  config.yaml          settings (generated on first start)
  data\files\          shared photos/videos (default data_root)
  data\fileshare.db    users and grants
  data\jwt_secret      session signing secret
  certs\               self-signed TLS certificate
```

To store files on a different drive, change `data_root` in the admin app's
Settings tab (e.g. `D:\FileShareData`) and restart the server.

## 2. First start

Double-click `weshare.exe`. The admin window opens and the **Connection** tab
shows a yellow banner:

```
First start: an admin account was created for you.
Username: admin     Password: Zozobvfw6Cva
```

Copy the password somewhere safe, then press **I saved it**. The same password
is in `config.yaml` as `bootstrap_admin_password`; it is only used to create
the very first user, so change it later under **Users** without worrying about
the file.

## 3. Start the server

**Server Control → Start.** The log shows the home folder, the HTTPS address
and the TLS fingerprint:

```
WeShare home: C:\WeShare
HTTPS enabled on https://0.0.0.0:8443
TLS certificate SHA-256 fingerprint: 3D:E7:B7:...
```

That fingerprint is what the iOS/macOS app asks you to confirm when pairing.

Headless alternatives (no window):

```bat
weshare.exe --serve
weshare.exe --serve --home D:\WeShareHome --port 9443
```

## 4. Find the LAN IP (for iPhone)

On the server PC:

```bat
ipconfig
```

Use the **IPv4 Address** on **Wi-Fi** or **Ethernet** — usually `192.168.x.x` or `10.x.x.x`.

Avoid addresses on virtual adapters (WSL, VMware, Hyper-V) such as `172.31.x.x` unless that is your real LAN NIC.

**On iPhone (Safari):**

```
http://<IPv4-from-ipconfig>:8443
```

Example: `http://192.168.1.50:8443`

Optional: **Add to Home Screen** for a quick app icon.

## 5. Firewall (admin required on that PC)

If iPhone shows **connection refused** but `127.0.0.1` works on the PC, the server is fine — Windows is blocking inbound port 8443.

Easiest: **Server Control → Open firewall** in the admin app (UAC prompt). It
opens TCP 8443 and UDP 5353 (Bonjour discovery for the iOS/macOS app).

From the source checkout, in PowerShell as Administrator:

```powershell
Set-ExecutionPolicy -Scope Process Bypass -Force
.\scripts\open_firewall.ps1 -Port 8443
```

Or one line (TCP only):

```powershell
New-NetFirewallRule -DisplayName "Home Fileshare" -Direction Inbound -Protocol TCP -LocalPort 8443 -Action Allow -Profile Private,Domain
```

Ensure the network is set to **Private** (Settings → Network → Wi‑Fi/Ethernet → Private network).

### No admin on that PC either?

- Ask IT to allow inbound **TCP 8443** on Private profile, or
- Temporarily test with Windows Firewall off (only on a trusted home LAN, not recommended long-term), or
- Use another PC/user account that can add the rule once.

## 6. Add users and folders (admin account)

After login as `admin`, from **another machine on the LAN** or on the server PC (PowerShell):

```powershell
$base = "http://192.168.1.50:8443"   # server PC IP
$login = Invoke-RestMethod -Uri "$base/api/v1/auth/login" -Method Post `
  -ContentType "application/json" `
  -Body '{"username":"admin","password":"YOUR_ADMIN_PASSWORD"}'
$h = @{ Authorization = "Bearer $($login.access_token)" }

# New user
Invoke-RestMethod -Uri "$base/api/v1/admin/users" -Method Post -Headers $h `
  -ContentType "application/json" `
  -Body '{"username":"alice","password":"alice-secret","is_admin":false}'

# Folder on disk + grant
New-Item -ItemType Directory -Force -Path "D:\FileShareData\alice"
Invoke-RestMethod -Uri "$base/api/v1/admin/grants" -Method Put -Headers $h `
  -ContentType "application/json" `
  -Body (@{
    username = "alice"
    logical_path = "/alice"
    physical_path = "D:\FileShareData\alice"
    can_read = $true
    can_write = $true
  } | ConvertTo-Json)
```

Alice opens the same URL, logs in, and sees `/alice` for upload/download.

## 7. Run at boot

**With admin:** press **Install autostart** in Server Control (UAC prompt), or
in an Administrator PowerShell:

```powershell
cd C:\WeShare
.\scripts\install_service.ps1 -Port 8443 -InstallDir C:\WeShare
```

This registers a scheduled task running `weshare.exe --serve --home C:\WeShare
--port 8443` as SYSTEM at startup. Remove it with
`.\scripts\uninstall_service.ps1`. (The scripts are also inside the exe; the
admin app uses those copies.)

**Without admin:** create a shortcut to `weshare.exe` with target
`C:\WeShare\weshare.exe --serve`, then Win+R → `shell:startup` → paste it. It
starts when you log in.

## 9. Verify checklist

| Step | OK? |
|------|-----|
| Server Control shows the server running, no errors in the log | |
| PC browser: `http://127.0.0.1:8443` login works | |
| `netstat -ano \| findstr 8443` shows `0.0.0.0:8443` | |
| iPhone: `http://<LAN-IP>:8443` loads login page | |
| Upload a photo from iPhone | |
| Download it back | |

## 10. Troubleshooting

| Symptom | Fix |
|---------|-----|
| `127.0.0.1` works, iPhone refused | Firewall rule (section 5) or wrong IP (section 4) |
| `172.31.x.x` does not work | That is often not your Wi‑Fi IP — use `ipconfig` Wi‑Fi IPv4 |
| Windows SmartScreen blocks the exe | More info → Run anyway (the exe is unsigned) |
| Port in use | `netstat -ano \| findstr 8443` then `taskkill /PID <pid> /F` |
| Slow uploads | PC on Ethernet, iPhone on 5 GHz; exclude `data_root` from antivirus scan |

## 11. Files to back up

The whole folder next to `weshare.exe`:

- `config.yaml` (settings)
- `data\fileshare.db` (users & grants)
- `data\jwt_secret` (token signing secret; losing it only signs users out)
- `data\files\` (or your `data_root`) — actual photos/videos

## Enable HTTPS (required for iPhone "Save to Photos")

iOS only lets a web page hand a photo/video to the **Photos** app through the
native Share Sheet (the Web Share API), and that API is available **only over
HTTPS**. On plain `http://` the app falls back to downloading into the Files
app. Turn on HTTPS to get one-tap **Save to Photos** (and to save videos).

### 1. Turn it on

Either flip the **Use HTTPS** switch in the admin app (Settings tab), or edit
`config.yaml`:

```yaml
use_https: true
tls_cert_file: "certs/server.crt"
tls_key_file: "certs/server.key"
```

On the next start, a self-signed certificate covering this PC's LAN IPs is
generated automatically into `certs\`.

The server now serves `https://<LAN-IP>:8443` (same port; the firewall rule
from section 5 still applies).

### 2. Trust the certificate on iPhone

Because the cert is self-signed, Safari shows a privacy warning the first time:

- **Quick path:** open `https://<LAN-IP>:8443`, tap **Show Details → visit this
  website**. The page is now a secure context, so **Save to Photos** works.
- **Clean path (no warnings):** install and trust the cert:
  1. Send `certs/server.crt` to the iPhone (AirDrop / email) and open it.
  2. **Settings → General → VPN & Device Management** → install the profile.
  3. **Settings → General → About → Certificate Trust Settings** → enable full
     trust for **Home Fileshare**.

### Notes

- The cert embeds the PC's current LAN IP. If that IP changes, delete
  `certs\server.crt` and `certs\server.key` and restart; then re-trust on the
  iPhone. The native app pins the fingerprint instead, so it needs re-pairing
  after a regeneration but never a profile.
- The certificate is valid for 800 days (iOS rejects longer); regenerate before
  it expires.
- `certs/` is git-ignored — the private key stays on the machine.

## Quick reference

```
1. C:\WeShare\weshare.exe  → double-click, save the admin password
2. Server Control → Start, Open firewall
3. Phone: WeShare app (auto-discovers) or https://<server-LAN-IPv4>:8443
```

## Appendix: run from source

With Python 3.10+ and the repository checked out:

```bat
run_admin.bat      rem GUI + embedded server (python weshare.py)
run_server.bat     rem headless (python -m server)
```

The repo root acts as the home folder, so `config.yaml`, `data\` and `certs\`
are created there on first start. Build the exe with
`powershell -ExecutionPolicy Bypass -File scripts\build_exe.ps1`.

iPhone URL: `http://<server-LAN-IPv4>:8443` (or `https://…` when `use_https` is on)

More detail: [README.md](README.md) · iOS/macOS app: [apple/README.md](apple/README.md) · API: [docs/IOS_CLIENT.md](docs/IOS_CLIENT.md)
