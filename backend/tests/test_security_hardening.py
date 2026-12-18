from datetime import datetime, timedelta

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import create_engine
from sqlalchemy.orm import Session
from sqlalchemy.pool import StaticPool

from app.auth import create_access_token, hash_password
from app.config import Settings, settings
from app.database import Base, get_db
from app.main import _sanitize_excel_cell, app
from app.models import (
    Branch,
    Division,
    DivisionStudent,
    Session as LectureSession,
    Subject,
    TeacherAssignment,
    User,
    UserRole,
)

ORIGIN = "https://attendance.example.test"


@pytest.fixture
def sec_client(monkeypatch):
    engine = create_engine(
        "sqlite://",
        connect_args={"check_same_thread": False},
        poolclass=StaticPool,
    )
    Base.metadata.create_all(engine)

    with Session(engine) as db:
        branch = Branch(code="CE", name="Computer Engineering")
        db.add(branch)
        db.flush()
        div_assigned = Division(
            branch_id=branch.id, year=1, div_number=1, label="CE-1",
        )
        div_other = Division(
            branch_id=branch.id, year=1, div_number=2, label="CE-2",
        )
        db.add_all([div_assigned, div_other])
        db.flush()

        subj = Subject(code='CS"101\r\nX', name="Intro", subject_type="lecture")
        db.add(subj)
        db.flush()

        teacher = User(
            id="teacher-1",
            full_name="Teacher One",
            role=UserRole.teacher,
            teacher_id="T001",
            password_hash=hash_password("ValidPass1!"),
        )
        student = User(
            id="student-1",
            full_name="Student One",
            role=UserRole.student,
            student_id="25CE001",
            password_hash=hash_password("ValidPass1!"),
        )
        admin = User(
            id="admin-1",
            full_name="Admin One",
            role=UserRole.admin,
            admin_id="ADMIN001",
            password_hash=hash_password("ValidPass1!"),
            is_super_admin=True,
        )
        db.add_all([teacher, student, admin])
        db.flush()

        assignment = TeacherAssignment(
            teacher_user_id=teacher.id,
            subject_id=subj.id,
            division_id=div_assigned.id,
        )
        db.add(assignment)
        db.add(DivisionStudent(student_user_id=student.id, division_id=div_assigned.id))
        db.commit()

        ids = {
            "div_assigned": div_assigned.id,
            "div_other": div_other.id,
            "assignment_id": assignment.id,
        }

    def test_db():
        with Session(engine) as db:
            yield db

    monkeypatch.setattr(settings, "web_origins", [ORIGIN])
    monkeypatch.setitem(app.dependency_overrides, get_db, test_db)
    yield TestClient(app, base_url=ORIGIN), engine, ids
    app.dependency_overrides.clear()
    engine.dispose()


def test_production_secret_and_algorithm_validation():
    with pytest.raises(RuntimeError):
        Settings(app_env="production", jwt_secret="change-this-in-production").assert_safe_for_production()
    with pytest.raises(RuntimeError):
        Settings(app_env="production", jwt_secret="too-short").assert_safe_for_production()
    with pytest.raises(ValueError):
        Settings(app_env="production", jwt_algorithm="none")

    Settings(
        app_env="production",
        jwt_secret="0123456789abcdef0123456789abcdef",
        jwt_algorithm="HS256",
    ).assert_safe_for_production()


def test_security_headers_and_cors_allow_x_ble_web(sec_client):
    client, _, _ = sec_client
    login = client.post("/auth/login", json={"identifier": "T001", "password": "ValidPass1!"})
    assert login.status_code == 200
    assert login.headers["x-content-type-options"] == "nosniff"
    assert login.headers["x-frame-options"] == "DENY"
    assert login.headers["referrer-policy"] == "no-referrer"
    assert login.headers["cache-control"] == "no-store"

    preflight = client.options(
        "/auth/web/login",
        headers={
            "Origin": "http://localhost:5173",
            "Access-Control-Request-Method": "POST",
            "Access-Control-Request-Headers": "content-type,x-ble-web",
        },
    )
    assert preflight.status_code == 200
    assert preflight.headers.get("access-control-allow-credentials") == "true"
    assert "x-ble-web" in preflight.headers.get("access-control-allow-headers", "").lower()


def test_change_password_revokes_existing_jwt_and_browser_sessions(sec_client):
    client, _, _ = sec_client
    login = client.post("/auth/login", json={"identifier": "T001", "password": "ValidPass1!"})
    old_jwt = {"Authorization": f"Bearer {login.json()['access_token']}"}

    web = {"Origin": ORIGIN, "X-BLE-Web": "1"}
    assert client.post(
        "/auth/web/login",
        json={"identifier": "T001", "password": "ValidPass1!"},
        headers=web,
    ).status_code == 204
    old_cookie = client.cookies.get("ble_session")

    # Non-string or oversized password returns 422 rather than 500
    assert client.post(
        "/auth/change-password",
        json={"old_password": ["bad"], "new_password": "ValidPass2!"},
        headers=old_jwt,
    ).status_code == 422
    assert client.post(
        "/auth/change-password",
        json={"old_password": "ValidPass1!", "new_password": "x" * 129},
        headers=old_jwt,
    ).status_code == 422

    changed = client.post(
        "/auth/change-password",
        json={"old_password": "ValidPass1!", "new_password": "ValidPass2!"},
        headers=old_jwt,
    )
    assert changed.status_code == 200

    # Both previously issued Bearer JWT and BrowserSession cookie are now invalid.
    assert client.get("/auth/me", headers=old_jwt).status_code == 401
    assert client.get("/auth/me", headers={"Cookie": f"ble_session={old_cookie}"}).status_code == 401


def test_face_register_cannot_overwrite_existing_face_and_rejects_bad_vectors(sec_client):
    client, _, _ = sec_client
    token = create_access_token("student-1")
    headers = {"Authorization": f"Bearer {token}"}

    # Reject booleans, strings, and empty arrays cleanly
    for bad in ([], [True, False], ["not-a-float"]):
        resp = client.post("/auth/register-face", json={"embedding": bad}, headers=headers)
        assert resp.status_code == 422

    assert client.post("/auth/register-face", json={"embedding": [0.1, 0.2]}, headers=headers).status_code == 200
    # Overwriting via /auth/register-face must fail with 409 so re-register-face similarity check applies.
    overwrite = client.post("/auth/register-face", json={"embedding": [9.9, 9.9]}, headers=headers)
    assert overwrite.status_code == 409

    mismatch = client.post("/auth/re-register-face", json={"embedding": [5.0, 5.0]}, headers=headers)
    assert mismatch.status_code == 400


def test_teacher_student_creation_scoped_to_assigned_divisions(sec_client):
    client, _, ids = sec_client
    headers = {"Authorization": f"Bearer {create_access_token('teacher-1')}"}

    forbidden = client.post(
        "/teacher/students",
        json={
            "full_name": "Unauthorized Add",
            "student_id": "25CE099",
            "division_id": ids["div_other"],
        },
        headers=headers,
    )
    assert forbidden.status_code == 403

    allowed = client.post(
        "/teacher/students",
        json={
            "full_name": "Allowed Add",
            "student_id": "25CE099",
            "division_id": ids["div_assigned"],
        },
        headers=headers,
    )
    assert allowed.status_code == 200


def test_detection_rssi_bounds_and_stale_session_blocks_finalization(sec_client):
    client, engine, ids = sec_client
    student_headers = {"Authorization": f"Bearer {create_access_token('student-1')}"}
    teacher_headers = {"Authorization": f"Bearer {create_access_token('teacher-1')}"}

    # Future start time rejected
    future = (datetime.utcnow() + timedelta(hours=2)).isoformat()
    assert client.post(
        "/sessions",
        json={"subject": "Intro", "assignment_id": ids["assignment_id"], "starts_at": future},
        headers=teacher_headers,
    ).status_code == 422

    # Stale >2h session auto-closed on lookup must also close finalization_open
    with Session(engine) as db:
        stale = LectureSession(
            id="stale-sess",
            subject="Intro",
            teacher_user_id="teacher-1",
            assignment_id=ids["assignment_id"],
            token="deadbeef00001111",
            starts_at=datetime.utcnow() - timedelta(hours=3),
            is_active=True,
            finalization_open=True,
            attendance_review_required=True,
        )
        db.add(stale)
        db.commit()

    assert client.get("/sessions/active", headers=student_headers).status_code == 404
    assert client.post(
        "/attendance/finalize",
        json={"session_id": "stale-sess", "biometric_verified": True},
        headers=student_headers,
    ).status_code == 409

    # RSSI out-of-range rejected cleanly
    assert client.post(
        "/detections",
        json={"session_id": "stale-sess", "rssi": 50, "proximity_ok": True},
        headers=student_headers,
    ).status_code == 422


def test_export_blocks_unreviewed_zero_row_session_and_sanitizes_headers(sec_client):
    client, engine, ids = sec_client
    teacher_headers = {"Authorization": f"Bearer {create_access_token('teacher-1')}"}
    now = datetime.utcnow()
    today = now.strftime("%Y-%m-%d")

    with Session(engine) as db:
        db.add(
            LectureSession(
                id="ended-unreviewed",
                subject="Intro",
                teacher_user_id="teacher-1",
                assignment_id=ids["assignment_id"],
                token="cafe0000beef1111",
                starts_at=now - timedelta(hours=1),
                ends_at=now,
                is_active=False,
                finalization_open=False,
                attendance_locked=False,
                attendance_review_required=True,
            )
        )
        db.commit()

    blocked = client.get(
        f"/teacher/attendance/export?assignment_id={ids['assignment_id']}&from_date={today}&to_date={today}",
        headers=teacher_headers,
    )
    assert blocked.status_code == 409

    # Malformed dates return 422 instead of 500
    assert client.get(
        f"/teacher/attendance/export?assignment_id={ids['assignment_id']}&from_date=not-a-date&to_date={today}",
        headers=teacher_headers,
    ).status_code == 422

    # Review all students via batch-submit, then lock -> export succeeds cleanly
    assert client.post(
        "/teacher/sessions/ended-unreviewed/attendance/batch-submit",
        json=[{"student_id": "25CE001", "is_present": True}],
        headers=teacher_headers,
    ).status_code == 200
    assert client.post("/teacher/sessions/ended-unreviewed/lock", headers=teacher_headers).status_code == 200
    exported = client.get(
        f"/teacher/attendance/export?assignment_id={ids['assignment_id']}&from_date={today}&to_date={today}",
        headers=teacher_headers,
    )
    assert exported.status_code == 200
    disp = exported.headers["content-disposition"]
    assert "\r" not in disp and "\n" not in disp

    assert _sanitize_excel_cell("=CMD|' /C calc'!A0") == "'=CMD|' /C calc'!A0"
    assert _sanitize_excel_cell("+1234") == "'+1234"
    assert _sanitize_excel_cell("25CE001") == "25CE001"


def test_body_size_limits_and_register_rate_limit(sec_client):
    client, _, _ = sec_client
    assert client.post("/auth/web/login", content=b"x" * 9000).status_code == 413
    assert client.post("/auth/register", content=b"x" * 9000).status_code == 413
    assert client.post("/auth/change-password", content=b"x" * 5000).status_code == 413

    for idx in range(10):
        resp = client.post(
            "/auth/register",
            json={
                "full_name": "Student User",
                "role": "student",
                "identifier": f"25CE{200 + idx}",
                "password": "ValidPass1!",
            },
        )
        assert resp.status_code == 200
    rate_limited = client.post(
        "/auth/register",
        json={
            "full_name": "Student User",
            "role": "student",
            "identifier": "25CE299",
            "password": "ValidPass1!",
        },
    )
    assert rate_limited.status_code == 429


def test_direct_stale_session_closure_and_admin_validation(sec_client):
    client, engine, ids = sec_client
    teacher_headers = {"Authorization": f"Bearer {create_access_token('teacher-1')}"}
    student_headers = {"Authorization": f"Bearer {create_access_token('student-1')}"}
    admin_headers = {"Authorization": f"Bearer {create_access_token('admin-1')}"}

    with Session(engine) as db:
        db.add(
            LectureSession(
                id="stale-direct-sess",
                subject="OldDirect",
                teacher_user_id="teacher-1",
                assignment_id=ids["assignment_id"],
                token="bead111122223333",
                starts_at=datetime.utcnow() - timedelta(hours=3),
                is_active=True,
                finalization_open=True,
            )
        )
        db.commit()

    assert client.post(
        "/detections",
        json={"session_id": "stale-direct-sess", "rssi": -55, "proximity_ok": True},
        headers=student_headers,
    ).status_code == 404
    assert client.post(
        "/teacher/sessions/stale-direct-sess/open-finalization",
        headers=teacher_headers,
    ).status_code == 409
    assert client.post(
        "/attendance/finalize",
        json={"session_id": "stale-direct-sess", "biometric_verified": True},
        headers=student_headers,
    ).status_code == 409

    # Admin foreign-key and bounds validation
    assert client.post(
        "/admin/divisions",
        json={"branch_id": 999999, "year": 2, "div_number": 1, "label": "X"},
        headers=admin_headers,
    ).status_code == 404
    assert client.post(
        "/admin/batches",
        json={"division_id": 999999, "label": "B1"},
        headers=admin_headers,
    ).status_code == 404
    assert client.post(
        "/admin/schedule-slots",
        json={
            "assignment_id": ids["assignment_id"],
            "semester_id": 999999,
            "day_of_week": 1,
            "time_start": "10:00",
            "time_end": "11:00",
        },
        headers=admin_headers,
    ).status_code == 404
    assert client.post(
        "/admin/schedule-slots",
        json={
            "assignment_id": ids["assignment_id"],
            "semester_id": 1,
            "day_of_week": 9,
            "time_start": "10:00",
            "time_end": "11:00",
        },
        headers=admin_headers,
    ).status_code == 422

    # Typed batch-submit rejects non-boolean verified values
    assert client.post(
        "/teacher/sessions/stale-direct-sess/attendance/batch-submit",
        json=[{"student_id": "25CE001", "is_present": True, "verified": "not-a-bool"}],
        headers=teacher_headers,
    ).status_code == 422
