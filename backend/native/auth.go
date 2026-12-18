package main

import (
	"crypto/pbkdf2"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"math"
	"net/http"
	"regexp"
	"slices"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/golang-jwt/jwt/v5"
	"github.com/google/uuid"
)

var (
	studentIDPattern = regexp.MustCompile(`^D?[0-9]{2}[A-Z]{2,5}[0-9]{3}$`)
	teacherIDPattern = regexp.MustCompile(`^[A-Z0-9_-]{3,16}$`)
	passlibBase64    = base64.NewEncoding("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789./").WithPadding(base64.NoPadding)
	ist              = time.FixedZone("IST", 5*3600+30*60)
	dummyHash        = hashPassword("constant-time-dummy-password")
)

const userFields = "id, full_name, role, student_id, teacher_id, admin_id, COALESCE(is_super_admin, false) AS is_super_admin"
const prefixedUserFields = "u.id, u.full_name, u.role, u.student_id, u.teacher_id, u.admin_id, COALESCE(u.is_super_admin, false) AS is_super_admin"
const browserSessionSeconds = 30 * 60
const maxFaceRegistrationsPerMonth = 2
const faceRegistrationWindowDays = 30

func (s *server) browserCookieName() string {
	if s.appEnv == "dev" {
		return "ble_session"
	}
	return "__Host-ble_session"
}

func (s *server) requireWebOrigin(r *request) {
	if !slices.Contains(s.allowedWebOrigins, r.Header.Get("Origin")) || r.Header.Get("X-BLE-Web") != "1" {
		fail(403, "Browser request origin not allowed")
	}
}

func sessionHash(cookie string) string {
	sum := sha256.Sum256([]byte(cookie))
	return hex.EncodeToString(sum[:])
}

func (s *server) removeBrowserSession(r *request) {
	cookie, err := r.Cookie(s.browserCookieName())
	if err == nil && cookie.Value != "" {
		r.exec("DELETE FROM browser_sessions WHERE token_hash=$1", sessionHash(cookie.Value))
	}
}

func hashPassword(password string) string {
	salt := make([]byte, 16)
	_, err := rand.Read(salt)
	check(err)
	const rounds = 29000 // Passlib pbkdf2_sha256 default
	key, err := pbkdf2.Key(sha256.New, password, salt, rounds, sha256.Size)
	check(err)
	return fmt.Sprintf("$pbkdf2-sha256$%d$%s$%s", rounds, passlibBase64.EncodeToString(salt), passlibBase64.EncodeToString(key))
}

func verifyPassword(password, encoded string) bool {
	parts := strings.Split(encoded, "$")
	if len(parts) != 5 || parts[0] != "" || parts[1] != "pbkdf2-sha256" {
		return false
	}
	rounds, roundsErr := strconv.Atoi(parts[2])
	salt, saltErr := passlibBase64.DecodeString(parts[3])
	key, keyErr := passlibBase64.DecodeString(parts[4])
	if roundsErr != nil || rounds < 1 || saltErr != nil || keyErr != nil || len(key) != sha256.Size {
		return false
	}
	candidate, err := pbkdf2.Key(sha256.New, password, salt, rounds, sha256.Size)
	return err == nil && subtle.ConstantTimeCompare(candidate, key) == 1
}

func allowedAlgorithm(algorithm string) bool {
	return algorithm == "HS256" || algorithm == "HS384" || algorithm == "HS512"
}

type authClaims struct {
	Ver int `json:"ver"`
	jwt.RegisteredClaims
}

func (s *server) issueToken(subject string, tokenVersion int) string {
	token := jwt.NewWithClaims(jwt.GetSigningMethod(s.jwtAlgorithm), authClaims{
		Ver: tokenVersion,
		RegisteredClaims: jwt.RegisteredClaims{
			Subject: subject, ExpiresAt: jwt.NewNumericDate(time.Now().Add(s.jwtLifetime)),
		},
	})
	encoded, err := token.SignedString(s.secret)
	check(err)
	return encoded
}

func (s *server) authenticated(r *request) object {
	credentialsError := apiError{status: 401, detail: "Could not validate credentials", bearer: true}
	authHeader := r.Header.Get("Authorization")
	scheme, token, found := strings.Cut(authHeader, " ")
	if !found || !strings.EqualFold(scheme, "bearer") {
		cookie, err := r.Cookie(s.browserCookieName())
		_, hasAuthHeader := r.Header["Authorization"]
		if err != nil || cookie.Value == "" || hasAuthHeader {
			panic(credentialsError)
		}
		if r.Method != http.MethodGet && r.Method != http.MethodHead && r.Method != http.MethodOptions {
			s.requireWebOrigin(r)
		}
		user := r.one(
			"SELECT "+prefixedUserFields+" FROM users u JOIN browser_sessions bs ON bs.user_id=u.id WHERE bs.token_hash=$1 AND bs.expires_at > $2",
			sessionHash(cookie.Value), time.Now().UTC(),
		)
		if user == nil {
			panic(credentialsError)
		}
		return user
	}
	claims := &authClaims{}
	parsed, err := jwt.ParseWithClaims(token, claims, func(*jwt.Token) (any, error) {
		return s.secret, nil
	}, jwt.WithValidMethods([]string{s.jwtAlgorithm}))
	if err != nil || !parsed.Valid || claims.Subject == "" {
		panic(credentialsError)
	}
	user := r.one("SELECT "+userFields+", COALESCE(token_version, 0) AS token_version FROM users WHERE id = $1", claims.Subject)
	if user == nil || intValue(user["token_version"]) != int64(claims.Ver) {
		panic(credentialsError)
	}
	delete(user, "token_version")
	return user
}

func (s *server) authenticateWithAudit(r *request, identifier, password string) object {
	s.limitLogin(r, identifier)
	user := r.one("SELECT "+userFields+", password_hash, COALESCE(token_version, 0) AS token_version FROM users WHERE student_id=$1 OR teacher_id=$1 OR admin_id=$1 LIMIT 1", identifier)
	target := s.loginTarget(identifier)
	if user == nil {
		_ = verifyPassword(password, dummyHash)
		s.audit(r, s.db, "login", target, nil, nil, "denied", nil)
		fail(401, "Invalid credentials")
	}
	if !verifyPassword(password, textValue(user["password_hash"])) {
		s.audit(r, s.db, "login", target, nil, nil, "denied", nil)
		fail(401, "Invalid credentials")
	}
	s.audit(r, s.db, "login", target, user, nil, "allowed", nil)
	return user
}

func (s *server) login(r *request) any {
	body := r.args()
	user := s.authenticateWithAudit(r, textValue(body["identifier"]), textValue(body["password"]))
	enrollments := []object{}
	if user["role"] == "student" {
		enrollments = r.all("SELECT division_id, batch_id FROM division_students WHERE student_user_id=$1", user["id"])
	}
	ids := make([]int32, 0, len(enrollments))
	for _, enrollment := range enrollments {
		ids = append(ids, enrollment["division_id"].(int32))
	}
	slices.Sort(ids)
	ids = slices.Compact(ids)
	return object{
		"access_token": s.issueToken(textValue(user["id"]), int(intValue(user["token_version"]))), "token_type": "bearer",
		"role": user["role"], "full_name": user["full_name"], "user_id": user["id"],
		"division_ids": ids, "enrollments": enrollments,
	}
}

func (s *server) browserLogin(r *request) any {
	body := r.args()
	user := s.authenticateWithAudit(r, textValue(body["identifier"]), textValue(body["password"]))
	raw := make([]byte, 32)
	_, err := rand.Read(raw)
	check(err)
	cookieValue := base64.RawURLEncoding.EncodeToString(raw)
	r.transaction(func() any {
		now := time.Now().UTC()
		s.removeBrowserSession(r)
		r.exec("DELETE FROM browser_sessions WHERE expires_at <= $1", now)
		r.exec(
			"INSERT INTO browser_sessions (token_hash, user_id, expires_at) VALUES ($1, $2, $3)",
			sessionHash(cookieValue), user["id"], now.Add(browserSessionSeconds*time.Second),
		)
		return nil
	})
	r.cookies = append(r.cookies, &http.Cookie{
		Name:     s.browserCookieName(),
		Value:    cookieValue,
		Path:     "/",
		MaxAge:   browserSessionSeconds,
		Secure:   s.appEnv != "dev",
		HttpOnly: true,
		SameSite: http.SameSiteStrictMode,
	})
	return noContent{}
}

func (s *server) browserLogout(r *request) any {
	r.transaction(func() any {
		s.removeBrowserSession(r)
		return nil
	})
	r.cookies = append(r.cookies, &http.Cookie{
		Name:     s.browserCookieName(),
		Value:    "",
		Path:     "/",
		Expires:  time.Unix(0, 0).UTC(),
		MaxAge:   -1,
		Secure:   s.appEnv != "dev",
		HttpOnly: true,
		SameSite: http.SameSiteStrictMode,
	})
	return noContent{}
}

func createUser(r *request, role string, identifier any, superAdmin bool) object {
	var studentID, teacherID, adminID any
	var duplicate string
	switch role {
	case "student":
		if !studentIDPattern.MatchString(textValue(identifier)) {
			fail(422, "Invalid student ID format")
		}
		studentID, duplicate = identifier, "Student ID already exists"
	case "teacher":
		if !teacherIDPattern.MatchString(strings.ToUpper(strings.TrimSpace(textValue(identifier)))) {
			fail(422, "Invalid teacher ID format")
		}
		teacherID, duplicate = strings.ToUpper(strings.TrimSpace(textValue(identifier))), "Teacher ID already exists"
	case "admin":
		adminID, duplicate = identifier, "Admin ID already exists"
	}
	body := r.args()
	user := r.one(`INSERT INTO users (id, full_name, role, student_id, teacher_id, admin_id,
		password_hash, biometric_enabled, is_super_admin, created_at)
		VALUES ($1,$2,$3,$4,$5,$6,$7,false,$8,$9) ON CONFLICT DO NOTHING RETURNING `+userFields,
		uuid.NewString(), body["full_name"], role, studentID, teacherID, adminID,
		hashPassword(textValue(body["password"])), superAdmin, nowUTC())
	if user == nil {
		fail(409, duplicate)
	}
	return user
}

func (s *server) register(r *request) any {
	if ip := sourceIP(r.Request); ip != "" {
		s.enforceLimits(r, quotaRule{scope: []string{"register-ip", ip}, quota: 10, seconds: 900, cost: 1})
	}
	body := r.args()
	role := textValue(body["role"])
	if role == "admin" {
		fail(400, "Use admin endpoints to create admin accounts")
	}
	return createUser(r, role, strings.ToUpper(strings.TrimSpace(textValue(body["identifier"]))), false)
}

func addStudent(r *request) any {
	return r.transaction(func() any {
		body := r.args()
		divID := body["division_id"]
		if divID == nil || divID == int64(0) {
			fail(422, "Division ID is required")
		}
		assigned := r.one("SELECT id FROM teacher_assignments WHERE teacher_user_id=$1 AND division_id=$2 LIMIT 1", r.user["id"], divID)
		if assigned == nil {
			fail(403, "Not assigned to this division")
		}
		student := createUser(r, "student", body["student_id"], false)
		r.exec("INSERT INTO division_students (student_user_id,division_id,batch_id) VALUES ($1,$2,$3)", student["id"], divID, body["batch_id"])
		return student
	})
}

func addTeacher(r *request) any {
	return createUser(r, "teacher", r.args()["teacher_id"], false)
}

func addAdmin(r *request) any {
	superAdmin := flag(r.args()["is_super_admin"])
	if superAdmin && !flag(r.user["is_super_admin"]) {
		fail(403, "Only super-admin can create super-admins")
	}
	return createUser(r, "admin", r.args()["admin_id"], superAdmin)
}

func (s *server) changePassword(r *request) any {
	r.transaction(func() any {
		password := r.one("SELECT password_hash FROM users WHERE id=$1 FOR UPDATE", r.user["id"])
		body := r.args()
		oldPassword, okOld := body["old_password"].(string)
		newPassword, okNew := body["new_password"].(string)
		if !okOld || !okNew {
			fail(422, "Passwords must be strings")
		}
		if !verifyPassword(oldPassword, textValue(password["password_hash"])) {
			fail(400, "Current password is incorrect")
		}
		newLen := utf8.RuneCountInString(newPassword)
		if newLen < 6 || newLen > 128 || utf8.RuneCountInString(oldPassword) > 128 {
			fail(422, "New password must be 6 to 128 characters")
		}
		r.exec("UPDATE users SET password_hash=$2, token_version=COALESCE(token_version,0)+1 WHERE id=$1", r.user["id"], hashPassword(newPassword))
		r.exec("DELETE FROM browser_sessions WHERE user_id=$1", r.user["id"])
		return nil
	})
	r.cookies = append(r.cookies, &http.Cookie{
		Name: s.browserCookieName(), Value: "", Path: "/", Expires: time.Unix(0, 0).UTC(),
		MaxAge: -1, Secure: s.appEnv != "dev", HttpOnly: true, SameSite: http.SameSiteStrictMode,
	})
	return message("Password changed successfully")
}

func (s *server) faceProfile(r *request) any {
	userID := textValue(r.user["id"])
	s.enforceLimits(r, quotaRule{scope: []string{"face-read", userID}, quota: 30, seconds: 60, cost: 1})
	data := r.one("SELECT face_embedding FROM users WHERE id=$1", userID)
	hasFace := truth(data["face_embedding"])
	outcome := "missing"
	if hasFace {
		outcome = "allowed"
	}
	s.audit(r, s.db, "face.read", userID, r.user, nil, outcome, nil)
	if !hasFace {
		fail(404, "No face profile registered")
	}
	return object{"embedding": data["face_embedding"], "face_registered": true}
}

func checkAndUpdateFaceRegTimestamps(raw []any, now time.Time) []any {
	windowStart := now.Add(-faceRegistrationWindowDays * 24 * time.Hour)
	var valid []time.Time
	for _, item := range raw {
		text, ok := item.(string)
		if !ok {
			continue
		}
		var parsed time.Time
		var err error
		for _, layout := range []string{time.RFC3339Nano, time.RFC3339, "2006-01-02T15:04:05.999999999-07:00"} {
			parsed, err = time.Parse(layout, text)
			if err == nil {
				break
			}
		}
		if err != nil {
			for _, layout := range []string{"2006-01-02T15:04:05.999999999", "2006-01-02T15:04:05"} {
				parsed, err = time.ParseInLocation(layout, text, ist)
				if err == nil {
					break
				}
			}
		}
		if err != nil {
			continue
		}
		dt := parsed.In(ist)
		if !dt.Before(windowStart) {
			valid = append(valid, dt)
		}
	}
	sort.Slice(valid, func(i, j int) bool { return valid[i].Before(valid[j]) })
	if len(valid) >= maxFaceRegistrationsPerMonth {
		retryAfterDT := valid[0].Add(faceRegistrationWindowDays * 24 * time.Hour)
		retrySeconds := max(1, int(retryAfterDT.Sub(now).Seconds()))
		dateStr := retryAfterDT.Format("2006-01-02 15:04:05")
		failHeaders(
			429,
			fmt.Sprintf("Monthly face registration limit of %d reached. Next registration allowed after %s.", maxFaceRegistrationsPerMonth, dateStr),
			map[string]string{"Retry-After": strconv.Itoa(retrySeconds)},
		)
	}
	updated := make([]any, 0, len(valid)+1)
	for _, dt := range valid {
		updated = append(updated, dt.Format("2006-01-02T15:04:05.000000-07:00"))
	}
	updated = append(updated, now.Format("2006-01-02T15:04:05.000000-07:00"))
	return updated
}

func (s *server) storeFace(r *request, reRegister bool) any {
	userID := textValue(r.user["id"])
	auditAction := "face.register"
	if reRegister {
		auditAction = "face.re-register"
	}
	s.enforceLimits(r, quotaRule{scope: []string{"face-register", userID}, quota: 6, seconds: 600, cost: 1})
	embedding, _ := r.args()["embedding"].([]any)
	if len(embedding) == 0 || len(embedding) > 1024 {
		s.audit(r, s.db, auditAction, userID, r.user, nil, "denied", nil)
		fail(422, "embedding must be a list of finite floats")
	}
	for _, value := range embedding {
		if _, valid := numeric(value); !valid {
			s.audit(r, s.db, auditAction, userID, r.user, nil, "denied", nil)
			fail(422, "embedding must be a list of finite floats")
		}
	}
	return r.transaction(func() any {
		data := r.one("SELECT face_embedding, face_reg_timestamps FROM users WHERE id=$1 FOR UPDATE", userID)
		existing, _ := data["face_embedding"].([]any)
		if !reRegister && len(existing) > 0 {
			s.audit(r, s.db, auditAction, userID, r.user, nil, "denied", nil)
			fail(409, "Face already registered; use re-register-face")
		}
		rawTimestamps, _ := data["face_reg_timestamps"].([]any)
		timestamps := checkAndUpdateFaceRegTimestamps(rawTimestamps, time.Now().In(ist))
		var embeddings []any
		if reRegister && len(existing) > 0 {
			primary, ok := existing[0].([]any)
			if !ok {
				primary, existing = existing, []any{existing}
			}
			if len(primary) != len(embedding) {
				s.audit(r, s.db, auditAction, userID, r.user, nil, "denied", nil)
				fail(422, "Invalid embedding dimensions")
			}
			distance := 0.0
			for i, value := range primary {
				a, validA := numeric(value)
				b, validB := numeric(embedding[i])
				if !validA || !validB {
					fail(422, "Invalid embedding values")
				}
				distance += (a - b) * (a - b)
			}
			root := math.Sqrt(distance)
			if math.IsNaN(root) || math.IsInf(root, 0) || root >= 0.85 {
				s.audit(r, s.db, auditAction, userID, r.user, nil, "denied", nil)
				fail(400, "Face does not match original profile.")
			}
			embeddings = existing
		}
		embeddings = append(embeddings, embedding)
		r.exec("UPDATE users SET face_embedding=$2, face_reg_timestamps=$3 WHERE id=$1", userID, embeddings, timestamps)
		s.audit(r, r.db, auditAction, userID, r.user, nil, "allowed", nil)
		action := "Face registered"
		if reRegister {
			action = "Face re-registered"
		}
		return object{"message": action, "face_registered": true}
	})
}

func numeric(value any) (float64, bool) {
	if input, ok := value.(float64); ok && !math.IsNaN(input) && !math.IsInf(input, 0) {
		return input, true
	}
	return 0, false
}

func truth(value any) bool {
	switch input := value.(type) {
	case nil:
		return false
	case bool:
		return input
	case float64:
		return input != 0
	case string:
		return input != ""
	case []any:
		return len(input) > 0
	case map[string]any:
		return len(input) > 0
	}
	return true
}
