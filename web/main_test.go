package main

import (
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const testToken = "0123456789abcdef0123456789abcdef"

var sample = `{
  "generatedAt": "2026-11-19T18:39:43Z",
  "today": [
    {"title": "Dship", "calendar": "Calendar", "color": "#0088FF",
     "start": "2026-11-19T15:30:00Z", "end": "2026-11-19T16:30:00Z", "isAllDay": false},
    {"title": "Artificial Intelligence", "calendar": "Home", "color": "#34AADC",
     "start": "2026-11-19T18:25:00Z", "end": "2026-11-19T19:45:00Z", "isAllDay": false},
    {"title": "<script>alert(1)</script>", "calendar": "Home", "color": "red;}body{display:none",
     "start": "2026-11-19T20:00:00Z", "end": "2026-11-19T21:20:00Z", "isAllDay": false}
  ],
  "tomorrow": [],
  "upcoming": [
    {"title": "Thanksgiving", "calendar": "US Holidays", "color": "#CC73E1",
     "start": "2026-11-26T06:00:00Z", "end": "2026-11-27T05:59:59Z", "isAllDay": true}
  ],
  "freeToday": [{"start": "2026-11-19T21:20:00Z", "duration": 24000}],
  "tasksOverdue": [{"title": "COSC 470 Lab 8", "list": "School Stuff",
     "due": "2026-11-13T06:00:00Z", "dueHasTime": false, "priority": 1}],
  "tasksDueToday": [], "tasksUndated": [],
  "someNewField": {"ignored": true}
}`

const sampleWeek = "# Daybook: the week of Friday, November 20\n\n## Friday, November 20 (4h booked)\n- 12:40 PM–1:35 PM: Cybersecurity Engineering [Home]\n- Longest open stretch: 8:00 AM–12:40 PM\n\n## Saturday, November 21\n- 9:00 PM–10:00 PM: STS Lockup [Home]\n"

func newTest(t *testing.T, now string) (*server, http.Handler) {
	t.Helper()
	s, err := newServer(t.TempDir(), testToken, "America/Chicago")
	if err != nil {
		t.Fatal(err)
	}
	n, _ := time.Parse(time.RFC3339, now)
	s.now = func() time.Time { return n }
	return s, s.routes()
}

func put(h http.Handler, name, token, body string) *httptest.ResponseRecorder {
	r := httptest.NewRequest("PUT", "/api/files/"+name, strings.NewReader(body))
	if token != "" {
		r.Header.Set("Authorization", "Bearer "+token)
	}
	w := httptest.NewRecorder()
	h.ServeHTTP(w, r)
	return w
}

func get(h http.Handler, path string) *httptest.ResponseRecorder {
	w := httptest.NewRecorder()
	h.ServeHTTP(w, httptest.NewRequest("GET", path, nil))
	return w
}

func TestPushNeedsTheToken(t *testing.T) {
	s, h := newTest(t, "2026-11-19T19:00:00Z")
	for _, tok := range []string{"", "wrong", testToken[:31], testToken + "x"} {
		if w := put(h, "today.json", tok, sample); w.Code != http.StatusUnauthorized {
			t.Errorf("token %q: got %d, want 401", tok, w.Code)
		}
	}
	if _, err := os.Stat(filepath.Join(s.dir, "today.json")); err == nil {
		t.Fatal("a rejected push was saved")
	}
	if w := put(h, "today.json", testToken, sample); w.Code != http.StatusNoContent {
		t.Fatalf("good push: got %d %s", w.Code, w.Body)
	}
}

func TestPushOnlyKnownFiles(t *testing.T) {
	s, h := newTest(t, "2026-11-19T19:00:00Z")
	for _, name := range []string{"mail.json", "..%2Ftoday.json", "%2E%2E", "today.json.bak", "TODAY.JSON"} {
		w := put(h, name, testToken, sample)
		if w.Code == http.StatusNoContent {
			t.Errorf("%s was accepted", name)
		}
	}
	entries, _ := os.ReadDir(s.dir)
	if len(entries) != 0 {
		t.Fatalf("files were written: %v", entries)
	}
	// Nothing landed next to the data folder either.
	if _, err := os.Stat(filepath.Join(filepath.Dir(s.dir), "today.json")); err == nil {
		t.Fatal("wrote outside the data folder")
	}
}

func TestPushValidates(t *testing.T) {
	_, h := newTest(t, "2026-11-19T19:00:00Z")
	if w := put(h, "today.json", testToken, "{not json"); w.Code != http.StatusBadRequest {
		t.Errorf("bad JSON: got %d", w.Code)
	}
	if w := put(h, "week.md", testToken, "\xff\xfe"); w.Code != http.StatusBadRequest {
		t.Errorf("bad UTF-8: got %d", w.Code)
	}
	big := strings.Repeat("a", maxUpload+1)
	if w := put(h, "week.md", testToken, big); w.Code != http.StatusRequestEntityTooLarge {
		t.Errorf("oversized: got %d", w.Code)
	}
}

func TestPushReplacesTheFile(t *testing.T) {
	s, h := newTest(t, "2026-11-19T19:00:00Z")
	put(h, "week.md", testToken, "# one\n")
	put(h, "week.md", testToken, "# two\n")
	b, _ := os.ReadFile(filepath.Join(s.dir, "week.md"))
	if string(b) != "# two\n" {
		t.Fatalf("got %q", b)
	}
	entries, _ := os.ReadDir(s.dir)
	if len(entries) != 1 {
		t.Fatalf("temp files left behind: %v", entries)
	}
}

func TestPageBeforeAnyPush(t *testing.T) {
	_, h := newTest(t, "2026-11-19T19:00:00Z")
	w := get(h, "/")
	if w.Code != 200 || !strings.Contains(w.Body.String(), "Nothing has been pushed") {
		t.Fatalf("got %d: %s", w.Code, w.Body)
	}
}

func TestPageShowsTheDay(t *testing.T) {
	_, h := newTest(t, "2026-11-19T19:00:00Z") // 1:00 PM Central
	put(h, "today.json", testToken, sample)
	put(h, "week.md", testToken, sampleWeek)
	w := get(h, "/")
	body := w.Body.String()
	for _, want := range []string{
		"Thursday, November 19",
		"9:30 AM–10:30 AM", // Dship, in Central time
		"Synced from the Mac 20 min ago",
		`<li class="past">`, // Dship is over
		"Artificial Intelligence <em>now</em>",
		"3:20 PM–10:00 PM (6h 40m)", // open time
		"overdue, due Fri Nov 13",
		`class="overdue high"`,
		"Thu Nov 26", // Thanksgiving, all day, not shifted a day by UTC
		"Friday, November 20 (4h booked)",
		"STS Lockup",
		".c0{background:#0088FF}",
	} {
		if !strings.Contains(body, want) {
			t.Errorf("page is missing %q", want)
		}
	}
	if strings.Contains(body, "<script>alert") {
		t.Error("event title was not escaped")
	}
	if strings.Contains(body, "display:none") {
		t.Error("a bad color reached the stylesheet")
	}
	if strings.Contains(body, "may be out of date") {
		t.Error("fresh data marked stale")
	}
}

func TestPageWarnsWhenStale(t *testing.T) {
	_, h := newTest(t, "2026-11-19T22:00:00Z")
	put(h, "today.json", testToken, sample)
	if !strings.Contains(get(h, "/").Body.String(), "may be out of date") {
		t.Error("3 h old data not marked stale")
	}
}

func TestSecurityHeaders(t *testing.T) {
	_, h := newTest(t, "2026-11-19T19:00:00Z")
	w := get(h, "/")
	csp := w.Header().Get("Content-Security-Policy")
	if !strings.Contains(csp, "default-src 'none'") || !strings.Contains(csp, "'nonce-") || strings.Contains(csp, "unsafe-inline") {
		t.Errorf("CSP: %q", csp)
	}
	nonce := csp[strings.Index(csp, "'nonce-")+7:]
	nonce = nonce[:strings.Index(nonce, "'")]
	if !strings.Contains(w.Body.String(), `nonce="`+nonce+`"`) {
		t.Error("page's style nonce doesn't match the CSP")
	}
	if w2 := get(h, "/"); w2.Header().Get("Content-Security-Policy") == csp {
		t.Error("nonce is reused across requests")
	}
	for k, v := range map[string]string{"X-Content-Type-Options": "nosniff", "X-Frame-Options": "DENY", "Cache-Control": "no-store"} {
		if got := w.Header().Get(k); got != v {
			t.Errorf("%s = %q, want %q", k, got, v)
		}
	}
}

func TestOtherRoutes(t *testing.T) {
	_, h := newTest(t, "2026-11-19T19:00:00Z")
	if w := get(h, "/healthz"); w.Code != 200 {
		t.Errorf("healthz: %d", w.Code)
	}
	if w := get(h, "/style.css"); w.Code != 200 || !strings.HasPrefix(w.Header().Get("Content-Type"), "text/css") {
		t.Errorf("style.css: %d %s", w.Code, w.Header().Get("Content-Type"))
	}
	for _, p := range []string{"/today.json", "/data/today.json", "/api/files/today.json", "/page.html"} {
		if w := get(h, p); w.Code == 200 {
			t.Errorf("GET %s should not serve anything", p)
		}
	}
}

func TestParseWeek(t *testing.T) {
	w := parseWeek(sampleWeek)
	if w.Title != "Daybook: the week of Friday, November 20" || len(w.Days) != 2 || len(w.Days[0].Items) != 2 {
		t.Fatalf("%+v", w)
	}
}
