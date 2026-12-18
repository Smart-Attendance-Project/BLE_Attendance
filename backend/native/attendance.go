package main

import (
	"fmt"
	"math"
	"strconv"
	"time"
)

const attendanceFields = "session_id,student_user_id,presence_ratio,is_present,biometric_verified"

func enrolled(r *request, session object, student any) bool {
	if session["division_id"] == nil {
		return false
	}
	return r.one(`SELECT id FROM division_students
		WHERE student_user_id=$1 AND division_id=$2 AND ($3::integer IS NULL OR batch_id=$3)`,
		student, session["division_id"], session["batch_id"]) != nil
}

func (s *server) detection(r *request) any {
	body := r.args()
	student := textValue(r.user["id"])
	sessionID := textValue(body["session_id"])
	s.limitDetections(r, student, map[string]int{sessionID: 1}, false)
	session := r.one(sessionSelect+" WHERE s.id=$1 AND s.is_active", sessionID)
	if session == nil || closeIfStale(r, session) {
		fail(404, "Active session not found")
	}
	if !enrolled(r, session, student) {
		fail(403, "Student is not enrolled in this class")
	}
	r.exec(`INSERT INTO detections (session_id,student_user_id,rssi,proximity_ok,detected_at) VALUES ($1,$2,$3,$4,$5)`,
		session["id"], student, body["rssi"], body["proximity_ok"], nowUTC())
	return message("Detection recorded")
}

func (s *server) detectionBatch(r *request) any {
	detections, _ := r.args()["detections"].([]any)
	counts := map[string]int{}
	for _, raw := range detections {
		if item, ok := raw.(object); ok {
			sid := textValue(item["session_id"])
			counts[sid]++
		}
	}
	s.limitDetections(r, textValue(r.user["id"]), counts, true)
	recorded := r.exec(`INSERT INTO detections (session_id,student_user_id,rssi,proximity_ok,detected_at)
		SELECT s.id,u.id,detection.rssi,detection.proximity_ok,clock_timestamp() AT TIME ZONE 'UTC'
		FROM jsonb_to_recordset($1) AS detection(session_id text,student_identifier text,rssi integer,proximity_ok boolean)
		JOIN sessions s ON s.id=detection.session_id AND s.is_active AND s.teacher_user_id=$2
			AND s.starts_at >= ((NOW() AT TIME ZONE 'UTC') - INTERVAL '2 hours')
		JOIN teacher_assignments a ON a.id=s.assignment_id JOIN divisions d ON d.id=a.division_id
		JOIN users u ON u.student_id=detection.student_identifier
		JOIN division_students e ON e.student_user_id=u.id AND e.division_id=a.division_id
			AND (a.batch_id IS NULL OR e.batch_id=a.batch_id)
		WHERE (COALESCE(d.start_student_id,'')='' OR detection.student_identifier COLLATE "C" >= d.start_student_id)
		  AND (COALESCE(d.end_student_id,'')='' OR detection.student_identifier COLLATE "C" <= d.end_student_id)`,
		detections, r.user["id"])
	return message(fmt.Sprintf("%d detections recorded", recorded))
}

func ratio(detections int64, start, end time.Time) float64 {
	windows := max(1, math.Floor(end.Sub(start).Seconds()/30))
	result := float64(detections) / windows
	// Python rounds the stored binary float directly to three places.
	// Fixed decimal formatting avoids a second rounding at the scaled value.
	rounded, _ := strconv.ParseFloat(strconv.FormatFloat(result, 'f', 3, 64), 64)
	return min(1, rounded)
}

func (s *server) finalizeAttendance(r *request) any {
	body := r.args()
	student := textValue(r.user["id"])
	sessionID := textValue(body["session_id"])
	s.enforceLimits(
		r,
		quotaRule{scope: []string{"finalize-account", student}, quota: 12, seconds: 60, cost: 1},
		quotaRule{scope: []string{"finalize-session", student, sessionID}, quota: 4, seconds: 60, cost: 1},
	)
	return r.transaction(func() any {
		session := requireSession(r, body["session_id"], nil, sessionWriteLock)
		if !enrolled(r, session, student) {
			fail(403, "Student is not enrolled in this class")
		}
		if closeIfStale(r, session) || flag(session["attendance_locked"]) || !flag(session["finalization_open"]) {
			fail(409, "Finalization not open")
		}
		s.audit(r, r.db, "attendance.finalize", student, r.user, session["id"], "allowed", nil)
		now := nowUTC()
		count := r.one("SELECT count(*) AS detections FROM detections WHERE session_id=$1 AND student_user_id=$2 AND proximity_ok",
			session["id"], student)["detections"].(int64)
		presence := ratio(count, session["starts_at"].(time.Time), now)
		verified := flag(body["biometric_verified"])
		var finalized any
		if verified {
			finalized = now
		}
		return r.one(`INSERT INTO attendance (session_id,student_user_id,presence_ratio,is_present,biometric_verified,overridden_by_teacher,finalized_at)
			VALUES ($1,$2,$3,false,$4,false,$5) ON CONFLICT (session_id,student_user_id) DO UPDATE SET
			presence_ratio=CASE WHEN attendance.overridden_by_teacher THEN attendance.presence_ratio ELSE GREATEST(EXCLUDED.presence_ratio, COALESCE(attendance.presence_ratio, 0)) END,
			biometric_verified=EXCLUDED.biometric_verified,
			finalized_at=COALESCE(EXCLUDED.finalized_at,attendance.finalized_at) RETURNING `+attendanceFields,
			session["id"], student, presence, verified, finalized)
	})
}

func protectedSession(r *request, lock sessionLock) object {
	var owner any = r.user["id"]
	if r.user["role"] == "admin" {
		owner = nil
	}
	return requireSession(r, r.path["session_id"], owner, lock)
}

func (s *server) overrideAttendance(r *request) any {
	return r.transaction(func() any {
		session := protectedSession(r, sessionWriteLock)
		if flag(session["attendance_locked"]) {
			fail(409, "Attendance is locked")
		}
		body := r.args()
		student := textValue(body["student_user_id"])
		if r.one("SELECT id FROM users WHERE id=$1 AND role='student'", student) == nil {
			fail(404, "Student not found")
		}
		if !enrolled(r, session, student) {
			fail(403, "Student is not enrolled in this class")
		}
		prev := r.one("SELECT is_present FROM attendance WHERE session_id=$1 AND student_user_id=$2", session["id"], student)
		var oldPresent any
		if prev != nil {
			oldPresent = prev["is_present"]
		}
		s.auditOverride(r, r.db, r.user, textValue(session["id"]), student, oldPresent, flag(body["is_present"]), textValue(body["reason"]))
		return r.one(`INSERT INTO attendance
			(session_id,student_user_id,presence_ratio,is_present,biometric_verified,overridden_by_teacher,override_reason)
			VALUES ($1,$2,0,$3,false,true,$4) ON CONFLICT (session_id,student_user_id) DO UPDATE
			SET is_present=EXCLUDED.is_present,overridden_by_teacher=true,override_reason=EXCLUDED.override_reason
			RETURNING `+attendanceFields, session["id"], student, body["is_present"], body["reason"])
	})
}

func (s *server) applyBatchAttendanceDecisions(r *request, session object, entries []any, overrideReason string) int {
	var studentIDs []string
	seenIDs := map[string]bool{}
	for _, raw := range entries {
		item, ok := raw.(object)
		if !ok {
			continue
		}
		sid, ok := item["student_id"].(string)
		if !ok || sid == "" || seenIDs[sid] {
			continue
		}
		seenIDs[sid] = true
		studentIDs = append(studentIDs, sid)
	}
	if len(studentIDs) == 0 {
		return 0
	}

	userMap := map[string]string{}
	for _, row := range r.all("SELECT id,student_id FROM users WHERE student_id=ANY($1) AND role='student'", studentIDs) {
		userMap[textValue(row["student_id"])] = textValue(row["id"])
	}

	hasAssignment := session["assignment_id"] != nil
	enrolledUsers := map[string]bool{}
	if hasAssignment && session["division_id"] != nil {
		for _, row := range r.all(
			"SELECT student_user_id FROM division_students WHERE division_id=$1 AND ($2::integer IS NULL OR batch_id=$2)",
			session["division_id"], session["batch_id"],
		) {
			enrolledUsers[textValue(row["student_user_id"])] = true
		}
	}

	type attState struct {
		exists    bool
		isPresent bool
		verified  bool
	}
	states := map[string]*attState{}
	for _, row := range r.all("SELECT student_user_id,is_present,COALESCE(biometric_verified,false) AS biometric_verified FROM attendance WHERE session_id=$1", session["id"]) {
		states[textValue(row["student_user_id"])] = &attState{
			exists:    true,
			isPresent: flag(row["is_present"]),
			verified:  flag(row["biometric_verified"]),
		}
	}

	sessionID := textValue(session["id"])
	updated := 0
	var upsertOrder []string
	upsertSeen := map[string]bool{}
	for _, raw := range entries {
		item, ok := raw.(object)
		if !ok {
			continue
		}
		sid, ok := item["student_id"].(string)
		if !ok || sid == "" {
			continue
		}
		userID := userMap[sid]
		if userID == "" || (hasAssignment && !enrolledUsers[userID]) {
			continue
		}
		isPresent := truth(item["is_present"])
		state := states[userID]
		var oldPresent any
		if state != nil {
			oldPresent = state.isPresent
		} else {
			state = &attState{}
			states[userID] = state
		}
		s.auditOverride(r, r.db, r.user, sessionID, userID, oldPresent, isPresent, overrideReason)
		if v, exists := item["verified"]; exists && v != nil {
			state.verified = truth(v)
		}
		state.isPresent = isPresent
		if !upsertSeen[userID] {
			upsertSeen[userID] = true
			upsertOrder = append(upsertOrder, userID)
		}
		updated++
	}

	if len(upsertOrder) > 0 {
		upsertItems := make([]object, 0, len(upsertOrder))
		for _, userID := range upsertOrder {
			st := states[userID]
			upsertItems = append(upsertItems, object{
				"student_user_id": userID,
				"is_present":      st.isPresent,
				"verified":        st.verified,
			})
		}
		r.exec(`INSERT INTO attendance (session_id,student_user_id,presence_ratio,is_present,biometric_verified,overridden_by_teacher,override_reason)
			SELECT $1,input.student_user_id,CASE WHEN input.is_present THEN 1.0 ELSE 0.0 END,input.is_present,input.verified,true,$2
			FROM jsonb_to_recordset($3) AS input(student_user_id text,is_present boolean,verified boolean)
			ON CONFLICT (session_id,student_user_id) DO UPDATE SET
				presence_ratio=EXCLUDED.presence_ratio,
				is_present=EXCLUDED.is_present,
				biometric_verified=EXCLUDED.biometric_verified,
				overridden_by_teacher=true,
				override_reason=EXCLUDED.override_reason`,
			sessionID, overrideReason, upsertItems)
	}
	return updated
}

func (s *server) batchAttendance(r *request) any {
	return r.transaction(func() any {
		session := protectedSession(r, sessionWriteLock)
		if flag(session["attendance_locked"]) {
			fail(409, "Attendance is locked")
		}
		entries, _ := r.body.([]any)
		updated := s.applyBatchAttendanceDecisions(r, session, entries, "BLE batch submit")
		return message(fmt.Sprintf("%d attendance records saved", updated))
	})
}

func (s *server) lockAttendance(r *request) any {
	return r.transaction(func() any {
		session := requireSession(r, r.path["session_id"], r.user["id"], sessionWriteLock)
		if flag(session["attendance_review_required"]) {
			unreviewed := flag(session["is_active"])
			if !unreviewed {
				summary := attendanceSummaryFor(r, session)
				for _, row := range summary["records"].([]object) {
					if !flag(row["overridden_by_teacher"]) {
						unreviewed = true
						break
					}
				}
			}
			if unreviewed {
				fail(409, "End the session and review all students before locking")
			}
		}
		s.audit(r, r.db, "attendance.lock", textValue(session["id"]), r.user, session["id"], "allowed", object{
			"was_locked": flag(session["attendance_locked"]),
		})
		r.exec("UPDATE sessions SET attendance_locked=true WHERE id=$1", session["id"])
		return message("Attendance locked")
	})
}

func sessionDetections(r *request) any {
	session := protectedSession(r, sessionNoLock)
	rows := r.all(`SELECT u.student_id,u.full_name AS student_name,d.rssi,d.proximity_ok,d.detected_at
		FROM detections d JOIN users u ON u.id=d.student_user_id WHERE d.session_id=$1 ORDER BY d.detected_at DESC`, session["id"])
	for _, row := range rows {
		row["detected_at"] = isoTimestamp(row["detected_at"])
	}
	return rows
}

func attendanceSummaryFor(r *request, session object) object {
	rows := r.all(`WITH detections_in_session AS (
		SELECT student_user_id,count(*) AS detection_count,count(*) FILTER (WHERE proximity_ok) AS valid_count
		FROM detections WHERE session_id=$1 GROUP BY student_user_id
	), students AS (
		SELECT student_user_id FROM division_students
		WHERE division_id=$2::integer AND ($3::integer IS NULL OR batch_id=$3)
		UNION ALL
		SELECT student_user_id FROM detections_in_session WHERE $2::integer IS NULL
	)
	SELECT u.id AS student_user_id,u.student_id,u.full_name AS student_name,
		COALESCE(d.detection_count,0) AS detection_count,COALESCE(d.valid_count,0) AS valid_count,
		(a.student_user_id IS NOT NULL) AS has_attendance,
		a.presence_ratio,COALESCE(a.is_present,false) AS is_present,COALESCE(a.biometric_verified,false) AS biometric_verified,
		COALESCE(a.overridden_by_teacher,false) AS overridden_by_teacher,a.override_reason
	FROM students s JOIN users u ON u.id=s.student_user_id
	LEFT JOIN detections_in_session d ON d.student_user_id=u.id
	LEFT JOIN attendance a ON a.session_id=$1 AND a.student_user_id=u.id ORDER BY u.student_id`,
		session["id"], session["division_id"], session["batch_id"])
	end, ok := session["ends_at"].(time.Time)
	if !ok {
		end = nowUTC()
	}
	start := session["starts_at"].(time.Time)
	reviewRequired := flag(session["attendance_review_required"])
	present := 0
	for _, row := range rows {
		computed := ratio(row["valid_count"].(int64), start, end)
		hasAtt := flag(row["has_attendance"])
		if !hasAtt {
			row["presence_ratio"] = computed
			row["is_present"] = false
		} else if !flag(row["overridden_by_teacher"]) {
			if reviewRequired {
				stored, _ := row["presence_ratio"].(float64)
				if stored > computed {
					row["presence_ratio"] = stored
				} else {
					row["presence_ratio"] = computed
				}
				row["is_present"] = false
			} else {
				row["presence_ratio"] = computed
				row["is_present"] = computed >= 0.75 && flag(row["biometric_verified"])
			}
		}
		delete(row, "valid_count")
		delete(row, "has_attendance")
		if flag(row["is_present"]) {
			present++
		}
	}
	return object{
		"session_id":                 session["id"],
		"subject":                    session["subject"],
		"starts_at":                  isoTimestamp(start),
		"ends_at":                    isoTimestamp(session["ends_at"]),
		"total_students":             len(rows),
		"present_students":           present,
		"records":                    rows,
		"attendance_review_required": reviewRequired,
	}
}

func attendanceSummary(r *request) any {
	session := protectedSession(r, sessionNoLock)
	return attendanceSummaryFor(r, session)
}
