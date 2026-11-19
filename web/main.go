// daybook-web serves a read-only Daybook page from the desktop.
//
// The Mac pushes today.json and week.md to it (PUT /api/files/<name>, with a
// bearer token) whenever Daybook writes them; anyone on the tailnet can then
// open the page from a browser that isn't on an Apple device. The page never
// writes anything back. Standard library only.
package main

import (
	"crypto/rand"
	"crypto/subtle"
	"embed"
	"encoding/base64"
	"errors"
	"flag"
	"fmt"
	"html/template"
	"io"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"
	_ "time/tzdata" // Windows has no zoneinfo database
	"unicode/utf8"
)

//go:embed page.html style.css
var assets embed.FS

const maxUpload = 512 << 10

// The only files the Mac may push, each with a check that it is what it says.
var allowed = map[string]func([]byte) error{
	"today.json": func(b []byte) error { _, err := parseSummary(b); return err },
	"week.md": func(b []byte) error {
		if !utf8.Valid(b) {
			return errors.New("not UTF-8")
		}
		return nil
	},
}

type server struct {
	dir   string
	token string
	loc   *time.Location
	now   func() time.Time
	page  *template.Template
	css   []byte
}

func main() {
	addr := flag.String("addr", "127.0.0.1:8098", "listen address")
	dir := flag.String("data", "data", "folder the pushed files are kept in")
	tz := flag.String("tz", "America/Chicago", "time zone for the page")
	flag.Parse()

	token := os.Getenv("DAYBOOK_WEB_TOKEN")
	if len(token) < 32 {
		log.Fatal("DAYBOOK_WEB_TOKEN must be set (32+ characters)")
	}
	s, err := newServer(*dir, token, *tz)
	if err != nil {
		log.Fatal(err)
	}
	srv := &http.Server{
		Addr:              *addr,
		Handler:           s.routes(),
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       15 * time.Second,
		WriteTimeout:      15 * time.Second,
	}
	log.Printf("daybook-web on %s, data in %s", *addr, *dir)
	log.Fatal(srv.ListenAndServe())
}

func newServer(dir, token, tz string) (*server, error) {
	loc, err := time.LoadLocation(tz)
	if err != nil {
		return nil, err
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, err
	}
	page, err := template.New("page.html").Funcs(funcs(loc)).ParseFS(assets, "page.html")
	if err != nil {
		return nil, err
	}
	css, err := assets.ReadFile("style.css")
	if err != nil {
		return nil, err
	}
	return &server{dir: dir, token: token, loc: loc, now: time.Now, page: page, css: css}, nil
}

func (s *server) routes() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /{$}", s.index)
	mux.HandleFunc("GET /style.css", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/css; charset=utf-8")
		w.Header().Set("Cache-Control", "max-age=300")
		w.Write(s.css)
	})
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, r *http.Request) { io.WriteString(w, "ok\n") })
	mux.HandleFunc("PUT /api/files/{name}", s.push)
	return headers(mux)
}

func headers(h http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hd := w.Header()
		hd.Set("X-Content-Type-Options", "nosniff")
		hd.Set("Referrer-Policy", "no-referrer")
		hd.Set("X-Frame-Options", "DENY")
		h.ServeHTTP(w, r)
	})
}

// push stores one file from the Mac. Only the names in allowed are accepted, so
// the name can't reach outside the data folder.
func (s *server) push(w http.ResponseWriter, r *http.Request) {
	got := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
	if subtle.ConstantTimeCompare([]byte(got), []byte(s.token)) != 1 {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	name := r.PathValue("name")
	check, ok := allowed[name]
	if !ok {
		http.Error(w, "unknown file", http.StatusNotFound)
		return
	}
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxUpload))
	if err != nil {
		http.Error(w, "too large", http.StatusRequestEntityTooLarge)
		return
	}
	if err := check(body); err != nil {
		http.Error(w, "invalid "+name+": "+err.Error(), http.StatusBadRequest)
		return
	}
	if err := writeAtomic(filepath.Join(s.dir, name), body); err != nil {
		log.Printf("saving %s: %v", name, err)
		http.Error(w, "could not save", http.StatusInternalServerError)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func writeAtomic(path string, b []byte) error {
	tmp, err := os.CreateTemp(filepath.Dir(path), ".push-*")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	if _, err := tmp.Write(b); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	return os.Rename(tmp.Name(), path)
}

var hexColor = regexp.MustCompile(`^#[0-9A-Fa-f]{6}$`)

type view struct {
	Nonce    string
	Colors   []colorRule
	Now      time.Time
	Summary  *Summary
	Synced   time.Time
	Stale    bool
	Week     Week
	colorIdx map[string]string
}

type colorRule struct{ Class, Hex string }

// index renders the page from whatever the Mac pushed last.
func (s *server) index(w http.ResponseWriter, r *http.Request) {
	v := view{Now: s.now().In(s.loc), colorIdx: map[string]string{}}
	if b, err := os.ReadFile(filepath.Join(s.dir, "today.json")); err == nil {
		if sum, err := parseSummary(b); err == nil {
			v.Summary = sum
			v.Synced = sum.GeneratedAt.In(s.loc)
			// Daybook rewrites today.json at least every 15 minutes while it's open.
			v.Stale = v.Now.Sub(sum.GeneratedAt) > 45*time.Minute
		}
	}
	if b, err := os.ReadFile(filepath.Join(s.dir, "week.md")); err == nil {
		v.Week = parseWeek(string(b))
	}

	// Calendar colors go in a nonce'd <style> rather than style="" attributes,
	// so the CSP can forbid inline styles.
	if v.Summary != nil {
		for _, list := range [][]Event{v.Summary.Today, v.Summary.Tomorrow, v.Summary.Upcoming} {
			for _, e := range list {
				if _, seen := v.colorIdx[e.Color]; seen || !hexColor.MatchString(e.Color) {
					continue
				}
				c := fmt.Sprintf("c%d", len(v.Colors))
				v.colorIdx[e.Color] = c
				v.Colors = append(v.Colors, colorRule{c, e.Color})
			}
		}
	}
	nb := make([]byte, 16)
	rand.Read(nb)
	v.Nonce = base64.RawURLEncoding.EncodeToString(nb)

	w.Header().Set("Content-Security-Policy", fmt.Sprintf(
		"default-src 'none'; style-src 'self' 'nonce-%s'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'", v.Nonce))
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	if err := s.page.Execute(w, &v); err != nil {
		log.Printf("render: %v", err)
	}
}

// ColorClass is called from the template.
func (v *view) ColorClass(hex string) string {
	if c, ok := v.colorIdx[hex]; ok {
		return c
	}
	return "c-none"
}

// Status is "past", "now" or "" for an event relative to the page's time.
func (v *view) Status(e Event) string {
	switch {
	case e.IsAllDay:
		return ""
	case !e.End.After(v.Now):
		return "past"
	case !e.Start.After(v.Now):
		return "now"
	}
	return ""
}

func funcs(loc *time.Location) template.FuncMap {
	return template.FuncMap{
		"clock": func(t time.Time) string { return t.In(loc).Format("3:04 PM") },
		"day":   func(t time.Time) string { return t.In(loc).Format("Mon Jan 2") },
		"longday": func(t time.Time) string {
			return t.In(loc).Format("Monday, January 2")
		},
		"stamp": func(t time.Time) string { return t.In(loc).Format("Mon Jan 2, 3:04 PM") },
		"ago": func(t, now time.Time) string {
			d := now.Sub(t).Round(time.Minute)
			switch {
			case d < time.Minute:
				return "just now"
			case d < time.Hour:
				return fmt.Sprintf("%d min ago", int(d.Minutes()))
			case d < 48*time.Hour:
				return fmt.Sprintf("%d h ago", int(d.Hours()))
			}
			return fmt.Sprintf("%d days ago", int(d.Hours()/24))
		},
		"freeEnd": func(f Free) time.Time {
			return f.Start.Add(time.Duration(f.Duration * float64(time.Second)))
		},
		"dur": func(sec float64) string {
			d := time.Duration(sec * float64(time.Second)).Round(time.Minute)
			h, m := int(d.Hours()), int(d.Minutes())%60
			switch {
			case h == 0:
				return fmt.Sprintf("%dm", m)
			case m == 0:
				return fmt.Sprintf("%dh", h)
			}
			return fmt.Sprintf("%dh %dm", h, m)
		},
		"due": func(t Task) string {
			if t.Due == nil {
				return ""
			}
			if t.DueHasTime {
				return t.Due.In(loc).Format("Mon Jan 2, 3:04 PM")
			}
			return t.Due.In(loc).Format("Mon Jan 2")
		},
		"prio": func(p int) string {
			// Reminders: 1 is high, 5 medium, 9 low, 0 none.
			switch {
			case p >= 1 && p <= 4:
				return "high"
			}
			return ""
		},
	}
}
