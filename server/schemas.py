"""Request and response models shared by the API routes.

Every endpoint declares a ``response_model`` so the generated OpenAPI spec
(``docs/openapi.yaml``) carries full schemas and can drive Swift codegen.
"""

from __future__ import annotations

from typing import List, Literal, Optional

from pydantic import BaseModel, Field

# --- Auth -------------------------------------------------------------------


class LoginRequest(BaseModel):
    username: str
    password: str


class RegisterRequest(BaseModel):
    username: str = Field(min_length=2, max_length=64)
    password: str = Field(min_length=6, max_length=128)


class RefreshRequest(BaseModel):
    refresh_token: str


class LogoutRequest(BaseModel):
    refresh_token: Optional[str] = None


class TokenResponse(BaseModel):
    access_token: str
    token_type: str = "bearer"
    expires_in: int = Field(description="Access token lifetime in seconds")
    refresh_token: Optional[str] = Field(
        default=None,
        description="Opaque token for POST /auth/refresh; rotated on each use",
    )
    username: str
    is_admin: bool


class RootInfo(BaseModel):
    logical_path: str
    can_read: bool
    can_write: bool


class MeResponse(BaseModel):
    id: int
    username: str
    is_admin: bool
    roots: List[RootInfo]


# --- Files ------------------------------------------------------------------

EntryType = Literal["file", "directory", "image", "video"]


class FileEntry(BaseModel):
    name: str
    path: str = Field(description="Logical path usable in other /files calls")
    type: EntryType
    size: Optional[int] = Field(default=None, description="Bytes; null for directories")
    modified: str = Field(description="UTC ISO 8601 timestamp, e.g. 2024-05-01T12:00:00Z")
    mime_type: Optional[str] = None


class DirectoryListing(BaseModel):
    path: str
    entries: List[FileEntry]
    can_write: bool


class StatResponse(FileEntry):
    sha256: Optional[str] = Field(
        default=None, description="Present only when requested with ?hash=1"
    )


class MoveRequest(BaseModel):
    src: str = Field(description="Logical path of the file or folder to move")
    dst: str = Field(description="Full logical destination path (new name included)")


class MoveResponse(BaseModel):
    path: str
    name: str


class MkdirResponse(BaseModel):
    path: str
    created: bool


class UploadResult(BaseModel):
    path: str
    size: int
    name: str
    sha256: Optional[str] = Field(
        default=None, description="Server-computed SHA-256 (multipart complete only)"
    )


class OkResponse(BaseModel):
    ok: bool = True


# --- Multipart upload -------------------------------------------------------

IfExists = Literal["rename", "skip", "replace"]


class InitiateUploadRequest(BaseModel):
    path: str = Field(description="Logical directory to upload into")
    filename: str
    total_size: int = Field(ge=0, description="0 when the client cannot determine size")
    chunk_size: Optional[int] = Field(
        default=None,
        ge=1,
        description=(
            "Requested chunk size in bytes. Clamped to the server's "
            "[min_chunk_size, chunk_size] range; the effective value is returned."
        ),
    )
    if_exists: IfExists = Field(
        default="rename",
        description=(
            "rename: store as 'name (1).ext' (default); "
            "skip: do nothing if a file with this name exists; "
            "replace: overwrite the existing file on completion"
        ),
    )


class UploadInitResponse(BaseModel):
    upload_id: Optional[str] = Field(
        default=None, description="Null when skipped=true"
    )
    chunk_size: int
    total_parts: int = Field(description="0 when total_size was unknown")
    unknown_size: bool
    max_parallel_parts: int
    expires_at: str
    skipped: bool = False
    path: Optional[str] = Field(
        default=None, description="Existing file path when skipped=true"
    )


class UploadStatusResponse(BaseModel):
    upload_id: str
    filename: str
    total_size: int
    chunk_size: int
    total_parts: int
    parts_received: List[int]
    status: str
    expires_at: str


class PartResponse(BaseModel):
    part_number: int
    parts_received: List[int]
    complete: bool


class CompleteUploadRequest(BaseModel):
    final_parts: Optional[int] = Field(
        default=None, ge=1, description="Required when total_size was 0 (unknown)"
    )
    sha256: Optional[str] = Field(
        default=None,
        min_length=64,
        max_length=64,
        pattern=r"^[0-9a-fA-F]{64}$",
        description="Hex SHA-256 of the whole file; verified after merge",
    )


# --- Server info ------------------------------------------------------------


class ServerInfo(BaseModel):
    name: str
    version: str
    api_version: str
    https: bool
    cert_fingerprint_sha256: Optional[str] = Field(
        default=None,
        description="Colon-separated hex SHA-256 of the DER certificate; pin this on first pairing",
    )
    chunk_size: int
    min_chunk_size: int
    max_parallel_parts: int
    thumbnail_sizes: List[int]
    api_features: List[str]
