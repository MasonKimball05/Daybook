package main

import (
	"bufio"
	"encoding/json"
	"strings"
	"time"
)

// Summary is the part of Daybook's today.json the page shows. Unknown keys are
// ignored, so the Mac app can add fields without breaking the page.
type Summary struct {
	GeneratedAt   time.Time `json:"generatedAt"`
	Today         []Event   `json:"today"`
	Tomorrow      []Event   `json:"tomorrow"`
	Upcoming      []Event   `json:"upcoming"`
	FreeToday     []Free    `json:"freeToday"`
	TasksOverdue  []Task    `json:"tasksOverdue"`
	TasksDueToday []Task    `json:"tasksDueToday"`
	TasksUndated  []Task    `json:"tasksUndated"`
}

type Event struct {
	Title    string    `json:"title"`
	Calendar string    `json:"calendar"`
	Color    string    `json:"color"`
	Start    time.Time `json:"start"`
	End      time.Time `json:"end"`
	IsAllDay bool      `json:"isAllDay"`
	Location string    `json:"location"`
}

type Free struct {
	Start    time.Time `json:"start"`
	Duration float64   `json:"duration"` // seconds
}

type Task struct {
	Title      string     `json:"title"`
	List       string     `json:"list"`
	Due        *time.Time `json:"due"`
	DueHasTime bool       `json:"dueHasTime"`
	Priority   int        `json:"priority"`
}

func parseSummary(b []byte) (*Summary, error) {
	var s Summary
	if err := json.Unmarshal(b, &s); err != nil {
		return nil, err
	}
	return &s, nil
}

// Week is week.md broken into days. week.md is Daybook's own small Markdown
// (one "# " title, a "## " per day, "- " lines), so a full Markdown renderer
// isn't needed, and rendering it as data keeps html/template's escaping.
type Week struct {
	Title string
	Days  []WeekDay
}

type WeekDay struct {
	Heading string
	Items   []string
}

func parseWeek(md string) Week {
	var w Week
	sc := bufio.NewScanner(strings.NewReader(md))
	for sc.Scan() {
		line := strings.TrimRight(sc.Text(), " \t\r")
		switch {
		case strings.HasPrefix(line, "## "):
			w.Days = append(w.Days, WeekDay{Heading: strings.TrimPrefix(line, "## ")})
		case strings.HasPrefix(line, "# "):
			w.Title = strings.TrimPrefix(line, "# ")
		case strings.HasPrefix(line, "- ") && len(w.Days) > 0:
			d := &w.Days[len(w.Days)-1]
			d.Items = append(d.Items, strings.TrimPrefix(line, "- "))
		}
	}
	return w
}
