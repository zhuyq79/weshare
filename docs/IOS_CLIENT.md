# Native iOS / macOS client guide

The server exposes a typed REST API (OpenAPI in [openapi.yaml](openapi.yaml)).
Every response has a schema, so you can generate models with Apple's
[swift-openapi-generator](https://github.com/apple/swift-openapi-generator)
or hand-wire `URLSession`.

Base URL: `https://<server>:8443/api/v1`

## 1. Discovery and pairing

### Bonjour

The server advertises `_weshare._tcp.local.` (configurable via
`bonjour_enabled` / `bonjour_name`). TXT record keys:

| Key | Value |
|-----|-------|
| `api` | API version, e.g. `1.1` |
| `https` | `1` or `0` |
| `path` | `/api/v1` |
| `fp` | lowercase hex SHA-256 of the TLS certificate (no colons), when HTTPS is on |

Use `NWBrowser(for: .bonjour(type: "_weshare._tcp", domain: nil), using: .tcp)`.
Add to `Info.plist`:

```xml
<key>NSBonjourServices</key>
<array><string>_weshare._tcp</string></array>
<key>NSLocalNetworkUsageDescription</key>
<string>Finds your home file server on the local network.</string>
```

Always keep a manual "enter address" fallback.

### Certificate pinning (TOFU)

The server uses a self-signed certificate whose SAN lists the LAN IPs at the
time it was generated, so hostname verification will fail after a DHCP change.
Do not install a profile on the device; pin the certificate instead:

1. On first pairing call `GET /server-info` (unauthenticated). It returns
   `cert_fingerprint_sha256` as `AA:BB:...` plus `api_features`,
   `chunk_size`, `min_chunk_size`, `max_parallel_parts`, `thumbnail_sizes`.
2. Show the fingerprint to the user (the server prints the same value at
   startup) and store it in the Keychain with the server address.
3. In `urlSession(_:didReceive:completionHandler:)` compute the SHA-256 of
   `SecCertificateCopyData(leaf)` and compare against the stored value.
   Accept with `.useCredential` only on a match; otherwise `.cancelAuthenticationChallenge`.
4. If a Bonjour result's `fp` does not match the stored one, treat it as a
   different server.

## 2. Authentication

```
POST /auth/login  {"username","password"}
-> { access_token, token_type: "bearer", expires_in, refresh_token, username, is_admin }
```

- Send `Authorization: Bearer <access_token>` on every request.
- `expires_in` is seconds (default 24 h). Before it lapses, or on any `401`:

```
POST /auth/refresh  {"refresh_token"}
-> same TokenResponse with a NEW refresh_token
```

  The old refresh token is revoked immediately (rotation). Persist the new
  one atomically; if two requests race, the loser gets `401` and must fall
  back to the password prompt.
- `POST /auth/logout {"refresh_token"}` revokes it (requires access token).
- Refresh tokens live `refresh_token_expire_days` (default 90).
- Store both tokens in the Keychain, never in `UserDefaults`.
- `GET /auth/me` returns `roots[]` (`logical_path`, `can_read`, `can_write`).

## 3. Browsing

| Intent | Call | Notes |
|--------|------|-------|
| List | `GET /files?path=/photos` | `entries[]`, `can_write` |
| Metadata | `GET /files/stat?path=...&hash=1` | `hash=1` adds `sha256` (slow on big files) |
| Thumbnail | `GET /files/thumbnail?path=...&size=256` | JPEG, EXIF-rotated; `size` snaps up to a configured size. 415 for non-images |
| Download | `GET /files/download?path=...` | Correct `Content-Type`; supports `Range` (206) so `AVPlayer` can stream `.mov` |
| New folder | `POST /files/mkdir?path=/photos/2024` | |
| Move/rename | `POST /files/move {"src","dst"}` | `dst` is the full new path; 409 if it exists |
| Delete | `DELETE /files?path=...` | |

`FileEntry.modified` is UTC ISO 8601 with a `Z` suffix; parse with
`ISO8601DateFormatter`. `type` is one of `file | directory | image | video`.

Thumbnail grid: use `size=256` for cells, `512` for the detail header, and
cache by `path + modified` in `NSCache` / on disk. Never fetch the original
for a grid cell.

Saving to Photos: `URLSessionDownloadTask` then
`PHPhotoLibrary.shared().performChanges { PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: url, options: nil) }`
(`.video` for movies, `.pairedVideo` for Live Photo clips).

## 4. Uploading

### Small files (one chunk or less)

`POST /files/upload?path=/photos` as `multipart/form-data`, field `file`.
Safe to run from a background `URLSession` with `uploadTask(with:fromFile:)`.

### Large files: resumable multipart

```
POST /files/uploads
{ "path": "/photos", "filename": "clip.mov", "total_size": 123456789,
  "chunk_size": 4194304, "if_exists": "rename" }
-> { upload_id, chunk_size, total_parts, unknown_size, max_parallel_parts, expires_at, skipped, path }
```

- `chunk_size` is a request; the server clamps it to `[min_chunk_size, chunk_size]`
  from `/server-info` and returns the effective value. Always use the returned one.
  A native client should request 4-8 MiB on Wi-Fi; the 1 MiB mobile default
  exists for Safari.
- `if_exists`: `rename` (default, `clip (1).mov`), `skip` (returns
  `skipped: true` with the existing `path` and no `upload_id`), or `replace`.
- Part `n` covers bytes `[(n-1)*chunk_size, n*chunk_size)`; the last part is
  whatever remains. Sizes are validated exactly; a mismatch is `400`.

```
PUT /files/uploads/{upload_id}/parts/{n}      body: raw bytes, Content-Type: application/octet-stream
-> { part_number, parts_received, complete }
```

Run up to `max_parallel_parts` workers in a `TaskGroup`; parts may arrive in
any order. For background `URLSession`, write each chunk to a temp file and use
`uploadTask(with:fromFile:)`.

Resume after an interruption:

```
GET /files/uploads/{upload_id}  -> { parts_received: [...], expires_at, ... }
```

Upload only the missing part numbers. Sessions expire after
`upload_session_expire_hours` (24 h) and return `410` afterwards; start over.

Finish:

```
POST /files/uploads/{upload_id}/complete
{ "sha256": "<hex of whole file>" }        // optional but recommended
-> { path, size, name, sha256 }
```

On a checksum mismatch the server answers `400`, keeps the session active,
and you can re-PUT the suspect parts and call complete again. Compute the
hash with `CryptoKit.SHA256` while reading the file for chunking so it costs
nothing extra.

Cancel: `DELETE /files/uploads/{upload_id}`.

### Camera roll export tips

- Use `PHAssetResource` to get the original (HEIC + paired `.mov` for Live
  Photos) rather than a re-encoded JPEG from `PHImageManager`.
- Keep `resource.originalFilename`; the server renames on collision.
- Before uploading, `GET /files/stat` (or use `if_exists: "skip"`) to make a
  "back up new photos" feature idempotent.

### Filenames

The server stores on NTFS and rejects names Windows cannot handle with `400`:
`< > : " / \ | ? *`, control characters, trailing `.` or space, and reserved
names (`CON`, `NUL`, `COM1`, ...). Sanitize client-side the same way so the
user sees the problem before the transfer starts.

## 5. Error handling

All errors are `{"detail": "..."}`. Notable codes:

| Code | Meaning |
|------|---------|
| 401 | Access token invalid/expired: refresh, then retry once |
| 403 | No grant / reserved path |
| 404 | Not found (also unknown `upload_id`) |
| 409 | Move destination exists |
| 410 | Upload session completed, aborted, or expired |
| 415 | Thumbnail requested for a non-image |
| 422 | Image could not be decoded for thumbnailing / request validation |

## 6. Suggested Swift structure

- `WeShareKit` (Swift package shared by the iOS and macOS targets)
  - `ServerDiscovery`: `NWBrowser` + manual entry
  - `PinnedSession`: `URLSession` delegate doing fingerprint pinning
  - `AuthStore`: Keychain-backed tokens, refresh-on-401 with single-flight
  - `APIClient`: generated from `openapi.yaml`
  - `Uploader`: chunking, `TaskGroup` parallelism, resume, SHA-256
  - `ThumbnailCache`
- App targets: SwiftUI, `PhotosPicker` / `PHPickerViewController` on iOS,
  Finder drag-and-drop on macOS.

## Regenerating the OpenAPI spec

```bat
venv\Scripts\python scripts\export_openapi.py
```

Writes `docs/openapi.json` and `docs/openapi.yaml`.
