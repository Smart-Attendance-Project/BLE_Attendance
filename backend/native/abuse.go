package main

import (
	"bytes"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"net"
	"net/http"
	"regexp"
	"slices"
	"sort"
	"strconv"
	"strings"
	"time"
)

var requestBodyLimits = map[string]int64{
	"/auth/login":                    8 * 1024,
	"/auth/web/login":                8 * 1024,
	"/auth/register":                 8 * 1024,
	"/auth/change-password":          4 * 1024,
	"/auth/register-face":            128 * 1024,
	"/auth/re-register-face":         128 * 1024,
	"/detections":                    4 * 1024,
	"/detections/batch":              128 * 1024,
	"/attendance/finalize":           4 * 1024,
	"/teacher/sessions/offline-sync": 512 * 1024,
}

func bodyLimitFor(path string) (int64, bool) {
	if limit, ok := requestBodyLimits[path]; ok {
		return limit, true
	}
	if strings.HasPrefix(path, "/teacher/sessions/") && strings.HasSuffix(path, "/attendance/batch-submit") {
		return 512 * 1024, true
	}
	return 0, false
}

var sensitiveReasonPattern = regexp.MustCompile(
	`(?i)\b(?:password|secret|token|embedding|authorization)\s*[:=]|\bbearer\s+\S|\beyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_.-]+|\[\s*[+-]?\d+(?:\.\d+)?\s*[,\]]|[A-Za-z0-9_-]{32,}`,
)

type quotaRule struct {
	scope   []string
	quota   int
	seconds int
	cost    int
}

func (s *server) fingerprint(parts ...string) string {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	check(enc.Encode(parts))
	encoded := bytes.TrimSuffix(buf.Bytes(), []byte{'\n'})
	mac := hmac.New(sha256.New, s.secret)
	_, _ = mac.Write(encoded)
	return hex.EncodeToString(mac.Sum(nil))
}

func sourceIP(r *http.Request) string {
	if r == nil {
		return ""
	}
	if xff := r.Header.Get("X-Forwarded-For"); xff != "" {
		first := strings.TrimSpace(strings.Split(xff, ",")[0])
		if net.ParseIP(first) != nil {
			return first
		}
	}
	if r.RemoteAddr == "" {
		return ""
	}
	if host, _, err := net.SplitHostPort(r.RemoteAddr); err == nil {
		return host
	}
	return r.RemoteAddr
}

func (s *server) loginTarget(identifier string) string {
	return s.fingerprint("login-identifier", identifier)
}

func nullableText(value any) any {
	if value == nil {
		return nil
	}
	text := textValue(value)
	if text == "" {
		return nil
	}
	return text
}

func (s *server) audit(
	r *request,
	db database,
	action, targetID string,
	actor object,
	sessionID any,
	outcome string,
	details object,
) {
	if outcome == "" {
		outcome = "allowed"
	}
	if details == nil {
		details = object{}
	}
	var actorID, actorRole any
	if actor != nil {
		actorID = actor["id"]
		actorRole = actor["role"]
	}
	var networkFingerprint any
	if s.auditIPEnabled && r != nil {
		if ip := sourceIP(r.Request); ip != "" {
			networkFingerprint = s.fingerprint("network", ip)
		}
	}
	requestID := ""
	if r != nil {
		requestID = r.requestID
	}
	_, err := db.Exec(
		r.Context(),
		`INSERT INTO security_audit_events
		(occurred_at, request_id, actor_id, actor_role, action, target_id, session_id, outcome, network_fingerprint, details)
		VALUES (now(), $1, $2, $3, $4, $5, $6, $7, $8, $9)`,
		requestID, actorID, actorRole, action, targetID, nullableText(sessionID), outcome, networkFingerprint, details,
	)
	check(err)
}

func sanitizeReason(reason string) string {
	normalized := strings.Join(strings.Fields(reason), " ")
	if sensitiveReasonPattern.MatchString(normalized) {
		return "[redacted]"
	}
	return normalized
}

func (s *server) auditOverride(
	r *request,
	db database,
	actor object,
	sessionID, studentID string,
	oldPresent any,
	newPresent bool,
	reason string,
) {
	s.audit(r, db, "attendance.override", studentID, actor, sessionID, "allowed", object{
		"old_present": oldPresent,
		"new_present": newPresent,
		"reason":      sanitizeReason(reason),
	})
}

func (s *server) enforceLimits(r *request, rules ...quotaRule) {
	if len(rules) == 0 {
		return
	}
	type bucketRow struct {
		key       string
		cost      int32
		quota     int32
		windowEnd int32
	}
	now := int32(time.Now().Unix())
	rows := make([]bucketRow, 0, len(rules))
	for _, rule := range rules {
		parts := append(slices.Clone(rule.scope), strconv.Itoa(rule.seconds))
		cost := rule.cost
		if rule.cost < 0 {
			cost = 0
		}
		rows = append(rows, bucketRow{
			key:       s.fingerprint(parts...),
			cost:      int32(cost),
			quota:     int32(rule.quota),
			windowEnd: (now/int32(rule.seconds) + 1) * int32(rule.seconds),
		})
	}
	sort.Slice(rows, func(i, j int) bool { return rows[i].key < rows[j].key })

	keys := make([]string, len(rows))
	costs := make([]int32, len(rows))
	quotas := make([]int32, len(rows))
	windowEnds := make([]int32, len(rows))
	for i, row := range rows {
		keys[i] = row.key
		costs[i] = row.cost
		quotas[i] = row.quota
		windowEnds[i] = row.windowEnd
	}

	tx, err := s.db.Begin(r.Context())
	check(err)
	defer tx.Rollback(r.Context())

	resultRows, err := tx.Query(
		r.Context(),
		`INSERT INTO api_rate_buckets (key, count, quota, window_end)
		SELECT * FROM unnest($1::varchar[], $2::integer[], $3::integer[], $4::integer[])
		ON CONFLICT (key) DO UPDATE SET
			count = CASE
				WHEN api_rate_buckets.window_end <= $5 THEN EXCLUDED.count
				ELSE api_rate_buckets.count + EXCLUDED.count
			END,
			quota = EXCLUDED.quota,
			window_end = EXCLUDED.window_end
		WHERE (CASE
			WHEN api_rate_buckets.window_end <= $5 THEN EXCLUDED.count
			ELSE api_rate_buckets.count + EXCLUDED.count
		END) <= EXCLUDED.quota
		RETURNING key`,
		keys, costs, quotas, windowEnds, now,
	)
	check(err)
	accepted := make(map[string]bool, len(rows))
	for resultRows.Next() {
		var key string
		check(resultRows.Scan(&key))
		accepted[key] = true
	}
	check(resultRows.Err())

	if len(accepted) != len(rows) {
		var retryAfter int32
		for _, row := range rows {
			if !accepted[row.key] {
				if rem := row.windowEnd - now; rem > retryAfter {
					retryAfter = rem
				}
			}
		}
		failHeaders(429, "Too many requests. Try again later.", map[string]string{
			"Retry-After": strconv.FormatInt(int64(retryAfter), 10),
		})
	}
	check(tx.Commit(r.Context()))
}

func (s *server) limitLogin(r *request, identifier string) {
	source := sourceIP(r.Request)
	if source == "" {
		source = "unknown"
	}
	s.enforceLimits(
		r,
		quotaRule{scope: []string{"login-ip", source}, quota: 120, seconds: 60, cost: 1},
		quotaRule{scope: []string{"login-account", identifier}, quota: 3, seconds: 15, cost: 1},
		quotaRule{scope: []string{"login-account", identifier}, quota: 8, seconds: 120, cost: 1},
		quotaRule{scope: []string{"login-account", identifier}, quota: 15, seconds: 900, cost: 1},
	)
}

func (s *server) limitDetections(r *request, actorID string, sessionCounts map[string]int, batch bool) {
	action := "detection"
	reqCap, accountCap, sessionCap := 32, 32, 8
	if batch {
		action = "detection-batch"
		reqCap, accountCap, sessionCap = 120, 1200, 600
	}
	total := 0
	for _, count := range sessionCounts {
		total += count
	}
	rules := []quotaRule{
		{scope: []string{action + "-requests", actorID}, quota: reqCap, seconds: 60, cost: 1},
		{scope: []string{action + "-items", actorID}, quota: accountCap, seconds: 60, cost: total},
	}
	for sessionID, cost := range sessionCounts {
		rules = append(rules, quotaRule{
			scope: []string{action + "-session", actorID, sessionID}, quota: sessionCap, seconds: 60, cost: cost,
		})
	}
	s.enforceLimits(r, rules...)
}
