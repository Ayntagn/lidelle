package main

import (
	"context"
	"io/fs"
	"slices"
	"time"

	"lidelle/internal/bg"
	"lidelle/internal/remote"
)

// Local reads cannot be interrupted inside the filesystem. Keep at most
// two running per project; waiting requests live on their documents, so
// closing a tab removes its waiting work without a goroutine or queue.
const localReadLimit = 2

// localReadStuck is how long a read runs before it no longer holds its
// place, as one of a share that is gone, so that other files still open.
// It keeps running until the share answers.
const localReadStuck = 2 * time.Second

type localReader func(string, int64) (fs.FileInfo, []byte, error)

func (a *app) loadFile(d *document) {
	if remote.Is(d.path) {
		a.loadRemote(d)
		return
	}
	if d.sync == syncLoading || a.loadsClosed || d.dirty() {
		return
	}
	if d.pagedLoad != nil {
		d.pagedLoad()
		d.pagedLoad = nil
	}
	// Keep the previous error available while a retry is running.
	d.sync, d.localQueued, d.readingAt = syncLoading, true, time.Time{}
	a.startLocalReads(a.localRead)
}

// readDone answers what waits for the document's read, as it ends or the
// document closes.
func (d *document) readDone() {
	waits := d.readWaits
	d.readWaits = nil
	for _, w := range waits {
		w()
	}
}

func (a *app) startLocalReads(read localReader) {
	if a.loadsClosed {
		return
	}
	for _, d := range a.docs {
		if a.localReads >= localReadLimit {
			break
		}
		if !d.localQueued {
			continue
		}
		d.localQueued = false
		a.localReads++
		// held is whether the read still counts; both change it on the UI
		// thread, as the read ends or as it is stuck.
		held := true
		stuck := a.localStuck
		if stuck == 0 {
			stuck = localReadStuck
		}
		timer := time.AfterFunc(stuck, func() {
			a.post(func() {
				if held {
					held = false
					a.localReads--
					a.startLocalReads(read)
				}
			})
		})
		path, root := d.path, a.root
		useConfig := a.editorConfigApplies(path)
		ctx, cancel := context.WithCancel(context.Background())
		d.pagedLoad = cancel
		bg.Go(func() {
			var loaded localLoad
			if read != nil {
				loaded.info, loaded.data, loaded.err = read(path, maxOpenBytes)
			} else {
				loaded = openLocalText(ctx, path)
			}
			if useConfig && loaded.err == nil && loaded.paged == nil && editorConfigReadable(loaded.info) {
				loaded.config = readEditorConfig(ctx, path, loaded.data)
			}
			stop := func() bool { return true }
			if loaded.paged != nil {
				stop = context.AfterFunc(ctx, loaded.paged.Close)
			}
			timer.Stop()
			a.post(func() {
				if held {
					held = false
					a.localReads--
				}
				if ctx.Err() == nil && !a.loadsClosed && a.root == root && slices.Contains(a.docs, d) && d.path == path && d.sync == syncLoading && !d.dirty() {
					stop()
					d.pagedLoad = nil
					cancel()
					if loaded.paged != nil {
						a.pagedLoaded(d, loaded)
					} else {
						if loaded.err == nil {
							d.closePaged()
						}
						if loaded.config != nil && !a.editorConfigApplies(path) {
							loaded.config = nil
						}
						a.installLoadedText(d, path, loaded)
					}
				} else {
					cancel()
					d.readDone()
				}
				a.startLocalReads(read)
			})
		})
	}
}
