package main

import (
	"os"
	"testing"
	"time"
)

func TestSanitizeReason(t *testing.T) {
	cases := []struct {
		name string
		in   string
		want string
	}{
		{"benign", "  present   after   device   sync ", "present after device sync"},
		{"password", "password: hunter2", "[redacted]"},
		{"bearer", "Bearer abc.def", "[redacted]"},
		{"jwt", "eyJhbGciOiJIUzI1NiJ9.payload.sig", "[redacted]"},
		{"vector", "[0.12, -0.34]", "[redacted]"},
		{"long token", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "[redacted]"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := sanitizeReason(tc.in); got != tc.want {
				t.Fatalf("sanitizeReason(%q)=%q, want %q", tc.in, got, tc.want)
			}
		})
	}
}

func TestCheckAndUpdateFaceRegTimestamps(t *testing.T) {
	defer func() {
		if r := recover(); r != nil {
			t.Fatalf("unexpected panic: %v", r)
		}
	}()
	now := time.Date(2026, 4, 10, 12, 0, 0, 0, ist)
	expired := now.Add(-31 * 24 * time.Hour).Format("2006-01-02T15:04:05.000000-07:00")
	recent := now.Add(-5 * 24 * time.Hour).Format("2006-01-02T15:04:05.000000-07:00")
	got := checkAndUpdateFaceRegTimestamps([]any{expired, recent}, now)
	if len(got) != 2 {
		t.Fatalf("expected 2 timestamps after pruning expired entry, got %d", len(got))
	}
}

func TestCheckAndUpdateFaceRegTimestampsBlocksThirdInWindow(t *testing.T) {
	now := time.Date(2026, 4, 10, 12, 0, 0, 0, ist)
	r1 := now.Add(-10 * 24 * time.Hour).Format("2006-01-02T15:04:05.000000-07:00")
	r2 := now.Add(-2 * 24 * time.Hour).Format("2006-01-02T15:04:05.000000-07:00")
	defer func() {
		rec := recover()
		err, ok := rec.(apiError)
		if !ok || err.status != 429 || err.headers["Retry-After"] == "" {
			t.Fatalf("expected 429 apiError with Retry-After header, got %#v", rec)
		}
	}()
	checkAndUpdateFaceRegTimestamps([]any{r1, r2}, now)
}

func TestLoadWebOriginsAndFingerprint(t *testing.T) {
	t.Setenv("WEB_ORIGINS", "")
	devOrigins, err := loadWebOrigins("dev")
	if err != nil || len(devOrigins) != 2 {
		t.Fatalf("unexpected dev origins: %v %v", devOrigins, err)
	}
	prodOrigins, err := loadWebOrigins("production")
	if err != nil || len(prodOrigins) != 0 {
		t.Fatalf("unexpected production origins: %v %v", prodOrigins, err)
	}
	for _, bad := range []string{`["*"]`, `["http://example.test"]`, `["https://example.test/path"]`, `["https://*.example.test"]`} {
		t.Setenv("WEB_ORIGINS", bad)
		if _, err := loadWebOrigins("production"); err == nil {
			t.Fatalf("expected invalid WEB_ORIGINS %s to fail", bad)
		}
	}
	t.Setenv("WEB_ORIGINS", `["https://portal.example.test"]`)
	if origins, err := loadWebOrigins("production"); err != nil || len(origins) != 1 || origins[0] != "https://portal.example.test" {
		t.Fatalf("expected valid production origin, got %v %v", origins, err)
	}
	_ = os.Unsetenv("WEB_ORIGINS")

	s := &server{secret: []byte("synthetic-secret")}
	if s.fingerprint("a<b&c") == "" {
		t.Fatal("empty fingerprint")
	}
}
