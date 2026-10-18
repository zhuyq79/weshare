from __future__ import annotations

from fastapi import APIRouter, Depends, File, HTTPException, Query, Request, UploadFile
from fastapi.responses import FileResponse
from starlette.concurrency import run_in_threadpool

from server import multipart as mp
from server import storage, thumbnails
from server.acl import PathAccessError, list_accessible_roots
from server.auth import (
    access_token_ttl_seconds,
    authenticate_user,
    create_access_token,
    get_current_user,
    hash_password,
    issue_refresh_token,
    revoke_refresh_token,
    rotate_refresh_token,
)
from server.config import get_settings
from server.database import db_cursor
from server.models import User
from server.schemas import (
    CompleteUploadRequest,
    DirectoryListing,
    InitiateUploadRequest,
    LoginRequest,
    LogoutRequest,
    MeResponse,
    MkdirResponse,
    MoveRequest,
    MoveResponse,
    OkResponse,
    PartResponse,
    RefreshRequest,
    RegisterRequest,
    ServerInfo,
    StatResponse,
    TokenResponse,
    UploadInitResponse,
    UploadResult,
    UploadStatusResponse,
)

router = APIRouter(prefix="/api/v1")

API_VERSION = "1.1"
API_FEATURES = [
    "refresh-token",
    "multipart-chunk-negotiation",
    "multipart-sha256",
    "multipart-abort",
    "multipart-if-exists",
    "thumbnails",
    "stat",
    "move",
    "range-download",
]


def _http(e: PathAccessError) -> HTTPException:
    return HTTPException(e.status_code, e.message)


# --- Discovery --------------------------------------------------------------


@router.get("/health")
def health():
    return {"status": "ok"}


@router.get("/server-info", response_model=ServerInfo, tags=["discovery"])
def server_info(request: Request):
    """Unauthenticated metadata for pairing: version, features, TLS fingerprint."""
    from server.tls import cert_fingerprint_sha256

    s = get_settings()
    fp = cert_fingerprint_sha256(s) if s.use_https else None
    return ServerInfo(
        name=request.app.title,
        version=request.app.version,
        api_version=API_VERSION,
        https=s.use_https,
        cert_fingerprint_sha256=fp,
        chunk_size=s.chunk_size_bytes,
        min_chunk_size=s.min_chunk_size_bytes,
        max_parallel_parts=s.max_parallel_parts,
        thumbnail_sizes=sorted(s.thumbnail_sizes),
        api_features=API_FEATURES,
    )


# --- Auth -------------------------------------------------------------------


def _token_response(user: User, *, with_refresh: bool) -> TokenResponse:
    return TokenResponse(
        access_token=create_access_token(user.id, user.username, user.is_admin),
        expires_in=access_token_ttl_seconds(),
        refresh_token=issue_refresh_token(user.id) if with_refresh else None,
        username=user.username,
        is_admin=user.is_admin,
    )


@router.post("/auth/login", response_model=TokenResponse, tags=["auth"])
def login(body: LoginRequest):
    user = authenticate_user(body.username, body.password)
    if not user:
        raise HTTPException(401, "Invalid username or password")
    return _token_response(user, with_refresh=True)


@router.post("/auth/register", response_model=TokenResponse, tags=["auth"])
def register(body: RegisterRequest):
    settings = get_settings()
    if not settings.allow_public_registration:
        raise HTTPException(403, "Registration is disabled")

    with db_cursor() as cur:
        cur.execute(
            "SELECT id FROM users WHERE username = ? COLLATE NOCASE", (body.username,)
        )
        if cur.fetchone():
            raise HTTPException(400, "Username already exists")
        cur.execute(
            "INSERT INTO users (username, password_hash, is_admin) VALUES (?, ?, 0)",
            (body.username, hash_password(body.password)),
        )
        uid = cur.lastrowid

    user = User(id=uid, username=body.username, password_hash="", is_admin=False)
    return _token_response(user, with_refresh=True)


@router.post("/auth/refresh", response_model=TokenResponse, tags=["auth"])
def refresh(body: RefreshRequest):
    """Exchange a refresh token for a new access token. The refresh token is rotated."""
    user, new_refresh = rotate_refresh_token(body.refresh_token)
    return TokenResponse(
        access_token=create_access_token(user.id, user.username, user.is_admin),
        expires_in=access_token_ttl_seconds(),
        refresh_token=new_refresh,
        username=user.username,
        is_admin=user.is_admin,
    )


@router.post("/auth/logout", response_model=OkResponse, tags=["auth"])
def logout(body: LogoutRequest, _: User = Depends(get_current_user)):
    if body.refresh_token:
        revoke_refresh_token(body.refresh_token)
    return OkResponse()


@router.get("/auth/me", response_model=MeResponse, tags=["auth"])
def me(user: User = Depends(get_current_user)):
    return MeResponse(
        id=user.id,
        username=user.username,
        is_admin=user.is_admin,
        roots=list_accessible_roots(user),
    )


# --- Files ------------------------------------------------------------------


@router.get("/files", response_model=DirectoryListing, tags=["files"])
def list_files(path: str = "/", user: User = Depends(get_current_user)):
    try:
        return storage.list_directory(user, path)
    except PathAccessError as e:
        raise _http(e) from e


@router.get("/files/stat", response_model=StatResponse, tags=["files"])
def stat_file(
    path: str,
    hash: bool = Query(default=False, description="Compute SHA-256 (slow for large files)"),
    user: User = Depends(get_current_user),
):
    try:
        return storage.stat_path(user, path, with_hash=hash)
    except PathAccessError as e:
        raise _http(e) from e


@router.get("/files/download", tags=["files"])
def download_file(path: str, user: User = Depends(get_current_user)):
    """Stream a file. Supports HTTP Range requests (206) for media playback."""
    try:
        resolved = storage.get_download_path(user, path)
    except PathAccessError as e:
        raise _http(e) from e

    name = resolved.physical_path.name
    return FileResponse(
        path=resolved.physical_path,
        filename=name,
        media_type=storage.guess_mime(name) or "application/octet-stream",
        headers={"Accept-Ranges": "bytes"},
    )


@router.get("/files/thumbnail", tags=["files"])
async def thumbnail(
    path: str,
    size: int = Query(default=256, ge=16, le=4096),
    user: User = Depends(get_current_user),
):
    """JPEG thumbnail for an image (incl. HEIC). ``size`` snaps to a configured size."""
    try:
        thumb = await run_in_threadpool(thumbnails.get_thumbnail, user, path, size)
    except PathAccessError as e:
        raise _http(e) from e
    return FileResponse(
        path=thumb,
        media_type="image/jpeg",
        headers={"Cache-Control": "private, max-age=86400"},
    )


@router.post("/files/upload", response_model=UploadResult, tags=["files"])
async def upload_simple(
    path: str,
    file: UploadFile = File(...),
    user: User = Depends(get_current_user),
):
    try:
        return await storage.save_upload(user, path, file)
    except PathAccessError as e:
        raise _http(e) from e


@router.post("/files/mkdir", response_model=MkdirResponse, tags=["files"])
def create_dir(path: str, user: User = Depends(get_current_user)):
    try:
        return storage.mkdir(user, path)
    except PathAccessError as e:
        raise _http(e) from e


@router.post("/files/move", response_model=MoveResponse, tags=["files"])
def move_file(body: MoveRequest, user: User = Depends(get_current_user)):
    try:
        return storage.move_path(user, body.src, body.dst)
    except PathAccessError as e:
        raise _http(e) from e


@router.delete("/files", response_model=OkResponse, tags=["files"])
def delete_file(path: str, user: User = Depends(get_current_user)):
    try:
        storage.delete_path(user, path)
        return OkResponse()
    except PathAccessError as e:
        raise _http(e) from e


# --- Multipart upload -------------------------------------------------------


@router.post("/files/uploads", response_model=UploadInitResponse, tags=["upload"])
def initiate_multipart(
    body: InitiateUploadRequest,
    request: Request,
    user: User = Depends(get_current_user),
):
    try:
        mobile = mp._is_mobile_user_agent(request.headers.get("user-agent", ""))
        return mp.initiate_upload(
            user,
            body.path,
            body.filename,
            body.total_size,
            requested_chunk_size=body.chunk_size,
            mobile=mobile,
            if_exists=body.if_exists,
        )
    except PathAccessError as e:
        raise _http(e) from e


@router.get(
    "/files/uploads/{upload_id}", response_model=UploadStatusResponse, tags=["upload"]
)
def upload_status(upload_id: str, user: User = Depends(get_current_user)):
    try:
        return mp.get_session_status(upload_id, user)
    except PathAccessError as e:
        raise _http(e) from e


@router.put(
    "/files/uploads/{upload_id}/parts/{part_number}",
    response_model=PartResponse,
    tags=["upload"],
)
async def upload_part(
    upload_id: str,
    part_number: int,
    request: Request,
    user: User = Depends(get_current_user),
):
    data = await request.body()
    try:
        return await mp.save_part(user, upload_id, part_number, data)
    except PathAccessError as e:
        raise _http(e) from e


@router.post(
    "/files/uploads/{upload_id}/complete", response_model=UploadResult, tags=["upload"]
)
async def complete_multipart(
    upload_id: str,
    body: CompleteUploadRequest = CompleteUploadRequest(),
    user: User = Depends(get_current_user),
):
    try:
        return await mp.complete_upload(user, upload_id, body.final_parts, body.sha256)
    except PathAccessError as e:
        raise _http(e) from e


@router.delete("/files/uploads/{upload_id}", response_model=OkResponse, tags=["upload"])
def abort_multipart(upload_id: str, user: User = Depends(get_current_user)):
    try:
        mp.abort_upload(user, upload_id)
        return OkResponse()
    except PathAccessError as e:
        raise _http(e) from e
