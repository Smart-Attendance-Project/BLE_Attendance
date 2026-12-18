import io
import os
import secrets
import math
from collections import Counter
from datetime import datetime, date, timezone, timedelta
import re

IST = timezone(timedelta(hours=5, minutes=30))


def _now_ist() -> datetime:
    return datetime.now(tz=IST)


def _to_naive_utc(dt: datetime | None) -> datetime | None:
    if dt is None:
        return None
    if dt.tzinfo is not None:
        return dt.astimezone(timezone.utc).replace(tzinfo=None)
    return dt


def _is_set(val) -> bool:
    return val is not None and not hasattr(val, "default")

from fastapi import Depends, FastAPI, HTTPException, Query, Request, Response
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import StreamingResponse
from sqlalchemy import inspect, text, and_, delete, desc, func, select
from sqlalchemy.orm import Session, joinedload

from app.abuse import (
    Limit, SecurityRequestMiddleware, _source_ip, audit_event, audit_override, audit_request_id,
    enforce_limits, limit_detections, limit_login, login_target,
)
from app.auth import (
    authenticate_user, create_access_token, get_current_user,
    hash_password, require_role, require_admin, require_super_admin,
    verify_password, browser_cookie_name, create_browser_session,
    require_web_origin, revoke_browser_session,
)
from app.config import settings
from app.database import Base, engine, get_db
from app.models import (
    Attendance, Batch, Branch, BrowserSession, Detection, Division, DivisionStudent,
    ScheduleSlot, Semester, Session as LectureSession, Subject,
    TeacherAssignment, User, UserRole,
)
from app.schemas import (
    AssignmentIn, AssignmentOut, AttendanceFinalizeIn, AttendanceOut,
    AttendanceOverrideIn, AttendanceStudentSummary, BatchDetectionIn,
    BatchIn, BatchOut, BranchIn, BranchOut, CreateAdminIn, CreateStudentIn,
    CreateTeacherIn, DetectionIn, DivisionIn, DivisionOut, DivisionStudentIn,
    LoginRequest, OfflineDecisionIn, OfflineSessionSyncRequest, RegisterRequest, ScheduleSlotIn, ScheduleSlotOut,
    SemesterIn, SemesterOut, SessionAttendanceSummary, SessionCreateRequest,
    SessionOut, SubjectIn, SubjectOut, TokenResponse, UserOut,
)
from app.services import record_student_observation

_docs_disabled = settings.app_env != "dev" and not settings.debug
app = FastAPI(
    title="BLE Attendance API",
    docs_url=None if _docs_disabled else "/docs",
    redoc_url=None if _docs_disabled else "/redoc",
    openapi_url=None if _docs_disabled else "/openapi.json",
)
app.add_middleware(SecurityRequestMiddleware)

app.add_middleware(
    CORSMiddleware,
    allow_origins=settings.allowed_web_origins,
    allow_credentials=True,
    allow_methods=["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE"],
    allow_headers=["Authorization", "Content-Type", "X-BLE-Web"],
)

_SENSITIVE_NO_STORE_PATHS = {"/auth/login", "/auth/register", "/auth/face-profile", "/auth/me"}


@app.middleware("http")
async def apply_security_headers(request: Request, call_next):
    response = await call_next(request)
    response.headers.setdefault("X-Content-Type-Options", "nosniff")
    response.headers.setdefault("X-Frame-Options", "DENY")
    response.headers.setdefault("Referrer-Policy", "no-referrer")
    response.headers.setdefault(
        "Permissions-Policy",
        "camera=(), microphone=(), geolocation=()",
    )
    if settings.app_env != "dev" or request.url.scheme == "https":
        response.headers.setdefault(
            "Strict-Transport-Security",
            "max-age=63072000; includeSubDomains",
        )
    if (
        browser_cookie_name() in request.cookies
        or request.url.path.startswith("/auth/web/")
        or request.url.path in _SENSITIVE_NO_STORE_PATHS
    ):
        response.headers["Cache-Control"] = "no-store"
    return response


STUDENT_ID_PATTERN = re.compile(r"^(?:\d{2}[A-Z]{2,5}\d{3}|D\d{2}[A-Z]{2,5}\d{3})$")
TEACHER_ID_PATTERN = re.compile(r"^[A-Z0-9_-]{3,16}$")


def _sanitize_excel_cell(value: str | None) -> str | None:
    if value is None:
        return None
    if value and value[0] in ("=", "+", "-", "@", "\t", "\r"):
        return "'" + value
    return value


def _validate_embedding(raw: object) -> list[float] | None:
    if not isinstance(raw, list) or not (1 <= len(raw) <= 1024):
        return None
    out: list[float] = []
    for item in raw:
        if isinstance(item, bool) or not isinstance(item, (int, float)) or not math.isfinite(item):
            return None
        out.append(float(item))
    return out


def _close_if_stale(db: Session, session: LectureSession | None) -> bool:
    if (
        session is not None
        and session.is_active
        and session.starts_at is not None
        and (datetime.utcnow() - session.starts_at > timedelta(hours=2))
    ):
        session.is_active = False
        session.finalization_open = False
        session.ends_at = session.starts_at + timedelta(hours=2)
        db.commit()
        return True
    return False


def _validate_division_and_batch(
    db: Session, division_id: int | None, batch_id: int | None,
) -> None:
    if division_id is not None and db.get(Division, division_id) is None:
        raise HTTPException(status_code=404, detail="Division not found")
    if batch_id is not None:
        batch = db.get(Batch, batch_id)
        if batch is None:
            raise HTTPException(status_code=404, detail="Batch not found")
        if division_id is not None and batch.division_id != division_id:
            raise HTTPException(status_code=422, detail="Batch does not belong to division")


def _run_migrations(engine):
    inspector = inspect(engine)
    tables = inspector.get_table_names()

    # ALTER TYPE must run outside any transaction block on PostgreSQL —
    # if it errors (e.g. value already exists on older PG without IF NOT EXISTS
    # support, or on SQLite), the connection would be left in an aborted state,
    # causing every subsequent DDL statement in the same transaction to silently
    # fail.  Using AUTOCOMMIT isolation level gives us a bare connection with no
    # wrapping transaction, so the error is fully isolated.
    with engine.connect().execution_options(isolation_level="AUTOCOMMIT") as conn:
        try:
            conn.execute(text("ALTER TYPE userrole ADD VALUE IF NOT EXISTS 'admin'"))
        except Exception:
            pass  # value already present, or SQLite (no enum types)

    # All remaining DDL runs in its own clean transaction.
    with engine.begin() as conn:
        if "sessions" in tables:
            cols = {c["name"] for c in inspector.get_columns("sessions")}
            if "finalization_open" not in cols:
                conn.execute(text("ALTER TABLE sessions ADD COLUMN finalization_open BOOLEAN DEFAULT FALSE"))
            if "assignment_id" not in cols:
                conn.execute(text("ALTER TABLE sessions ADD COLUMN assignment_id INTEGER REFERENCES teacher_assignments(id)"))
            if "attendance_locked" not in cols:
                conn.execute(text("ALTER TABLE sessions ADD COLUMN attendance_locked BOOLEAN DEFAULT FALSE"))
            if "attendance_review_required" not in cols:
                conn.execute(text(
                    "ALTER TABLE sessions ADD COLUMN attendance_review_required BOOLEAN NOT NULL DEFAULT FALSE"
                ))
                conn.execute(text(
                    "UPDATE sessions SET attendance_review_required = TRUE "
                    "WHERE is_active AND NOT COALESCE(attendance_locked, FALSE)"
                ))
                conn.execute(text(
                    "UPDATE attendance SET is_present = FALSE, overridden_by_teacher = FALSE, override_reason = NULL "
                    "WHERE session_id IN (SELECT id FROM sessions WHERE attendance_review_required) "
                    "AND NOT COALESCE(overridden_by_teacher, FALSE)"
                ))
        if "users" in tables:
            cols = {c["name"] for c in inspector.get_columns("users")}
            if "admin_id" not in cols:
                conn.execute(text("ALTER TABLE users ADD COLUMN admin_id VARCHAR(16) UNIQUE"))
            if "is_super_admin" not in cols:
                conn.execute(text("ALTER TABLE users ADD COLUMN is_super_admin BOOLEAN DEFAULT FALSE"))
            if "face_embedding" not in cols:
                conn.execute(text("ALTER TABLE users ADD COLUMN face_embedding JSON"))
            if "face_reg_timestamps" not in cols:
                conn.execute(text("ALTER TABLE users ADD COLUMN face_reg_timestamps JSON"))
            if "token_version" not in cols:
                conn.execute(text("ALTER TABLE users ADD COLUMN token_version INTEGER NOT NULL DEFAULT 0"))
        if "divisions" in tables:
            cols = {c["name"] for c in inspector.get_columns("divisions")}
            if "start_student_id" not in cols:
                conn.execute(text("ALTER TABLE divisions ADD COLUMN start_student_id VARCHAR(16)"))
            if "end_student_id" not in cols:
                conn.execute(text("ALTER TABLE divisions ADD COLUMN end_student_id VARCHAR(16)"))


@app.on_event("startup")
def on_startup() -> None:
    if not os.getenv("PYTEST_CURRENT_TEST"):
        settings.assert_safe_for_production()
    Base.metadata.create_all(bind=engine)
    _run_migrations(engine)


@app.get("/health")
def health_check():
    return {"status": "ok"}


# ── Auth ──────────────────────────────────────────────────────────────────────

@app.post("/auth/register", response_model=UserOut)
def register_user(
    payload: RegisterRequest,
    db: Session = Depends(get_db),
    request: Request = None,
):
    ip = _source_ip(request)
    if ip:
        enforce_limits(db, Limit(("register-ip", ip), 10, 900))
    identifier = payload.identifier.strip().upper()
    full_name = " ".join(payload.full_name.split())
    if len(full_name) < 2:
        raise HTTPException(status_code=422, detail="Full name is too short")
    if payload.role == UserRole.student:
        if not STUDENT_ID_PATTERN.match(identifier):
            raise HTTPException(status_code=422, detail="Invalid student ID format")
        if db.scalar(select(User).where(User.student_id == identifier)):
            raise HTTPException(status_code=409, detail="Student ID already exists")
        user = User(full_name=full_name, role=payload.role,
                    student_id=identifier, password_hash=hash_password(payload.password))
    elif payload.role == UserRole.teacher:
        if not TEACHER_ID_PATTERN.match(identifier):
            raise HTTPException(status_code=422, detail="Invalid teacher ID format")
        if db.scalar(select(User).where(User.teacher_id == identifier)):
            raise HTTPException(status_code=409, detail="Teacher ID already exists")
        user = User(full_name=full_name, role=payload.role,
                    teacher_id=identifier, password_hash=hash_password(payload.password))
    else:
        raise HTTPException(status_code=400, detail="Use admin endpoints to create admin accounts")
    db.add(user)
    db.commit()
    db.refresh(user)
    return UserOut(id=user.id, full_name=user.full_name, role=user.role,
                   student_id=user.student_id, teacher_id=user.teacher_id)


def _authenticate_with_audit(db: Session, request: Request | None, identifier: str, password: str) -> User:
    """Rate-limit, authenticate, and audit a login attempt."""
    limit_login(db, request, identifier)
    user = authenticate_user(db, identifier, password)
    target = login_target(identifier)
    if user is None:
        audit_event(db, request, "login", target_id=target, outcome="denied")
        db.commit()
        raise HTTPException(status_code=401, detail="Invalid credentials")
    audit_event(db, request, "login", target_id=target, actor=user)
    return user


@app.post("/auth/login", response_model=TokenResponse)
def login(payload: LoginRequest, db: Session = Depends(get_db), request: Request = None):
    user = _authenticate_with_audit(db, request, payload.identifier, payload.password)
    token = create_access_token(subject=user.id, token_version=user.token_version or 0)
    # For students, include their enrolled division IDs so the mobile app
    # can filter BLE beacons locally without further server calls.
    div_ids: list[int] = []
    enrollments: list[dict] = []
    if user.role == UserRole.student:
        rows = db.execute(
            select(DivisionStudent.division_id, DivisionStudent.batch_id)
            .where(DivisionStudent.student_user_id == user.id)
        ).all()
        div_ids = sorted({division_id for division_id, _ in rows})
        enrollments = [
            {"division_id": division_id, "batch_id": batch_id}
            for division_id, batch_id in rows
        ]
    result = TokenResponse(
        access_token=token, role=user.role, full_name=user.full_name, user_id=user.id,
        division_ids=div_ids, enrollments=enrollments,
    )
    db.commit()
    return result


@app.post("/auth/web/login", status_code=204, dependencies=[Depends(require_web_origin)])
def browser_login(payload: LoginRequest, request: Request, response: Response, db: Session = Depends(get_db)):
    user = _authenticate_with_audit(db, request, payload.identifier, payload.password)
    create_browser_session(db, user, request, response)


@app.post("/auth/web/logout", status_code=204, dependencies=[Depends(require_web_origin)])
def browser_logout(request: Request, response: Response, db: Session = Depends(get_db)):
    revoke_browser_session(db, request, response)


@app.get("/auth/me", response_model=UserOut)
def me(user: User = Depends(get_current_user)):
    return UserOut(id=user.id, full_name=user.full_name, role=user.role,
                   student_id=user.student_id, teacher_id=user.teacher_id,
                   admin_id=user.admin_id, is_super_admin=user.is_super_admin)


@app.post("/auth/change-password")
def change_password(
    payload: dict,
    response: Response,
    db: Session = Depends(get_db),
    user: User = Depends(get_current_user),
):
    old_pw = payload.get("old_password")
    new_pw = payload.get("new_password")
    if not isinstance(old_pw, str) or not isinstance(new_pw, str):
        raise HTTPException(status_code=422, detail="Passwords must be strings")
    if len(old_pw) > 128 or len(new_pw) < 6 or len(new_pw) > 128:
        raise HTTPException(status_code=422, detail="New password must be 6 to 128 characters")
    locked_user = db.get(User, user.id, with_for_update=True)
    if locked_user is None:
        raise HTTPException(status_code=401, detail="Could not validate credentials")
    if not verify_password(old_pw, locked_user.password_hash):
        raise HTTPException(status_code=400, detail="Current password is incorrect")
    locked_user.password_hash = hash_password(new_pw)
    locked_user.token_version = (locked_user.token_version or 0) + 1
    db.execute(delete(BrowserSession).where(BrowserSession.user_id == locked_user.id))
    db.commit()
    response.delete_cookie(
        browser_cookie_name(), secure=settings.app_env != "dev", httponly=True, samesite="strict",
    )
    return {"message": "Password changed successfully"}


MAX_FACE_REGISTRATIONS_PER_MONTH = 2
FACE_REGISTRATION_WINDOW_DAYS = 30


def _check_and_update_face_reg_timestamps(user: User, now: datetime) -> list[str]:
    """
    Enforce rolling monthly limit on face registration and re-registration.
    Prunes timestamps older than FACE_REGISTRATION_WINDOW_DAYS (30 days).
    Raises HTTPException(429) if user has reached MAX_FACE_REGISTRATIONS_PER_MONTH.
    Returns the new updated list of timestamps.
    """
    raw_timestamps = user.face_reg_timestamps or []
    window_start = now - timedelta(days=FACE_REGISTRATION_WINDOW_DAYS)

    valid_dts: list[datetime] = []
    for ts_str in raw_timestamps:
        try:
            dt = datetime.fromisoformat(ts_str)
            if dt.tzinfo is None:
                dt = dt.replace(tzinfo=IST)
            else:
                dt = dt.astimezone(IST)
            if dt >= window_start:
                valid_dts.append(dt)
        except (ValueError, TypeError):
            continue

    valid_dts.sort()

    if len(valid_dts) >= MAX_FACE_REGISTRATIONS_PER_MONTH:
        earliest = valid_dts[0]
        retry_after_dt = earliest + timedelta(days=FACE_REGISTRATION_WINDOW_DAYS)
        retry_seconds = max(1, int((retry_after_dt - now).total_seconds()))
        date_str = retry_after_dt.strftime("%Y-%m-%d %H:%M:%S")
        raise HTTPException(
            status_code=429,
            detail=f"Monthly face registration limit of {MAX_FACE_REGISTRATIONS_PER_MONTH} reached. Next registration allowed after {date_str}.",
            headers={"Retry-After": str(retry_seconds)},
        )

    updated_iso = [dt.isoformat() for dt in valid_dts]
    updated_iso.append(now.isoformat())
    return updated_iso


@app.post("/auth/register-face")
def register_face(
    payload: dict,
    db: Session = Depends(get_db),
    user: User = Depends(get_current_user),
    request: Request = None,
):
    """Save face embedding to DB. Called on first registration."""
    enforce_limits(db, Limit(("face-register", user.id), 6, 600))
    embedding = _validate_embedding(payload.get("embedding"))
    if embedding is None:
        audit_event(db, request, "face.register", target_id=user.id, actor=user, outcome="denied")
        db.commit()
        raise HTTPException(status_code=422, detail="embedding must be a list of finite floats")

    from sqlalchemy.orm.attributes import flag_modified

    locked_user = db.get(User, user.id, with_for_update=True) or user
    if locked_user.face_embedding:
        audit_event(db, request, "face.register", target_id=user.id, actor=user, outcome="denied")
        db.commit()
        raise HTTPException(status_code=409, detail="Face already registered; use re-register-face")

    now = _now_ist()
    updated_timestamps = _check_and_update_face_reg_timestamps(locked_user, now)

    locked_user.face_embedding = [embedding]
    locked_user.face_reg_timestamps = updated_timestamps
    flag_modified(locked_user, "face_reg_timestamps")
    flag_modified(locked_user, "face_embedding")
    audit_event(db, request, "face.register", target_id=user.id, actor=user)
    db.commit()
    return {"message": "Face registered", "face_registered": True}


@app.get("/auth/face-profile")
def get_face_profile(
    db: Session = Depends(get_db),
    user: User = Depends(get_current_user),
    request: Request = None,
):
    """Return saved face embedding for syncing to device."""
    enforce_limits(db, Limit(("face-read", user.id), 30, 60))
    embedding = user.face_embedding
    audit_event(
        db, request, "face.read", target_id=user.id, actor=user, outcome="allowed" if embedding else "missing",
    )
    db.commit()
    if not embedding:
        raise HTTPException(status_code=404, detail="No face profile registered")
    return {"embedding": embedding, "face_registered": True}


@app.post("/auth/re-register-face")
def re_register_face(
    payload: dict,
    db: Session = Depends(get_db),
    user: User = Depends(get_current_user),
    request: Request = None,
):
    """Re-register face. Verifies similarity against the primary embedding and appends it."""
    enforce_limits(db, Limit(("face-register", user.id), 6, 600))
    embedding = _validate_embedding(payload.get("embedding"))
    if embedding is None:
        audit_event(db, request, "face.re-register", target_id=user.id, actor=user, outcome="denied")
        db.commit()
        raise HTTPException(status_code=422, detail="embedding must be a list of finite floats")

    from sqlalchemy.orm.attributes import flag_modified

    locked_user = db.get(User, user.id, with_for_update=True) or user
    now = _now_ist()
    updated_timestamps = _check_and_update_face_reg_timestamps(locked_user, now)

    # Verify vector embedding matches existing registered face if present
    if locked_user.face_embedding:
        existing_list = locked_user.face_embedding
        # Handle backward compatibility: migrate single list to list-of-lists
        if len(existing_list) > 0 and not isinstance(existing_list[0], list):
            existing_list = [existing_list]

        primary = existing_list[0]
        if len(primary) != len(embedding):
            audit_event(db, request, "face.re-register", target_id=user.id, actor=user, outcome="denied")
            db.commit()
            raise HTTPException(status_code=422, detail="Invalid embedding dimensions")

        dist = math.sqrt(sum((float(a) - b) ** 2 for a, b in zip(primary, embedding)))
        # 0.85 matches defaultThreshold in face_recognizer.dart
        if not math.isfinite(dist) or dist >= 0.85:
            audit_event(db, request, "face.re-register", target_id=user.id, actor=user, outcome="denied")
            db.commit()
            raise HTTPException(
                status_code=400,
                detail="Face does not match original profile."
            )

        # Append new embedding alongside old ones
        existing_list.append(embedding)
        locked_user.face_embedding = existing_list
        flag_modified(locked_user, "face_embedding")
    else:
        locked_user.face_embedding = [embedding]
        flag_modified(locked_user, "face_embedding")

    locked_user.face_reg_timestamps = updated_timestamps
    flag_modified(locked_user, "face_reg_timestamps")
    audit_event(db, request, "face.re-register", target_id=user.id, actor=user)
    db.commit()
    return {"message": "Face re-registered", "face_registered": True}


# ── BLE Sessions ──────────────────────────────────────────────────────────────

@app.post("/sessions", response_model=SessionOut)
def start_session(payload: SessionCreateRequest, db: Session = Depends(get_db),
                  teacher: User = Depends(require_role(UserRole.teacher))):
    if payload.assignment_id is None:
        raise HTTPException(status_code=422, detail="A class assignment is required")
    assignment = db.get(TeacherAssignment, payload.assignment_id)
    if not assignment or assignment.teacher_user_id != teacher.id:
        raise HTTPException(status_code=404, detail="Assignment not found")
    db.get(User, teacher.id, with_for_update=True)
    active = db.scalar(select(LectureSession).where(
        and_(LectureSession.teacher_user_id == teacher.id, LectureSession.is_active.is_(True))
    ))
    now = datetime.utcnow()
    if active:
        if active.starts_at and (now - active.starts_at > timedelta(hours=2)):
            active.is_active = False
            active.finalization_open = False
            active.ends_at = active.starts_at + timedelta(hours=2)
            db.commit()
        else:
            raise HTTPException(status_code=409, detail="A session is already active")
    starts_at = _to_naive_utc(payload.starts_at) or now
    if starts_at > now + timedelta(minutes=5):
        raise HTTPException(status_code=422, detail="Session start time cannot be in the future")
    session = LectureSession(subject=payload.subject, teacher_user_id=teacher.id,
                             token=secrets.token_hex(8), assignment_id=payload.assignment_id,
                             starts_at=starts_at, attendance_review_required=True)
    db.add(session)
    db.commit()
    db.refresh(session)
    return _session_out(session)


@app.post("/sessions/{session_id}/end", response_model=SessionOut)
def end_session(session_id: str, ends_at: datetime | None = None,
                db: Session = Depends(get_db),
                teacher: User = Depends(require_role(UserRole.teacher))):
    session = _get_own_session(db, session_id, teacher.id, lock=True)
    resolved_end = _to_naive_utc(ends_at) or datetime.utcnow()
    if session.starts_at and resolved_end < session.starts_at:
        raise HTTPException(status_code=422, detail="Session end time cannot precede start time")
    session.is_active = False
    session.finalization_open = False
    session.ends_at = resolved_end
    db.commit()
    db.refresh(session)
    return _session_out(session)


@app.get("/sessions/active", response_model=SessionOut)
def get_active_session(db: Session = Depends(get_db), current_user: User = Depends(get_current_user)):
    q = select(LectureSession).where(LectureSession.is_active.is_(True))
    # Teachers only see their own active session
    if current_user.role == UserRole.teacher:
        q = q.where(LectureSession.teacher_user_id == current_user.id)
    elif current_user.role == UserRole.student:
        # Students should only see sessions for their enrolled division/batch.
        # Batch-scoped classes require the matching batch; division-scoped
        # lectures accept any student enrolled in that division.
        q = (
            q.join(TeacherAssignment, LectureSession.assignment_id == TeacherAssignment.id)
            .join(DivisionStudent, DivisionStudent.division_id == TeacherAssignment.division_id)
            .where(DivisionStudent.student_user_id == current_user.id)
            .where(
                (TeacherAssignment.batch_id.is_(None))
                | (DivisionStudent.batch_id == TeacherAssignment.batch_id)
            )
        )
    else:
        raise HTTPException(status_code=403, detail="Unsupported role")
    session = db.scalar(q.order_by(desc(LectureSession.starts_at)))
    if _close_if_stale(db, session):
        session = None
    if session is None:
        raise HTTPException(status_code=404, detail="No active session")
    return _session_out(session)


@app.post("/teacher/sessions/{session_id}/open-finalization", response_model=SessionOut)
def open_finalization(session_id: str, db: Session = Depends(get_db),
                      teacher: User = Depends(require_role(UserRole.teacher))):
    session = _get_own_session(db, session_id, teacher.id, lock=True)
    if not session.is_active or _close_if_stale(db, session):
        raise HTTPException(status_code=409, detail="Session already ended")
    session.finalization_open = True
    db.commit()
    db.refresh(session)
    return _session_out(session)


# ── Detections ────────────────────────────────────────────────────────────────

@app.post("/detections")
def submit_detection(payload: DetectionIn, db: Session = Depends(get_db),
                     student: User = Depends(require_role(UserRole.student))):
    limit_detections(db, student.id, Counter({payload.session_id: 1}), batch=False)
    session = db.get(LectureSession, payload.session_id)
    if session is None or not session.is_active or _close_if_stale(db, session):
        raise HTTPException(status_code=404, detail="Active session not found")
    if not _student_is_in_session(db, student.id, session):
        raise HTTPException(status_code=403, detail="Student is not enrolled in this class")
    db.add(Detection(session_id=payload.session_id, student_user_id=student.id,
                     rssi=payload.rssi, proximity_ok=payload.proximity_ok))
    db.commit()
    return {"message": "Detection recorded"}


@app.post("/detections/batch")
def submit_detection_batch(payload: BatchDetectionIn, db: Session = Depends(get_db),
                           teacher: User = Depends(require_role(UserRole.teacher))):
    session_counts = Counter(item.session_id for item in payload.detections)
    limit_detections(db, teacher.id, session_counts, batch=True)
    recorded = 0
    for item in payload.detections:
        session = db.get(LectureSession, item.session_id)
        if not session or not session.is_active or _close_if_stale(db, session) or session.teacher_user_id != teacher.id:
            continue
        student = db.scalar(select(User).where(User.student_id == item.student_identifier))
        if not student:
            continue
        if not _student_is_in_session(db, student.id, session):
            continue
        
        # Verify student is within division range if set
        if session.assignment and session.assignment.division:
            div = session.assignment.division
            if div.start_student_id and item.student_identifier < div.start_student_id:
                continue
            if div.end_student_id and item.student_identifier > div.end_student_id:
                continue

        db.add(Detection(session_id=item.session_id, student_user_id=student.id,
                         rssi=item.rssi, proximity_ok=item.proximity_ok))
        recorded += 1
    db.commit()
    return {"message": f"{recorded} detections recorded"}


# ── Attendance finalize (student) ─────────────────────────────────────────────

@app.post("/attendance/finalize", response_model=AttendanceOut)
def finalize_attendance(payload: AttendanceFinalizeIn, db: Session = Depends(get_db),
                        student: User = Depends(require_role(UserRole.student)), request: Request = None):
    enforce_limits(
        db, Limit(("finalize-account", student.id), 12, 60),
        Limit(("finalize-session", student.id, payload.session_id), 4, 60),
    )
    session = db.get(LectureSession, payload.session_id, with_for_update=True)
    if not session:
        raise HTTPException(status_code=404, detail="Session not found")
    if not _student_is_in_session(db, student.id, session):
        raise HTTPException(status_code=403, detail="Student is not enrolled in this class")
    if _close_if_stale(db, session) or session.attendance_locked or not session.finalization_open:
        raise HTTPException(status_code=409, detail="Finalization not open")
    audit_event(
        db, request, "attendance.finalize", target_id=student.id, actor=student, session_id=payload.session_id,
    )
    att = record_student_observation(db, session.id, student.id, payload.biometric_verified)
    return AttendanceOut(session_id=att.session_id, student_user_id=att.student_user_id,
                         presence_ratio=att.presence_ratio, is_present=att.is_present,
                         biometric_verified=att.biometric_verified)


# ── Teacher: attendance summary + override + lock ─────────────────────────────

@app.get("/teacher/sessions/{session_id}/attendance-summary", response_model=SessionAttendanceSummary)
def get_attendance_summary(session_id: str, db: Session = Depends(get_db),
                           teacher: User = Depends(require_role(UserRole.teacher))):
    session = _get_own_session(db, session_id, teacher.id)
    return _build_summary(db, session)


@app.post("/teacher/sessions/{session_id}/attendance/override", response_model=AttendanceOut)
def override_attendance(session_id: str, payload: AttendanceOverrideIn,
                        db: Session = Depends(get_db),
                        teacher: User = Depends(require_role(UserRole.teacher)), request: Request = None):
    session = _get_own_session(db, session_id, teacher.id, lock=True)
    if session.attendance_locked:
        raise HTTPException(status_code=409, detail="Attendance is locked")
    student = db.get(User, payload.student_user_id)
    if not student or student.role != UserRole.student:
        raise HTTPException(status_code=404, detail="Student not found")
    if not _student_is_in_session(db, student.id, session):
        raise HTTPException(status_code=403, detail="Student is not enrolled in this class")
    att = db.scalar(select(Attendance).where(
        and_(Attendance.session_id == session_id, Attendance.student_user_id == payload.student_user_id)
    ))
    audit_override(
        db, request, teacher, session_id, student.id, att.is_present if att else None, payload.is_present, payload.reason,
    )
    if att is None:
        att = Attendance(session_id=session_id, student_user_id=payload.student_user_id,
                         presence_ratio=0.0, biometric_verified=False)
        db.add(att)
    att.is_present = payload.is_present
    att.overridden_by_teacher = True
    att.override_reason = payload.reason
    db.commit()
    db.refresh(att)
    return AttendanceOut(session_id=att.session_id, student_user_id=att.student_user_id,
                         presence_ratio=att.presence_ratio, is_present=att.is_present,
                         biometric_verified=att.biometric_verified)


@app.post("/teacher/sessions/{session_id}/lock")
def lock_attendance(session_id: str, db: Session = Depends(get_db),
                    teacher: User = Depends(require_role(UserRole.teacher)), request: Request = None):
    session = _get_own_session(db, session_id, teacher.id, lock=True)
    if session.attendance_review_required and (
        session.is_active or any(not row.overridden_by_teacher for row in _build_summary(db, session).records)
    ):
        raise HTTPException(status_code=409, detail="End the session and review all students before locking")
    audit_event(
        db, request, "attendance.lock", target_id=session_id, actor=teacher, session_id=session_id,
        details={"was_locked": bool(session.attendance_locked)},
    )
    session.attendance_locked = True
    db.commit()
    return {"message": "Attendance locked"}


@app.get("/teacher/sessions/{session_id}/detections")
def get_session_detections(session_id: str, db: Session = Depends(get_db),
                           teacher: User = Depends(require_role(UserRole.teacher))):
    session = _get_own_session(db, session_id, teacher.id)
    rows = db.execute(
        select(Detection, User).join(User, Detection.student_user_id == User.id)
        .where(Detection.session_id == session_id).order_by(desc(Detection.detected_at))
    ).all()
    return [{"student_id": u.student_id, "student_name": u.full_name,
             "rssi": d.rssi, "proximity_ok": d.proximity_ok,
             "detected_at": d.detected_at.isoformat()} for d, u in rows]


# ── Teacher: schedule & assignments ──────────────────────────────────────────

@app.get("/teacher/me/schedule/today")
def teacher_today_schedule(db: Session = Depends(get_db),
                           teacher: User = Depends(require_role(UserRole.teacher))):
    today = _now_ist().weekday()  # 0=Mon, IST
    sem = db.scalar(select(Semester).where(Semester.is_active.is_(True)))
    if not sem:
        return []
    slots = db.execute(
        select(ScheduleSlot)
        .join(TeacherAssignment, TeacherAssignment.id == ScheduleSlot.assignment_id)
        .options(
            joinedload(ScheduleSlot.assignment).joinedload(TeacherAssignment.subject),
            joinedload(ScheduleSlot.assignment).joinedload(TeacherAssignment.division).joinedload(Division.branch),
            joinedload(ScheduleSlot.assignment).joinedload(TeacherAssignment.batch),
            joinedload(ScheduleSlot.assignment).joinedload(TeacherAssignment.teacher),
        )
        .where(
            and_(
                ScheduleSlot.day_of_week == today,
                ScheduleSlot.semester_id == sem.id,
                TeacherAssignment.teacher_user_id == teacher.id,
            )
        ).order_by(ScheduleSlot.time_start)
    ).scalars().all()
    return [_slot_out(slot) for slot in slots]


@app.get("/teacher/me/assignments")
def teacher_assignments(db: Session = Depends(get_db),
                        teacher: User = Depends(require_role(UserRole.teacher))):
    rows = db.execute(
        select(TeacherAssignment)
        .options(
            joinedload(TeacherAssignment.teacher),
            joinedload(TeacherAssignment.subject),
            joinedload(TeacherAssignment.division),
            joinedload(TeacherAssignment.batch),
        )
        .where(TeacherAssignment.teacher_user_id == teacher.id)
    ).scalars().all()
    return [_assignment_out(a) for a in rows]


@app.get("/teacher/me/sessions")
def teacher_sessions(
    from_date: str = Query(None),
    to_date: str = Query(None),
    assignment_id: int = Query(None),
    db: Session = Depends(get_db),
    teacher: User = Depends(require_role(UserRole.teacher)),
):
    q = (
        select(LectureSession)
        .options(
            joinedload(LectureSession.assignment).joinedload(TeacherAssignment.subject),
            joinedload(LectureSession.assignment).joinedload(TeacherAssignment.division),
            joinedload(LectureSession.assignment).joinedload(TeacherAssignment.batch),
        )
        .where(LectureSession.teacher_user_id == teacher.id)
    )
    if _is_set(assignment_id):
        q = q.where(LectureSession.assignment_id == assignment_id)
    try:
        if _is_set(from_date):
            q = q.where(LectureSession.starts_at >= datetime.fromisoformat(from_date))
        if _is_set(to_date):
            q = q.where(LectureSession.starts_at <= datetime.fromisoformat(to_date + "T23:59:59"))
    except ValueError as exc:
        raise HTTPException(status_code=422, detail="Invalid date format (expected YYYY-MM-DD)") from exc
    sessions = db.execute(q.order_by(desc(LectureSession.starts_at))).scalars().all()
    return [_session_out(s) for s in sessions]


# ── Teacher: Excel export ─────────────────────────────────────────────────────

@app.get("/teacher/attendance/export")
def export_attendance_range(
    assignment_id: int = Query(...),
    from_date: str = Query(...),
    to_date: str = Query(...),
    db: Session = Depends(get_db),
    teacher: User = Depends(require_role(UserRole.teacher)),
):
    from openpyxl import Workbook

    assignment = db.execute(
        select(TeacherAssignment)
        .options(
            joinedload(TeacherAssignment.subject),
            joinedload(TeacherAssignment.division),
        )
        .where(TeacherAssignment.id == assignment_id)
    ).scalars().first()
    if not assignment or assignment.teacher_user_id != teacher.id:
        raise HTTPException(status_code=404, detail="Assignment not found")

    try:
        from_dt = datetime.fromisoformat(from_date)
        to_dt = datetime.fromisoformat(to_date + "T23:59:59")
    except ValueError as exc:
        raise HTTPException(status_code=422, detail="Invalid date format (expected YYYY-MM-DD)") from exc

    sessions = db.execute(
        select(LectureSession).where(
            and_(
                LectureSession.assignment_id == assignment_id,
                LectureSession.starts_at >= from_dt,
                LectureSession.starts_at <= to_dt,
                LectureSession.is_active.is_(False),
            )
        ).order_by(LectureSession.starts_at)
    ).scalars().all()

    # Get all students in this division (and batch if lab)
    q = select(User).join(DivisionStudent, DivisionStudent.student_user_id == User.id).where(
        DivisionStudent.division_id == assignment.division_id
    )
    if assignment.batch_id:
        q = q.where(DivisionStudent.batch_id == assignment.batch_id)
    students = db.execute(q.order_by(User.student_id)).scalars().all()

    # Batch-fetch all attendance records for these sessions in 1 query
    session_ids = [s.id for s in sessions]
    att_map = {}
    unreviewed_session_ids: set[str] = set()
    attendance_count_by_session: Counter[str] = Counter()
    if session_ids:
        all_att = db.execute(
            select(Attendance).where(Attendance.session_id.in_(session_ids))
        ).scalars().all()
        for a in all_att:
            att_map[(a.session_id, a.student_user_id)] = a.is_present
            attendance_count_by_session[a.session_id] += 1
            if not a.overridden_by_teacher:
                unreviewed_session_ids.add(a.session_id)

    if any(
        s.attendance_review_required
        and not s.attendance_locked
        and (s.id in unreviewed_session_ids or attendance_count_by_session[s.id] == 0)
        for s in sessions
    ):
        raise HTTPException(status_code=409, detail="Review and lock attendance for every session in the export range")

    wb = Workbook()
    ws = wb.active
    ws.title = "Attendance"

    # Header row: ID | date1 | date2 | ...
    ws.cell(row=1, column=1, value="ID")
    for col, s in enumerate(sessions, 2):
        ws.cell(row=1, column=col, value=s.starts_at.strftime("%d/%m/%Y"))

    # Data rows
    for row, student in enumerate(students, 2):
        ws.cell(row=row, column=1, value=_sanitize_excel_cell(student.student_id))
        for col, s in enumerate(sessions, 2):
            is_present = att_map.get((s.id, student.id), False)
            ws.cell(row=row, column=col, value="P" if is_present else "A")

    output = io.BytesIO()
    wb.save(output)
    output.seek(0)
    raw_fname = f"attendance_{assignment.subject.code}_{from_date}_to_{to_date}.xlsx"
    fname = re.sub(r"[^A-Za-z0-9._-]", "_", raw_fname)
    return StreamingResponse(output,
        media_type="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        headers={"Content-Disposition": f'attachment; filename="{fname}"'})


# ── Teacher: student management ───────────────────────────────────────────────

@app.post("/teacher/students", response_model=UserOut)
def teacher_add_student(payload: CreateStudentIn, db: Session = Depends(get_db),
                        teacher: User = Depends(require_role(UserRole.teacher))):
    if payload.division_id is None:
        raise HTTPException(status_code=422, detail="Division ID is required")
    _validate_division_and_batch(db, payload.division_id, payload.batch_id)
    assigned = db.scalar(select(TeacherAssignment.id).where(
        TeacherAssignment.teacher_user_id == teacher.id,
        TeacherAssignment.division_id == payload.division_id,
    ))
    if not assigned:
        raise HTTPException(status_code=403, detail="Not assigned to this division")
    if not STUDENT_ID_PATTERN.match(payload.student_id):
        raise HTTPException(status_code=422, detail="Invalid student ID format")
    if db.scalar(select(User).where(User.student_id == payload.student_id)):
        raise HTTPException(status_code=409, detail="Student ID already exists")
    raw_password = payload.password or secrets.token_urlsafe(12)
    student = User(full_name=payload.full_name, role=UserRole.student,
                   student_id=payload.student_id, password_hash=hash_password(raw_password))
    db.add(student)
    db.flush()
    db.add(DivisionStudent(student_user_id=student.id,
                           division_id=payload.division_id, batch_id=payload.batch_id))
    db.commit()
    db.refresh(student)
    return UserOut(id=student.id, full_name=student.full_name, role=student.role,
                   student_id=student.student_id)


@app.get("/teacher/me/divisions")
def teacher_divisions(db: Session = Depends(get_db),
                      teacher: User = Depends(require_role(UserRole.teacher))):
    """Return only divisions this teacher has assignments in."""
    rows = db.execute(
        select(Division).join(TeacherAssignment, TeacherAssignment.division_id == Division.id)
        .where(TeacherAssignment.teacher_user_id == teacher.id)
        .distinct()
    ).scalars().all()
    return [_div_out(d) for d in rows]


@app.get("/teacher/divisions/{division_id}/students")
def get_division_students(division_id: int, db: Session = Depends(get_db),
                          teacher: User = Depends(require_role(UserRole.teacher))):
    # Verify teacher has at least one assignment in this division
    has_access = db.scalar(select(TeacherAssignment).where(
        and_(TeacherAssignment.teacher_user_id == teacher.id,
             TeacherAssignment.division_id == division_id)
    ))
    if not has_access:
        raise HTTPException(status_code=403, detail="No assignment in this division")
    rows = db.execute(
        select(User, DivisionStudent)
        .join(DivisionStudent, DivisionStudent.student_user_id == User.id)
        .where(DivisionStudent.division_id == division_id)
        .order_by(User.student_id)
    ).all()
    return [{"id": u.id, "student_id": u.student_id, "full_name": u.full_name,
             "batch_id": ds.batch_id} for u, ds in rows]


# ── Admin: teachers & admins ──────────────────────────────────────────────────

@app.post("/admin/teachers", response_model=UserOut)
def admin_create_teacher(payload: CreateTeacherIn, db: Session = Depends(get_db),
                         _: User = Depends(require_admin)):
    if db.scalar(select(User).where(User.teacher_id == payload.teacher_id)):
        raise HTTPException(status_code=409, detail="Teacher ID already exists")
    user = User(full_name=payload.full_name, role=UserRole.teacher,
                teacher_id=payload.teacher_id, password_hash=hash_password(payload.password))
    db.add(user)
    db.commit()
    db.refresh(user)
    return UserOut(id=user.id, full_name=user.full_name, role=user.role, teacher_id=user.teacher_id)


@app.get("/admin/teachers")
def admin_list_teachers(db: Session = Depends(get_db), _: User = Depends(require_admin)):
    users = db.execute(select(User).where(User.role == UserRole.teacher)).scalars().all()
    return [{"id": u.id, "full_name": u.full_name, "teacher_id": u.teacher_id} for u in users]


@app.post("/admin/admins", response_model=UserOut)
def admin_create_admin(payload: CreateAdminIn, db: Session = Depends(get_db),
                       current: User = Depends(require_admin)):
    if payload.is_super_admin and not current.is_super_admin:
        raise HTTPException(status_code=403, detail="Only super-admin can create super-admins")
    if db.scalar(select(User).where(User.admin_id == payload.admin_id)):
        raise HTTPException(status_code=409, detail="Admin ID already exists")
    user = User(full_name=payload.full_name, role=UserRole.admin,
                admin_id=payload.admin_id, password_hash=hash_password(payload.password),
                is_super_admin=payload.is_super_admin)
    db.add(user)
    db.commit()
    db.refresh(user)
    return UserOut(id=user.id, full_name=user.full_name, role=user.role,
                   admin_id=user.admin_id, is_super_admin=user.is_super_admin)


@app.get("/admin/admins")
def admin_list_admins(db: Session = Depends(get_db), _: User = Depends(require_admin)):
    users = db.execute(select(User).where(User.role == UserRole.admin)).scalars().all()
    return [{"id": u.id, "full_name": u.full_name, "admin_id": u.admin_id,
             "is_super_admin": u.is_super_admin} for u in users]


# ── Admin: Semesters ──────────────────────────────────────────────────────────

@app.post("/admin/semesters", response_model=SemesterOut)
def create_semester(payload: SemesterIn, db: Session = Depends(get_db),
                    _: User = Depends(require_admin)):
    try:
        start_d = date.fromisoformat(payload.start_date)
        end_d = date.fromisoformat(payload.end_date)
    except ValueError as exc:
        raise HTTPException(status_code=422, detail="Invalid date format (expected YYYY-MM-DD)") from exc
    if end_d < start_d:
        raise HTTPException(status_code=422, detail="end_date cannot be before start_date")
    if payload.is_active:
        db.execute(text("UPDATE semesters SET is_active = FALSE"))
    sem = Semester(name=payload.name, start_date=start_d,
                   end_date=end_d, is_active=payload.is_active)
    db.add(sem)
    db.commit()
    db.refresh(sem)
    return _sem_out(sem)


@app.get("/admin/semesters", response_model=list[SemesterOut])
def list_semesters(db: Session = Depends(get_db), _: User = Depends(get_current_user)):
    sems = db.execute(select(Semester).order_by(Semester.id.desc())).scalars().all()
    return [_sem_out(s) for s in sems]


@app.patch("/admin/semesters/{sem_id}/activate")
def activate_semester(sem_id: int, db: Session = Depends(get_db),
                      _: User = Depends(require_admin)):
    db.execute(text("UPDATE semesters SET is_active = FALSE"))
    sem = db.get(Semester, sem_id)
    if not sem:
        raise HTTPException(status_code=404, detail="Semester not found")
    sem.is_active = True
    db.commit()
    return _sem_out(sem)


# ── Admin: Branches ───────────────────────────────────────────────────────────

@app.post("/admin/branches", response_model=BranchOut)
def create_branch(payload: BranchIn, db: Session = Depends(get_db),
                  _: User = Depends(require_admin)):
    b = Branch(code=payload.code, name=payload.name)
    db.add(b)
    db.commit()
    db.refresh(b)
    return BranchOut(id=b.id, code=b.code, name=b.name)


@app.get("/admin/branches", response_model=list[BranchOut])
def list_branches(db: Session = Depends(get_db), _: User = Depends(get_current_user)):
    rows = db.execute(select(Branch).order_by(Branch.code)).scalars().all()
    return [BranchOut(id=b.id, code=b.code, name=b.name) for b in rows]


# ── Admin: Divisions ──────────────────────────────────────────────────────────

@app.post("/admin/divisions", response_model=DivisionOut)
def create_division(payload: DivisionIn, db: Session = Depends(get_db),
                    _: User = Depends(require_admin)):
    if db.get(Branch, payload.branch_id) is None:
        raise HTTPException(status_code=404, detail="Branch not found")
    d = Division(branch_id=payload.branch_id, year=payload.year,
                 div_number=payload.div_number, label=payload.label,
                 start_student_id=payload.start_student_id,
                 end_student_id=payload.end_student_id)
    db.add(d)
    db.commit()
    db.refresh(d)
    return _div_out(d)


@app.get("/admin/divisions", response_model=list[DivisionOut])
def list_divisions(branch_id: int = Query(None), db: Session = Depends(get_db),
                   _: User = Depends(get_current_user)):
    q = select(Division).options(joinedload(Division.branch))
    if _is_set(branch_id):
        q = q.where(Division.branch_id == branch_id)
    rows = db.execute(q.order_by(Division.year, Division.div_number)).scalars().all()
    return [_div_out(d) for d in rows]


# ── Admin: Batches ────────────────────────────────────────────────────────────

@app.post("/admin/batches", response_model=BatchOut)
def create_batch(payload: BatchIn, db: Session = Depends(get_db),
                 _: User = Depends(require_admin)):
    if db.get(Division, payload.division_id) is None:
        raise HTTPException(status_code=404, detail="Division not found")
    b = Batch(division_id=payload.division_id, label=payload.label)
    db.add(b)
    db.commit()
    db.refresh(b)
    return BatchOut(id=b.id, division_id=b.division_id, label=b.label)


@app.get("/admin/batches", response_model=list[BatchOut])
def list_batches(division_id: int = Query(None), db: Session = Depends(get_db),
                 _: User = Depends(get_current_user)):
    q = select(Batch)
    if _is_set(division_id):
        q = q.where(Batch.division_id == division_id)
    rows = db.execute(q.order_by(Batch.label)).scalars().all()
    return [BatchOut(id=b.id, division_id=b.division_id, label=b.label) for b in rows]


# ── Admin: Subjects ───────────────────────────────────────────────────────────

@app.post("/admin/subjects", response_model=SubjectOut)
def create_subject(payload: SubjectIn, db: Session = Depends(get_db),
                   _: User = Depends(require_admin)):
    s = Subject(code=payload.code, name=payload.name, subject_type=payload.subject_type)
    db.add(s)
    db.commit()
    db.refresh(s)
    return SubjectOut(id=s.id, code=s.code, name=s.name, subject_type=s.subject_type)


@app.get("/admin/subjects", response_model=list[SubjectOut])
def list_subjects(db: Session = Depends(get_db), _: User = Depends(get_current_user)):
    rows = db.execute(select(Subject).order_by(Subject.code)).scalars().all()
    return [SubjectOut(id=s.id, code=s.code, name=s.name, subject_type=s.subject_type) for s in rows]


# ── Admin: Assignments ────────────────────────────────────────────────────────

@app.post("/admin/assignments", response_model=AssignmentOut)
def create_assignment(payload: AssignmentIn, db: Session = Depends(get_db),
                      _: User = Depends(require_admin)):
    _validate_division_and_batch(db, payload.division_id, payload.batch_id)
    teacher = db.get(User, payload.teacher_user_id)
    if not teacher or teacher.role != UserRole.teacher:
        raise HTTPException(status_code=404, detail="Teacher not found")
    if db.get(Subject, payload.subject_id) is None:
        raise HTTPException(status_code=404, detail="Subject not found")
    a = TeacherAssignment(teacher_user_id=payload.teacher_user_id,
                          subject_id=payload.subject_id, division_id=payload.division_id,
                          batch_id=payload.batch_id)
    db.add(a)
    db.commit()
    db.refresh(a)
    return _assignment_out(a)


@app.get("/admin/assignments", response_model=list[AssignmentOut])
def list_assignments(teacher_id: str = Query(None), division_id: int = Query(None),
                     db: Session = Depends(get_db), _: User = Depends(get_current_user)):
    q = select(TeacherAssignment).options(
        joinedload(TeacherAssignment.teacher),
        joinedload(TeacherAssignment.subject),
        joinedload(TeacherAssignment.division),
        joinedload(TeacherAssignment.batch),
    )
    if _is_set(teacher_id):
        q = q.where(TeacherAssignment.teacher_user_id == teacher_id)
    if _is_set(division_id):
        q = q.where(TeacherAssignment.division_id == division_id)
    rows = db.execute(q).scalars().all()
    return [_assignment_out(a) for a in rows]


@app.delete("/admin/assignments/{assignment_id}")
def delete_assignment(assignment_id: int, db: Session = Depends(get_db),
                      _: User = Depends(require_admin)):
    a = db.get(TeacherAssignment, assignment_id)
    if not a:
        raise HTTPException(status_code=404, detail="Not found")
    db.delete(a)
    db.commit()
    return {"message": "Deleted"}


# ── Admin: Schedule Slots ─────────────────────────────────────────────────────

@app.post("/admin/schedule-slots", response_model=ScheduleSlotOut)
def create_slot(payload: ScheduleSlotIn, db: Session = Depends(get_db),
                _: User = Depends(require_admin)):
    if db.get(TeacherAssignment, payload.assignment_id) is None:
        raise HTTPException(status_code=404, detail="Assignment not found")
    if db.get(Semester, payload.semester_id) is None:
        raise HTTPException(status_code=404, detail="Semester not found")
    if payload.time_end <= payload.time_start:
        raise HTTPException(status_code=422, detail="time_end must be after time_start")
    slot = ScheduleSlot(assignment_id=payload.assignment_id, semester_id=payload.semester_id,
                        day_of_week=payload.day_of_week, time_start=payload.time_start,
                        time_end=payload.time_end, room=payload.room)
    db.add(slot)
    db.commit()
    db.refresh(slot)
    return _slot_out(slot)


@app.get("/admin/schedule-slots", response_model=list[ScheduleSlotOut])
def list_slots(semester_id: int = Query(None), division_id: int = Query(None),
               teacher_id: str = Query(None), db: Session = Depends(get_db),
               _: User = Depends(get_current_user)):
    q = (
        select(ScheduleSlot)
        .join(TeacherAssignment, TeacherAssignment.id == ScheduleSlot.assignment_id)
        .options(
            joinedload(ScheduleSlot.assignment).joinedload(TeacherAssignment.subject),
            joinedload(ScheduleSlot.assignment).joinedload(TeacherAssignment.division),
            joinedload(ScheduleSlot.assignment).joinedload(TeacherAssignment.batch),
            joinedload(ScheduleSlot.assignment).joinedload(TeacherAssignment.teacher),
        )
    )
    if _is_set(semester_id):
        q = q.where(ScheduleSlot.semester_id == semester_id)
    if _is_set(division_id):
        q = q.where(TeacherAssignment.division_id == division_id)
    if _is_set(teacher_id):
        q = q.where(TeacherAssignment.teacher_user_id == teacher_id)
    rows = db.execute(q.order_by(ScheduleSlot.time_start)).scalars().all()
    return [_slot_out(slot) for slot in rows]


@app.put("/admin/schedule-slots/{slot_id}", response_model=ScheduleSlotOut)
def update_slot(slot_id: int, payload: ScheduleSlotIn, db: Session = Depends(get_db),
                _: User = Depends(require_admin)):
    slot = db.get(ScheduleSlot, slot_id)
    if not slot:
        raise HTTPException(status_code=404, detail="Not found")
    if db.get(TeacherAssignment, payload.assignment_id) is None:
        raise HTTPException(status_code=404, detail="Assignment not found")
    if db.get(Semester, payload.semester_id) is None:
        raise HTTPException(status_code=404, detail="Semester not found")
    if payload.time_end <= payload.time_start:
        raise HTTPException(status_code=422, detail="time_end must be after time_start")
    slot.assignment_id = payload.assignment_id
    slot.semester_id = payload.semester_id
    slot.day_of_week = payload.day_of_week
    slot.time_start = payload.time_start
    slot.time_end = payload.time_end
    slot.room = payload.room
    db.commit()
    db.refresh(slot)
    return _slot_out(slot)


@app.delete("/admin/schedule-slots/{slot_id}")
def delete_slot(slot_id: int, db: Session = Depends(get_db),
                _: User = Depends(require_admin)):
    slot = db.get(ScheduleSlot, slot_id)
    if not slot:
        raise HTTPException(status_code=404, detail="Not found")
    db.delete(slot)
    db.commit()
    return {"message": "Deleted"}


# ── Admin: Students ───────────────────────────────────────────────────────────

@app.post("/admin/students", response_model=UserOut)
def admin_create_student(payload: CreateStudentIn, db: Session = Depends(get_db),
                         _: User = Depends(require_admin)):
    _validate_division_and_batch(db, payload.division_id, payload.batch_id)
    if not STUDENT_ID_PATTERN.match(payload.student_id):
        raise HTTPException(status_code=422, detail="Invalid student ID format")
    if db.scalar(select(User).where(User.student_id == payload.student_id)):
        raise HTTPException(status_code=409, detail="Student ID already exists")
    raw_password = payload.password or secrets.token_urlsafe(12)
    student = User(full_name=payload.full_name, role=UserRole.student,
                   student_id=payload.student_id, password_hash=hash_password(raw_password))
    db.add(student)
    db.flush()
    if payload.division_id:
        db.add(DivisionStudent(student_user_id=student.id,
                               division_id=payload.division_id, batch_id=payload.batch_id))
    db.commit()
    db.refresh(student)
    return UserOut(id=student.id, full_name=student.full_name, role=student.role,
                   student_id=student.student_id)


@app.post("/admin/division-students")
def assign_student_to_division(payload: DivisionStudentIn, db: Session = Depends(get_db),
                                _: User = Depends(require_admin)):
    _validate_division_and_batch(db, payload.division_id, payload.batch_id)
    student = db.get(User, payload.student_user_id)
    if not student or student.role != UserRole.student:
        raise HTTPException(status_code=404, detail="Student not found")
    existing = db.scalar(select(DivisionStudent).where(
        and_(DivisionStudent.student_user_id == payload.student_user_id,
             DivisionStudent.division_id == payload.division_id)
    ))
    if existing:
        existing.batch_id = payload.batch_id
    else:
        db.add(DivisionStudent(student_user_id=payload.student_user_id,
                               division_id=payload.division_id, batch_id=payload.batch_id))
    db.commit()
    return {"message": "Assigned"}


# ── Admin: attendance override ────────────────────────────────────────────────

@app.post("/admin/sessions/{session_id}/attendance/override", response_model=AttendanceOut)
def admin_override_attendance(session_id: str, payload: AttendanceOverrideIn,
                               db: Session = Depends(get_db), admin: User = Depends(require_admin),
                               request: Request = None):
    session = db.get(LectureSession, session_id, with_for_update=True)
    if not session:
        raise HTTPException(status_code=404, detail="Session not found")
    if session.attendance_locked:
        raise HTTPException(status_code=409, detail="Attendance is locked")
    student = db.get(User, payload.student_user_id)
    if not student or student.role != UserRole.student:
        raise HTTPException(status_code=404, detail="Student not found")
    if not _student_is_in_session(db, student.id, session):
        raise HTTPException(status_code=403, detail="Student is not enrolled in this class")
    att = db.scalar(select(Attendance).where(
        and_(Attendance.session_id == session_id, Attendance.student_user_id == payload.student_user_id)
    ))
    audit_override(
        db, request, admin, session_id, student.id, att.is_present if att else None, payload.is_present, payload.reason,
    )
    if att is None:
        att = Attendance(session_id=session_id, student_user_id=payload.student_user_id,
                         presence_ratio=0.0, biometric_verified=False)
        db.add(att)
    att.is_present = payload.is_present
    att.overridden_by_teacher = True
    att.override_reason = payload.reason
    db.commit()
    db.refresh(att)
    return AttendanceOut(session_id=att.session_id, student_user_id=att.student_user_id,
                         presence_ratio=att.presence_ratio, is_present=att.is_present,
                         biometric_verified=att.biometric_verified)


def _apply_batch_attendance_decisions(
    db: Session,
    session: LectureSession,
    payload: list[dict],
    *,
    override_reason: str,
    request: Request | None = None,
    actor: User | None = None,
) -> int:
    """Persist final attendance decisions for enrolled students in one session."""
    student_ids = [
        item["student_id"]
        for item in payload
        if isinstance(item, dict) and isinstance(item.get("student_id"), str) and item.get("student_id")
    ]
    if not student_ids:
        return 0

    students = db.execute(
        select(User).where(User.student_id.in_(student_ids), User.role == UserRole.student)
    ).scalars().all()
    user_map = {u.student_id: u for u in students}

    assignment = session.assignment or (
        db.get(TeacherAssignment, session.assignment_id)
        if session.assignment_id is not None
        else None
    )
    enrolled_user_ids: set[str] = set()
    if assignment:
        enrolled_q = select(DivisionStudent.student_user_id).where(
            DivisionStudent.division_id == assignment.division_id
        )
        if assignment.batch_id:
            enrolled_q = enrolled_q.where(DivisionStudent.batch_id == assignment.batch_id)
        enrolled_user_ids = set(db.execute(enrolled_q).scalars().all())

    existing_att = {
        att.student_user_id: att
        for att in db.execute(select(Attendance).where(Attendance.session_id == session.id)).scalars().all()
    }

    updated = 0
    request_id = audit_request_id(request) if actor is not None else None
    for item in payload:
        if not isinstance(item, dict):
            continue
        s_id = item.get("student_id")
        if not isinstance(s_id, str):
            continue
        user = user_map.get(s_id)
        if not user or (assignment and user.id not in enrolled_user_ids):
            continue

        att = existing_att.get(user.id)
        is_pres = bool(item.get("is_present", False))
        if actor is not None:
            audit_override(
                db, request, actor, session.id, user.id,
                att.is_present if att else None, is_pres, override_reason,
                request_id=request_id,
            )
        if att is None:
            att = Attendance(
                session_id=session.id,
                student_user_id=user.id,
                presence_ratio=0.0,
                biometric_verified=False,
            )
            db.add(att)
            existing_att[user.id] = att

        if "verified" in item and item["verified"] is not None:
            att.biometric_verified = bool(item["verified"])
        att.is_present = is_pres
        att.presence_ratio = 1.0 if is_pres else 0.0
        att.overridden_by_teacher = True
        att.override_reason = override_reason
        updated += 1
    return updated


@app.post("/teacher/sessions/{session_id}/attendance/batch-submit")
def batch_submit_attendance(
    session_id: str,
    payload: list[OfflineDecisionIn],
    db: Session = Depends(get_db),
    teacher: User = Depends(require_role(UserRole.teacher)),
    request: Request = None,
):
    """Teacher phone submits final P/A list in one call at session end."""
    if len(payload) > 500:
        raise HTTPException(status_code=422, detail="Too many attendance decisions in one request")
    session = _get_own_session(db, session_id, teacher.id, lock=True)
    if session.attendance_locked:
        raise HTTPException(status_code=409, detail="Attendance is locked")

    decisions = [
        d.model_dump() if hasattr(d, "model_dump") else dict(d)
        for d in payload
    ]
    updated = _apply_batch_attendance_decisions(
        db,
        session,
        decisions,
        override_reason="BLE batch submit",
        request=request,
        actor=teacher,
    )
    db.commit()
    return {"message": f"{updated} attendance records saved"}


@app.post("/teacher/sessions/offline-sync", response_model=SessionOut)
def offline_sync_session(
    payload: OfflineSessionSyncRequest,
    db: Session = Depends(get_db),
    teacher: User = Depends(require_role(UserRole.teacher)),
    request: Request = None,
):
    """Atomically store an ended offline session (is_active=False) and its attendance."""
    assignment = db.get(TeacherAssignment, payload.assignment_id)
    if not assignment or assignment.teacher_user_id != teacher.id:
        raise HTTPException(status_code=404, detail="Assignment not found")

    starts_at = _to_naive_utc(payload.starts_at) or datetime.utcnow()
    ends_at = _to_naive_utc(payload.ends_at) or datetime.utcnow()
    if ends_at < starts_at:
        ends_at = starts_at

    session = None
    if payload.starts_at is not None:
        session = db.scalar(
            select(LectureSession).where(
                and_(
                    LectureSession.teacher_user_id == teacher.id,
                    LectureSession.assignment_id == payload.assignment_id,
                    LectureSession.starts_at == starts_at,
                    LectureSession.is_active.is_(False),
                )
            )
        )

    if session is not None:
        if session.attendance_locked:
            raise HTTPException(status_code=409, detail="Attendance is locked")
        session.subject = payload.subject
        session.ends_at = ends_at
    else:
        session = LectureSession(
            subject=payload.subject,
            teacher_user_id=teacher.id,
            token=secrets.token_hex(8),
            assignment_id=payload.assignment_id,
            starts_at=starts_at,
            ends_at=ends_at,
            is_active=False,
            finalization_open=False,
        )
        db.add(session)
        db.flush()

    decisions = [
        d.model_dump() if hasattr(d, "model_dump") else dict(d)
        for d in payload.decisions
    ]
    if decisions:
        _apply_batch_attendance_decisions(
            db,
            session,
            decisions,
            override_reason="BLE offline batch submit",
            request=request,
            actor=teacher,
        )

    db.commit()
    db.refresh(session)
    return _session_out(session)


@app.get("/teacher/me/schedule/today/slots")
def teacher_today_slots_mobile(db: Session = Depends(get_db),
                               teacher: User = Depends(require_role(UserRole.teacher))):
    """Today's schedule with full detail for mobile app start-session flow."""
    today = _now_ist().weekday()  # IST
    sem = db.scalar(select(Semester).where(Semester.is_active.is_(True)))
    if not sem:
        return []
    slots = db.execute(
        select(ScheduleSlot)
        .join(TeacherAssignment, TeacherAssignment.id == ScheduleSlot.assignment_id)
        .options(
            joinedload(ScheduleSlot.assignment).joinedload(TeacherAssignment.subject),
            joinedload(ScheduleSlot.assignment).joinedload(TeacherAssignment.division),
            joinedload(ScheduleSlot.assignment).joinedload(TeacherAssignment.batch),
        )
        .where(
            and_(
                ScheduleSlot.day_of_week == today,
                ScheduleSlot.semester_id == sem.id,
                TeacherAssignment.teacher_user_id == teacher.id,
            )
        ).order_by(ScheduleSlot.time_start)
    ).scalars().all()
    div_ids = {slot.assignment.division_id for slot in slots if slot.assignment}
    div_students: dict[int, list[tuple[str, str, int | None]]] = {}
    if div_ids:
        ds_rows = db.execute(
            select(
                DivisionStudent.division_id,
                DivisionStudent.batch_id,
                User.student_id,
                User.full_name,
            )
            .join(User, DivisionStudent.student_user_id == User.id)
            .where(DivisionStudent.division_id.in_(div_ids))
            .order_by(User.student_id)
        ).all()
        for div_id, batch_id, sid, fname in ds_rows:
            if sid:
                div_students.setdefault(div_id, []).append((sid, fname, batch_id))

    result = []
    for slot in slots:
        a = slot.assignment
        roster = [
            {"student_id": sid, "student_name": fname}
            for sid, fname, b_id in div_students.get(a.division_id, [])
            if a.batch_id is None or b_id == a.batch_id
        ]
        result.append({
            "slot_id": slot.id,
            "assignment_id": slot.assignment_id,
            "subject_name": a.subject.name if a.subject else "",
            "subject_code": a.subject.code if a.subject else "",
            "division_id": a.division_id,
            "batch_id": a.batch_id,
            "division_label": a.division.label if a.division else "",
            "batch_label": a.batch.label if a.batch else None,
            "time_start": slot.time_start,
            "time_end": slot.time_end,
            "room": slot.room,
            "subject_type": a.subject.subject_type if a.subject else "lecture",
            "start_student_id": a.division.start_student_id if a.division else None,
            "end_student_id": a.division.end_student_id if a.division else None,
            "roster": roster,
        })
    return result


# ── Helpers ───────────────────────────────────────────────────────────────────

def _get_own_session(db, session_id, teacher_id, *, lock=False):
    query = (
        select(LectureSession)
        .options(
            joinedload(LectureSession.assignment).joinedload(TeacherAssignment.subject),
            joinedload(LectureSession.assignment).joinedload(TeacherAssignment.division),
            joinedload(LectureSession.assignment).joinedload(TeacherAssignment.batch),
        )
        .where(LectureSession.id == session_id, LectureSession.teacher_user_id == teacher_id)
    )
    if lock:
        query = query.with_for_update(of=LectureSession)
    session = db.scalars(query).first()
    if not session:
        raise HTTPException(status_code=404, detail="Session not found")
    return session


def _student_is_in_session(db, student_user_id: str, session: LectureSession) -> bool:
    assignment = session.assignment
    if assignment is None:
        return False
    q = select(DivisionStudent).where(
        and_(
            DivisionStudent.student_user_id == student_user_id,
            DivisionStudent.division_id == assignment.division_id,
        )
    )
    if assignment.batch_id is not None:
        q = q.where(DivisionStudent.batch_id == assignment.batch_id)
    return db.scalar(q) is not None


def _session_out(s: LectureSession) -> SessionOut:
    subject_code = None
    start_student_id = None
    end_student_id = None
    division_id = None
    batch_id = None
    if s.assignment:
        division_id = s.assignment.division_id
        batch_id = s.assignment.batch_id
        if s.assignment.subject:
            subject_code = s.assignment.subject.code
        if s.assignment.division:
            start_student_id = s.assignment.division.start_student_id
            end_student_id = s.assignment.division.end_student_id
    return SessionOut(id=s.id, subject=s.subject, subject_code=subject_code, token=s.token,
                      teacher_user_id=s.teacher_user_id, assignment_id=s.assignment_id,
                      starts_at=s.starts_at, ends_at=s.ends_at, is_active=s.is_active,
                      finalization_open=s.finalization_open,
                      attendance_locked=s.attendance_locked or False,
                      attendance_review_required=s.attendance_review_required,
                      start_student_id=start_student_id,
                      end_student_id=end_student_id,
                      division_id=division_id,
                      batch_id=batch_id)


def _sem_out(s: Semester) -> SemesterOut:
    return SemesterOut(id=s.id, name=s.name,
                       start_date=str(s.start_date), end_date=str(s.end_date),
                       is_active=s.is_active)


def _div_out(d: Division) -> DivisionOut:
    return DivisionOut(id=d.id, branch_id=d.branch_id, year=d.year,
                       div_number=d.div_number, label=d.label,
                       branch_code=d.branch.code if d.branch else "",
                       start_student_id=d.start_student_id,
                       end_student_id=d.end_student_id)


def _assignment_out(a: TeacherAssignment) -> AssignmentOut:
    return AssignmentOut(
        id=a.id, teacher_user_id=a.teacher_user_id,
        teacher_name=a.teacher.full_name if a.teacher else "",
        subject_id=a.subject_id,
        subject_name=a.subject.name if a.subject else "",
        subject_code=a.subject.code if a.subject else "",
        division_id=a.division_id,
        division_label=a.division.label if a.division else "",
        batch_id=a.batch_id,
        batch_label=a.batch.label if a.batch else None,
    )


def _slot_out(slot: ScheduleSlot) -> ScheduleSlotOut:
    a = slot.assignment
    return ScheduleSlotOut(
        id=slot.id, assignment_id=slot.assignment_id, semester_id=slot.semester_id,
        day_of_week=slot.day_of_week, time_start=slot.time_start, time_end=slot.time_end,
        room=slot.room,
        subject_name=a.subject.name if a and a.subject else "",
        subject_code=a.subject.code if a and a.subject else "",
        division_label=a.division.label if a and a.division else "",
        batch_label=a.batch.label if a and a.batch else None,
        teacher_name=a.teacher.full_name if a and a.teacher else "",
    )


def _build_summary(db, session: LectureSession) -> SessionAttendanceSummary:
    # Get all students enrolled in the assignment's division (and batch if set)
    assignment = session.assignment
    if assignment:
        q = (
            select(User)
            .join(DivisionStudent, DivisionStudent.student_user_id == User.id)
            .where(DivisionStudent.division_id == assignment.division_id)
        )
        if assignment.batch_id:
            q = q.where(DivisionStudent.batch_id == assignment.batch_id)
        all_students = db.execute(q.order_by(User.student_id)).scalars().all()
    else:
        # Fallback: only students with detections or attendance records
        all_students = db.execute(
            select(User)
            .join(Detection, Detection.student_user_id == User.id)
            .where(Detection.session_id == session.id)
            .distinct()
            .order_by(User.student_id)
        ).scalars().all()

    if not all_students:
        return SessionAttendanceSummary(
            session_id=session.id, subject=session.subject,
            starts_at=session.starts_at, ends_at=session.ends_at,
            total_students=0, present_students=0, records=[],
            attendance_review_required=session.attendance_review_required,
        )

    # Pre-calculate 30-second elapsed windows once
    ref_time = session.ends_at or datetime.utcnow()
    total_windows = max(1, int((ref_time - session.starts_at).total_seconds() // 30))

    # Batch-fetch all attendance records for this session in 1 query
    att_map = {
        att.student_user_id: att
        for att in db.execute(
            select(Attendance).where(Attendance.session_id == session.id)
        ).scalars().all()
    }

    # Batch-fetch all detection counts for this session in 1 query
    det_stmt = (
        select(
            Detection.student_user_id,
            func.count(Detection.id).label("total_count"),
            func.count(Detection.id).filter(Detection.proximity_ok.is_(True)).label("valid_count"),
        )
        .where(Detection.session_id == session.id)
        .group_by(Detection.student_user_id)
    )
    det_map = {
        row.student_user_id: (row.total_count, row.valid_count)
        for row in db.execute(det_stmt).all()
    }

    records, present = [], 0
    for user in all_students:
        dc, valid_count = det_map.get(user.id, (0, 0))
        ratio = min(1.0, round(valid_count / total_windows, 3))
        att = att_map.get(user.id)
        if att is None:
            # No attendance record means biometric not done → absent
            is_present = False
            bio, overridden, reason = False, False, None
        else:
            bio, overridden, reason = att.biometric_verified, att.overridden_by_teacher, att.override_reason
            if overridden:
                # Teacher manually set the status – respect it
                ratio, is_present = att.presence_ratio, att.is_present
            elif session.attendance_review_required:
                ratio, is_present = max(ratio, att.presence_ratio or 0.0), False
            else:
                is_present = (ratio >= 0.75) and bio

        if is_present:
            present += 1

        records.append(AttendanceStudentSummary(
            student_user_id=user.id, student_id=user.student_id, student_name=user.full_name,
            detection_count=dc, presence_ratio=ratio, is_present=is_present,
            biometric_verified=bio, overridden_by_teacher=overridden, override_reason=reason,
        ))

    return SessionAttendanceSummary(session_id=session.id, subject=session.subject,
                                    starts_at=session.starts_at, ends_at=session.ends_at,
                                    total_students=len(records), present_students=present,
                                    records=records,
                                    attendance_review_required=session.attendance_review_required)
