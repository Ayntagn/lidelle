package main

import (
	"fmt"
	"image"
	"lidelle/internal/termstatus"
	"os"
	"testing"
	"time"
)

// TestShotProgramStatus shoots the pill over a terminal whose programs
// say what they do (OSC 7501), in each state, dark and light.
func TestShotProgramStatus(t *testing.T) {
	if os.Getenv("SHOTS") == "" {
		t.Skip("SHOTS is not set")
	}
	cases := []struct {
		name string
		recs []termstatus.StatusRecord
	}{
		{"working", []termstatus.StatusRecord{{State: termstatus.StatusWorking, App: "cargo", Message: "Compiling lidelle v0.16.2", Progress: -1}}},
		{"progress", []termstatus.StatusRecord{{State: termstatus.StatusWorking, App: "cargo", Message: "Compiling lidelle v0.16.2", Progress: 42}}},
		{"blocked", []termstatus.StatusRecord{{State: termstatus.StatusBlocked, Kind: termstatus.KindPermission, App: "claude-code", Progress: -1}}},
		{"many", []termstatus.StatusRecord{
			{ID: "", State: termstatus.StatusWorking, App: "codex", Title: "Refactor the renderer to batch glyph uploads across frames", Message: "Reading cmd/lidelle/termstatus.go and twenty other files in the project before it writes anything", Progress: 87},
			{ID: "a", State: termstatus.StatusWorking, App: "codex", Progress: -1},
			{ID: "b", State: termstatus.StatusIdle, App: "codex", Progress: -1},
		}},
		{"done", []termstatus.StatusRecord{{State: termstatus.StatusDone, App: "codex", Message: "Fixed the bug", Progress: -1}}},
		{"failed", []termstatus.StatusRecord{{State: termstatus.StatusError, App: "deploy", Title: "eu-west", Progress: -1}}},
	}
	for _, dark := range []bool{true, false} {
		for _, tc := range cases {
			hs := newHarness(t, dark)
			a := hs.a
			s := hcSession(t, a, "")
			s.title = "zsh"
			a.window.PanelOpen = true
			a.programStatus(s, s.term, termstatus.ProgramStatus{Records: []termstatus.StatusRecord{{State: termstatus.StatusWorking, App: "x", Progress: -1}}})
			a.programStatus(s, s.term, termstatus.ProgramStatus{Records: tc.recs})
			hs.tt.SetScale(2)
			for range 12 {
				hs.tt.Advance(16 * time.Millisecond)
				hs.tt.Frame()
			}
			name := fmt.Sprintf("prog-%s-%v", tc.name, dark)
			hs.shotRect(name, image.Rect(560, 470, 1200, 560), 2)
		}
	}
}
