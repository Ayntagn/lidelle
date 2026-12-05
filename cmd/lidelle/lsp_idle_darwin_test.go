package main

import (
	"encoding/json"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"testing"
	"time"
)

func TestGoplsIdleIntegration(t *testing.T) {
	if os.Getenv("LIDELLE_RUN_REAL_GOPLS") != "1" {
		t.Skip("set LIDELLE_RUN_REAL_GOPLS=1 to exercise an installed gopls")
	}
	gopls, err := exec.LookPath("gopls")
	if err != nil {
		t.Fatal(err)
	}
	t.Setenv("GOPROXY", "off")
	t.Setenv("GOWORK", "off")
	old := lspIdleTimeout
	lspIdleTimeout = 250 * time.Millisecond
	t.Cleanup(func() { lspIdleTimeout = old })
	hs := newHarness(t, false)
	manifest, err := json.Marshal(map[string]any{"name": "m1-gopls", "contributes": map[string]any{
		"languageServers": []any{map[string]any{"id": "m1-gopls.go", "languages": []string{"go"}, "command": gopls}},
	}})
	if err != nil {
		t.Fatal(err)
	}
	host := withPlugins(hs, map[string]map[string]string{"m1-gopls": {"plugin.json": string(manifest)}})
	t.Cleanup(stopServers)
	a := hs.a
	path := hs.path("broken.go")
	if err := os.WriteFile(path, []byte("package main\nvar x = missingForIdleTest\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	pid := func() int {
		out, err := exec.Command("/bin/ps", "-axo", "pid=,ppid=,comm=").Output()
		if err != nil {
			t.Fatal(err)
		}
		for ln := range strings.SplitSeq(string(out), "\n") {
			col := strings.Fields(ln)
			if len(col) == 3 && col[1] == strconv.Itoa(os.Getpid()) && strings.HasSuffix(col[2], "/gopls") {
				n, _ := strconv.Atoi(col[0])
				return n
			}
		}
		return 0
	}
	key := serverKey(a.root, "m1-gopls.go")
	if _, declared := serverByID("m1-gopls.go"); declared == nil {
		t.Fatal("fixture did not install its language server")
	}
	open := func() int {
		a.openFile(path, true)
		hs.until("gopls published its diagnostic", func() bool {
			if s := serverOf(key); s.live() == nil {
				return false
			}
			for _, d := range host.diagnosticsOf(path) {
				if strings.Contains(d.Message, "undefined: missingForIdleTest") {
					return true
				}
			}
			return false
		})
		n := pid()
		if n == 0 {
			t.Fatal("no direct gopls child found")
		}
		return n
	}
	first := open()
	s := serverOf(key)
	client := s.live()
	started := time.Now()
	a.dropTab(a.activeTab())
	select {
	case <-client.Done():
	case <-time.After(3 * time.Second):
		t.Fatal("gopls shutdown timed out")
	}
	elapsed := time.Since(started)
	if live := pid(); live != 0 {
		t.Fatalf("unexpected gopls process %d after shutdown", live)
	}
	next := open()
	if next == first {
		t.Fatalf("reopen used the old pid %d", next)
	}
	t.Logf("gopls pid %d exited in %s at 250ms idle, reopened pid %d and received diagnostic", first, elapsed.Round(time.Millisecond), next)
}
