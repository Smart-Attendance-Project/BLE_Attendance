from datetime import datetime, timedelta, timezone

import pytest
from fastapi import HTTPException

from app.main import (
    _build_summary,
    _now_ist,
    register_face,
    re_register_face,
    _session_out,
    _student_is_in_session,
    batch_submit_attendance,
    end_session,
    get_active_session,
    login,
    offline_sync_session,
    start_session,
    submit_detection_batch,
    teacher_today_schedule,
    teacher_today_slots_mobile,
)
from app.models import Attendance, Detection, ScheduleSlot, Session as LectureSession
from app.schemas import (
    BatchDetectionIn,
    LoginRequest,
    OfflineDecisionIn,
    OfflineSessionSyncRequest,
    SessionCreateRequest,
)
from app.services import record_student_observation
from tests.conftest import make_session


def test_student_is_allowed_in_division_scoped_lecture(world, db):
    session = make_session(db, world["lecture_assignment"])

    assert _student_is_in_session(db, world["in_range"].id, session)
    assert not _student_is_in_session(db, world["other_division_student"].id, session)
    # Range boundaries are enforced by the BLE batch endpoint; enrollment
    # itself remains division-scoped so attendance summaries include the full
    # class roster.
    assert _student_is_in_session(db, world["out_of_range"].id, session)


def test_batch_assignment_requires_matching_batch(world, db):
    session = make_session(db, world["batch_assignment"])

    assert _student_is_in_session(db, world["batch_a_student"].id, session)
    assert not _student_is_in_session(db, world["batch_b_student"].id, session)
    assert not _student_is_in_session(db, world["in_range"].id, session)


def test_student_cannot_discover_session_from_another_division(world, db):
    session = make_session(db, world["other_division_assignment"])

    assert get_active_session(db=db, current_user=world["other_division_student"]).id == session.id
    with pytest.raises(HTTPException) as exc:
        get_active_session(db=db, current_user=world["in_range"])
    assert exc.value.status_code == 404


def test_batch_student_only_discovers_matching_batch_session(world, db):
    session = make_session(db, world["batch_assignment"])

    assert get_active_session(db=db, current_user=world["batch_a_student"]).id == session.id
    with pytest.raises(HTTPException) as exc:
        get_active_session(db=db, current_user=world["batch_b_student"])
    assert exc.value.status_code == 404


def test_teacher_only_discovers_own_active_session(world, db):
    make_session(db, world["other_teacher_assignment"], session_id="other-session")

    with pytest.raises(HTTPException) as exc:
        get_active_session(db=db, current_user=world["teacher"])
    assert exc.value.status_code == 404
    assert get_active_session(
        db=db, current_user=world["other_teacher"]
    ).id == "other-session"


def test_detection_batch_enforces_student_range_and_class_scope(world, db):
    session = make_session(db, world["lecture_assignment"])
    payload = BatchDetectionIn(
        detections=[
            {
                "session_id": session.id,
                "student_identifier": "25CE010",
                "rssi": -55,
            },
            {
                "session_id": session.id,
                "student_identifier": "25CE009",
                "rssi": -55,
            },
            {
                "session_id": session.id,
                "student_identifier": "25IT001",
                "rssi": -55,
            },
            {
                "session_id": session.id,
                "student_identifier": "25CE999",
                "rssi": -55,
            },
        ]
    )

    result = submit_detection_batch(payload, db=db, teacher=world["teacher"])

    assert result == {"message": "1 detections recorded"}
    detections = db.query(Detection).filter_by(session_id=session.id).all()
    assert [d.student_user_id for d in detections] == [world["in_range"].id]


def test_detection_batch_rejects_inactive_and_foreign_teacher_sessions(world, db):
    inactive = make_session(db, world["lecture_assignment"], active=False)
    foreign = make_session(db, world["other_teacher_assignment"], session_id="foreign")
    payload = BatchDetectionIn(
        detections=[
            {"session_id": inactive.id, "student_identifier": "25CE010", "rssi": -50},
            {"session_id": foreign.id, "student_identifier": "25CE010", "rssi": -50},
        ]
    )

    result = submit_detection_batch(payload, db=db, teacher=world["teacher"])

    assert result == {"message": "0 detections recorded"}
    assert db.query(Detection).count() == 0


def test_batch_submit_is_scoped_to_enrolled_batch_and_is_idempotent(world, db):
    session = make_session(db, world["batch_assignment"])
    payload = [
        {"student_id": "25CE011", "is_present": True},
        {"student_id": "25CE012", "is_present": True},
        {"student_id": "25CE010", "is_present": True},
        {"student_id": "unknown", "is_present": True},
    ]

    result = batch_submit_attendance(session.id, payload, db=db, teacher=world["teacher"])
    assert result == {"message": "1 attendance records saved"}
    records = db.query(Attendance).filter_by(session_id=session.id).all()
    assert len(records) == 1
    assert records[0].student_user_id == world["batch_a_student"].id

    result = batch_submit_attendance(
        session.id,
        [{"student_id": "25CE011", "is_present": False}],
        db=db,
        teacher=world["teacher"],
    )
    assert result == {"message": "1 attendance records saved"}
    records = db.query(Attendance).filter_by(session_id=session.id).all()
    assert len(records) == 1
    assert records[0].is_present is False


def test_batch_submit_empty_payload_is_safe(world, db):
    session = make_session(db, world["lecture_assignment"])

    assert batch_submit_attendance(session.id, [], db=db, teacher=world["teacher"]) == {
        "message": "0 attendance records saved"
    }
    assert db.query(Attendance).count() == 0


def test_batch_submit_rejects_locked_attendance(world, db):
    session = make_session(db, world["lecture_assignment"])
    session.attendance_locked = True
    db.commit()

    with pytest.raises(HTTPException) as exc:
        batch_submit_attendance(
            session.id,
            [{"student_id": "25CE010", "is_present": True}],
            db=db,
            teacher=world["teacher"],
        )
    assert exc.value.status_code == 409


def test_summary_contains_all_students_but_only_assignment_batch(world, db):
    session = make_session(db, world["batch_assignment"], minutes_old=1)
    db.add(Detection(
        session_id=session.id,
        student_user_id=world["batch_a_student"].id,
        rssi=-45,
        proximity_ok=True,
    ))
    db.add(Detection(
        session_id=session.id,
        student_user_id=world["batch_b_student"].id,
        rssi=-45,
        proximity_ok=True,
    ))
    db.commit()

    summary = _build_summary(db, session)

    assert summary.total_students == 1
    assert [record.student_id for record in summary.records] == ["25CE011"]
    assert summary.records[0].detection_count == 1


def test_summary_marks_missing_attendance_as_absent(world, db):
    session = make_session(db, world["lecture_assignment"])

    summary = _build_summary(db, session)

    assert summary.total_students == 4
    assert summary.present_students == 0
    assert all(record.is_present is False for record in summary.records)
    assert all(record.biometric_verified is False for record in summary.records)


def test_summary_counts_only_proximity_valid_detections(world, db):
    session = make_session(db, world["lecture_assignment"], minutes_old=5)
    for _ in range(8):
        db.add(Detection(
            session_id=session.id,
            student_user_id=world["in_range"].id,
            rssi=-45,
            proximity_ok=True,
        ))
    for _ in range(2):
        db.add(Detection(
            session_id=session.id,
            student_user_id=world["in_range"].id,
            rssi=-100,
            proximity_ok=False,
        ))
    db.add(Attendance(
        session_id=session.id,
        student_user_id=world["in_range"].id,
        biometric_verified=True,
        is_present=True,
    ))
    db.commit()

    summary = _build_summary(db, session)
    record = next(record for record in summary.records if record.student_id == "25CE010")

    assert record.detection_count == 10
    assert record.presence_ratio == 0.8
    assert record.is_present is True


def test_student_observations_require_teacher_review(world, db):
    session = make_session(db, world["lecture_assignment"], minutes_old=5)
    for _ in range(8):
        db.add(Detection(
            session_id=session.id,
            student_user_id=world["in_range"].id,
            rssi=-45,
            proximity_ok=True,
        ))
    db.commit()

    attendance = record_student_observation(
        db, session.id, world["in_range"].id, biometric_reported=False
    )
    assert attendance.presence_ratio == 0.8
    assert attendance.is_present is False

    attendance = record_student_observation(
        db, session.id, world["in_range"].id, biometric_reported=True
    )
    assert attendance.biometric_verified is True
    assert attendance.is_present is False
    assert attendance.finalized_at is not None


def test_teacher_override_is_preserved_in_summary(world, db):
    session = make_session(db, world["lecture_assignment"])
    db.add(Attendance(
        session_id=session.id,
        student_user_id=world["in_range"].id,
        presence_ratio=0.0,
        is_present=True,
        biometric_verified=False,
        overridden_by_teacher=True,
        override_reason="Present in classroom",
    ))
    db.commit()

    summary = _build_summary(db, session)
    record = next(record for record in summary.records if record.student_id == "25CE010")

    assert record.is_present is True
    assert record.overridden_by_teacher is True
    assert record.override_reason == "Present in classroom"


def test_session_output_contains_assignment_scope_metadata(world, db):
    session = make_session(db, world["lecture_assignment"])

    output = _session_out(session)

    assert output.subject_code == "CS201"
    assert output.division_id == world["ce"].id
    assert output.batch_id is None
    assert output.start_student_id == "25CE010"
    assert output.end_student_id == "25CE040"


def test_teacher_schedule_is_filtered_and_ordered(world, db):
    today = datetime.now().weekday()
    db.add_all([
        ScheduleSlot(
            assignment_id=world["lecture_assignment"].id,
            semester_id=world["semester"].id,
            day_of_week=today,
            time_start="11:00",
            time_end="12:00",
            room="B",
        ),
        ScheduleSlot(
            assignment_id=world["batch_assignment"].id,
            semester_id=world["semester"].id,
            day_of_week=today,
            time_start="09:00",
            time_end="10:00",
            room="A",
        ),
        ScheduleSlot(
            assignment_id=world["other_teacher_assignment"].id,
            semester_id=world["semester"].id,
            day_of_week=(today + 1) % 7,
            time_start="08:00",
            time_end="09:00",
            room="C",
        ),
    ])
    db.commit()

    slots = teacher_today_schedule(db=db, teacher=world["teacher"])

    assert [(slot.time_start, slot.room) for slot in slots] == [
        ("09:00", "A"),
        ("11:00", "B"),
    ]


def test_login_returns_sorted_division_ids_and_enrollment_scope(world, db):
    response = login(
        LoginRequest(identifier="25CE010", password="Pass@123"),
        db=db,
    )

    assert response.role.value == "student"
    assert response.division_ids == [world["ce"].id]
    assert len(response.enrollments) == 1
    assert response.enrollments[0].division_id == world["ce"].id
    assert response.enrollments[0].batch_id is None
    assert response.access_token


def test_login_rejects_bad_password(world, db):
    with pytest.raises(HTTPException) as exc:
        login(LoginRequest(identifier="25CE010", password="wrong"), db=db)
    assert exc.value.status_code == 401


def test_active_session_lookup_returns_latest_matching_session(world, db):
    older = make_session(
        db,
        world["lecture_assignment"],
        session_id="older",
        minutes_old=20,
    )
    newer = make_session(
        db,
        world["lecture_assignment"],
        session_id="newer",
        minutes_old=2,
    )

    found = get_active_session(db=db, current_user=world["in_range"])

    assert older.id != newer.id
    assert found.id == newer.id



def test_face_registration_and_reregistration_within_limit(world, db):
    student = world["in_range"]
    student.face_embedding = None
    student.face_reg_timestamps = []
    db.commit()

    emb1 = [0.1] * 128
    res1 = register_face({"embedding": emb1}, db=db, user=student)
    assert res1["face_registered"] is True
    assert len(student.face_reg_timestamps) == 1

    emb2 = [0.12] * 128  # very close distance
    res2 = re_register_face({"embedding": emb2}, db=db, user=student)
    assert res2["face_registered"] is True
    assert len(student.face_reg_timestamps) == 2


def test_face_registration_limit_enforces_429(world, db):
    student = world["in_range"]
    student.face_embedding = [[0.1] * 128]
    now = datetime.now()
    student.face_reg_timestamps = [
        (now - timedelta(days=2)).isoformat(),
        (now - timedelta(days=1)).isoformat(),
    ]
    db.commit()

    emb3 = [0.11] * 128
    with pytest.raises(HTTPException) as exc:
        re_register_face({"embedding": emb3}, db=db, user=student)

    assert exc.value.status_code == 429
    assert "limit" in exc.value.detail.lower()
    assert "Retry-After" in exc.value.headers


def test_face_registration_prunes_expired_timestamps_and_allows_reregister(world, db):
    student = world["in_range"]
    student.face_embedding = [[0.1] * 128]
    now = datetime.now()
    student.face_reg_timestamps = [
        (now - timedelta(days=35)).isoformat(),  # expired (> 30 days)
        (now - timedelta(days=5)).isoformat(),   # valid
    ]
    db.commit()

    emb = [0.11] * 128
    res = re_register_face({"embedding": emb}, db=db, user=student)
    assert res["face_registered"] is True
    # The 35-day-old timestamp was pruned; now contains 5-day-old + new timestamp
    assert len(student.face_reg_timestamps) == 2


def test_stale_session_auto_closed_on_student_active_lookup(world, db):
    # Session started 2.5 hours ago (stale > 2 hours)
    session = make_session(db, world["lecture_assignment"], session_id="stale-session-1", minutes_old=150)
    assert session.is_active is True

    # Student queries active session — should get 404 because stale session is auto-closed
    with pytest.raises(HTTPException) as exc:
        get_active_session(db=db, current_user=world["in_range"])
    assert exc.value.status_code == 404
    assert "no active session" in exc.value.detail.lower()

    # Verify session was marked inactive and ends_at set in DB
    db.refresh(session)
    assert session.is_active is False
    assert session.ends_at is not None


def test_stale_session_auto_closed_on_teacher_active_lookup(world, db):
    session = make_session(db, world["lecture_assignment"], session_id="stale-session-2", minutes_old=150)
    assert session.is_active is True

    # Teacher queries active session — should get 404 because stale session is auto-closed
    with pytest.raises(HTTPException) as exc:
        get_active_session(db=db, current_user=world["teacher"])
    assert exc.value.status_code == 404

    db.refresh(session)
    assert session.is_active is False
    assert session.ends_at is not None


def test_stale_session_does_not_block_new_session_creation(world, db):
    # Stale session > 2 hours old left is_active=True
    stale = make_session(db, world["lecture_assignment"], session_id="stale-session-3", minutes_old=180)
    assert stale.is_active is True

    # Teacher creates a new session — should succeed, auto-closing stale session instead of 409
    new_sess = start_session(
        SessionCreateRequest(subject="New Lecture", assignment_id=world["lecture_assignment"].id),
        db=db,
        teacher=world["teacher"],
    )
    assert new_sess.id != stale.id
    assert new_sess.is_active is True

    # Verify the stale session was closed
    db.refresh(stale)
    assert stale.is_active is False
    assert stale.ends_at is not None


def test_recent_active_session_is_returned_normally(world, db):
    # Session started 30 minutes ago (< 2 hours, still active)
    session = make_session(db, world["lecture_assignment"], session_id="recent-session-1", minutes_old=30)
    res = get_active_session(db=db, current_user=world["in_range"])
    assert res.id == session.id
    assert res.is_active is True


def test_batch_submit_persists_verified_flag_and_defaults_false(world, db):
    session = make_session(db, world["lecture_assignment"], session_id="batch-verify-1")
    payload = [
        {"student_id": world["in_range"].student_id, "is_present": True, "verified": True},
        {"student_id": world["batch_a_student"].student_id, "is_present": True},  # legacy payload without verified
        {"student_id": world["batch_b_student"].student_id, "is_present": False, "verified": False},
    ]
    res = batch_submit_attendance(session.id, payload, db=db, teacher=world["teacher"])
    assert "attendance records saved" in res["message"]

    att_verified = db.query(Attendance).filter_by(
        session_id=session.id, student_user_id=world["in_range"].id
    ).first()
    att_legacy = db.query(Attendance).filter_by(
        session_id=session.id, student_user_id=world["batch_a_student"].id
    ).first()
    att_absent = db.query(Attendance).filter_by(
        session_id=session.id, student_user_id=world["batch_b_student"].id
    ).first()

    assert att_verified is not None and att_verified.is_present is True and att_verified.biometric_verified is True
    assert att_legacy is not None and att_legacy.is_present is True and att_legacy.biometric_verified is False
    assert att_absent is not None and att_absent.is_present is False and att_absent.biometric_verified is False


def test_start_and_end_session_preserve_offline_timestamps(world, db):
    custom_start = datetime(2026, 11, 4, 4, 30, 0, tzinfo=timezone.utc)
    custom_end = datetime(2026, 11, 4, 5, 25, 0, tzinfo=timezone.utc)

    created = start_session(
        SessionCreateRequest(
            subject="Distributed Systems",
            assignment_id=world["lecture_assignment"].id,
            starts_at=custom_start,
        ),
        db=db,
        teacher=world["teacher"],
    )
    assert created.starts_at == custom_start.replace(tzinfo=None)

    ended = end_session(
        created.id,
        ends_at=custom_end,
        db=db,
        teacher=world["teacher"],
    )
    assert ended.is_active is False
    assert ended.ends_at == custom_end.replace(tzinfo=None)


def test_mobile_today_slots_includes_batch_scoped_roster(world, db):
    today_ist = _now_ist().weekday()
    db.add_all([
        ScheduleSlot(
            assignment_id=world["lecture_assignment"].id,
            semester_id=world["semester"].id,
            day_of_week=today_ist,
            time_start="10:00",
            time_end="11:00",
            room="LH-1",
        ),
        ScheduleSlot(
            assignment_id=world["batch_assignment"].id,
            semester_id=world["semester"].id,
            day_of_week=today_ist,
            time_start="11:00",
            time_end="13:00",
            room="LAB-1",
        ),
    ])
    db.commit()

    slots = teacher_today_slots_mobile(db=db, teacher=world["teacher"])
    assert len(slots) == 2

    lecture_slot = slots[0]
    batch_slot = slots[1]

    lecture_ids = {s["student_id"] for s in lecture_slot["roster"]}
    batch_ids = {s["student_id"] for s in batch_slot["roster"]}

    assert world["in_range"].student_id in lecture_ids
    assert world["batch_a_student"].student_id in lecture_ids
    assert world["batch_b_student"].student_id in lecture_ids
    assert world["other_division_student"].student_id not in lecture_ids

    assert batch_ids == {world["batch_a_student"].student_id}


def test_offline_sync_creates_inactive_session_and_is_idempotent(world, db):
    start_ts = datetime(2026, 12, 5, 4, 30, 0, tzinfo=timezone.utc)
    end_ts = datetime(2026, 12, 5, 5, 25, 0, tzinfo=timezone.utc)

    # First offline sync: creates already-ended (is_active=False) session + attendance
    synced = offline_sync_session(
        payload=OfflineSessionSyncRequest(
            subject="Algorithms",
            assignment_id=world["lecture_assignment"].id,
            starts_at=start_ts,
            ends_at=end_ts,
            decisions=[
                OfflineDecisionIn(
                    student_id=world["in_range"].student_id,
                    is_present=True,
                    verified=True,
                ),
                OfflineDecisionIn(
                    student_id=world["out_of_range"].student_id,
                    is_present=False,
                    verified=False,
                ),
                # Unenrolled student from another division must be ignored
                OfflineDecisionIn(
                    student_id=world["other_division_student"].student_id,
                    is_present=True,
                    verified=True,
                ),
            ],
        ),
        db=db,
        teacher=world["teacher"],
    )

    assert synced.is_active is False
    assert synced.finalization_open is False
    assert synced.starts_at == start_ts.replace(tzinfo=None)
    assert synced.ends_at == end_ts.replace(tzinfo=None)

    # Must NEVER show up as an active session (so mobile polling won't launch a live class)
    with pytest.raises(HTTPException) as exc:
        get_active_session(db=db, current_user=world["teacher"])
    assert exc.value.status_code == 404

    summary = _build_summary(
        db,
        db.get(LectureSession, synced.id),
    )
    by_sid = {r.student_id: r for r in summary.records}
    assert by_sid[world["in_range"].student_id].is_present is True
    assert by_sid[world["in_range"].student_id].biometric_verified is True
    assert by_sid[world["out_of_range"].student_id].is_present is False
    assert world["other_division_student"].student_id not in by_sid

    # Idempotent retry for same (assignment_id, starts_at) updates existing row rather than duplicating
    retried = offline_sync_session(
        payload=OfflineSessionSyncRequest(
            subject="Algorithms",
            assignment_id=world["lecture_assignment"].id,
            starts_at=start_ts,
            ends_at=end_ts,
            decisions=[
                OfflineDecisionIn(
                    student_id=world["out_of_range"].student_id,
                    is_present=True,
                    verified=True,
                ),
            ],
        ),
        db=db,
        teacher=world["teacher"],
    )
    assert retried.id == synced.id
    assert db.query(LectureSession).filter(LectureSession.teacher_user_id == world["teacher"].id).count() == 1

    # Simultaneous live session does NOT block syncing another offline class
    live = start_session(
        payload=SessionCreateRequest(
            subject="Live Class",
            assignment_id=world["lecture_assignment"].id,
        ),
        db=db,
        teacher=world["teacher"],
    )
    assert live.is_active is True

    second_synced = offline_sync_session(
        payload=OfflineSessionSyncRequest(
            subject="Earlier Offline Lab",
            assignment_id=world["batch_assignment"].id,
            starts_at=start_ts - timedelta(hours=2),
            ends_at=end_ts - timedelta(hours=2),
            decisions=[
                OfflineDecisionIn(
                    student_id=world["batch_a_student"].student_id,
                    is_present=True,
                    verified=True,
                ),
            ],
        ),
        db=db,
        teacher=world["teacher"],
    )
    assert second_synced.is_active is False
    assert get_active_session(db=db, current_user=world["teacher"]).id == live.id
