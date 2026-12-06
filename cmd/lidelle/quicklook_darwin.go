package main

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"sync"
)

func quickLookAvailable() bool { return macKeys() }

type quickLookRequest struct {
	root, file string
}

type quickLookRun struct {
	cancel context.CancelFunc
	next   quickLookRequest
}

var quickLookRuns struct {
	sync.Mutex
	active map[*app]*quickLookRun
}

// The launcher returns Wait for the one child it starts.
var launchQuickLook = func(ctx context.Context, path string, args ...string) (func() error, error) {
	cmd := exec.CommandContext(ctx, path, args...)
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	return cmd.Wait, nil
}

func (a *app) openQuickLook(file string) {
	if a.loadsClosed {
		return
	}
	abs, err := filepath.Abs(file)
	if err != nil {
		a.tell(note{message: fmt.Sprintf(wave2bText().QuickLookUnavailable, filepath.Base(file))})
		return
	}
	req := quickLookRequest{root: a.root, file: abs}
	quickLookRuns.Lock()
	defer quickLookRuns.Unlock()
	if run := quickLookRuns.active[a]; run != nil {
		run.next = req
		run.cancel()
		return
	}
	ctx, cancel := context.WithCancel(context.Background())
	run := &quickLookRun{cancel: cancel}
	if quickLookRuns.active == nil {
		quickLookRuns.active = make(map[*app]*quickLookRun)
	}
	quickLookRuns.active[a] = run
	launch := launchQuickLook
	go func() {
		for {
			missing, err := previewFileWithQuickLook(ctx, req.file, launch)
			quickLookRuns.Lock()
			canceled := ctx.Err() != nil
			run.cancel()
			next := run.next
			if next.file == "" {
				delete(quickLookRuns.active, a)
				if len(quickLookRuns.active) == 0 {
					quickLookRuns.active = nil
				}
				quickLookRuns.Unlock()
				if !canceled && (err != nil || missing) {
					a.post(func() {
						if a.loadsClosed || a.root != req.root {
							return
						}
						msg := wave2bText().QuickLookFailed
						if missing {
							msg = wave2bText().QuickLookUnavailable
						}
						a.tell(note{message: fmt.Sprintf(msg, filepath.Base(req.file))})
					})
				}
				return
			}
			req, run.next = next, quickLookRequest{}
			ctx, run.cancel = context.WithCancel(context.Background())
			quickLookRuns.Unlock()
		}
	}()
}

func previewFileWithQuickLook(ctx context.Context, file string, launch func(context.Context, string, ...string) (func() error, error)) (missing bool, err error) {
	if ctx.Err() != nil {
		return false, ctx.Err()
	}
	if info, err := os.Stat(file); err != nil || !info.Mode().IsRegular() {
		return true, nil
	}
	wait, err := launch(ctx, "/usr/bin/qlmanage", "-p", file)
	if err != nil {
		return false, err
	}
	return false, wait()
}

// A replacement waits for the canceled child to be reaped before starting.
func (a *app) closeQuickLook() {
	quickLookRuns.Lock()
	defer quickLookRuns.Unlock()
	if run := quickLookRuns.active[a]; run != nil {
		run.next = quickLookRequest{}
		run.cancel()
	}
}
