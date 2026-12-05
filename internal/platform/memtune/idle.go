// Package memtune configures Go's heap and returns unused pages after a quiet spell.
package memtune

import (
	"os"
	"runtime/debug"
	"sync"
	"time"
)

func Configure() {
	if _, configured := os.LookupEnv("GOGC"); !configured {
		debug.SetGCPercent(40)
	}
}

const idleDelay = 3 * time.Second
const closeDelay = 1500 * time.Millisecond

// Idle uses a one-shot timer to return pages after tabs or projects close.
// Input postpones a pending collection so it does not interrupt editing.
type Idle struct {
	mu      sync.Mutex
	due     time.Time
	timer   *time.Timer
	collect func()
	closed  bool
	running bool
}

func NewIdle() *Idle {
	var collect func()
	if os.Getenv("LIDELLE_IDLE_RECLAIM") != "0" {
		// FreeOSMemory forces a GC and then scavenges unused pages.
		collect = debug.FreeOSMemory
	}
	return &Idle{collect: collect}
}

func (i *Idle) Activity()   { i.arm(idleDelay, false) }
func (i *Idle) AfterClose() { i.arm(closeDelay, true) }

func (i *Idle) arm(delay time.Duration, released bool) {
	if i == nil {
		return
	}
	i.mu.Lock()
	defer i.mu.Unlock()
	if i.closed || i.collect == nil || !released && i.due.IsZero() {
		return
	}
	i.due = time.Now().Add(delay)
	if i.timer == nil {
		i.timer = time.AfterFunc(delay, i.run)
	} else {
		i.timer.Reset(delay)
	}
}

func (i *Idle) run() {
	i.mu.Lock()
	if i.closed || i.due.IsZero() {
		i.mu.Unlock()
		return
	}
	if wait := time.Until(i.due); wait > 0 || i.running {
		i.timer.Reset(max(50*time.Millisecond, wait))
		i.mu.Unlock()
		return
	}
	i.due, i.running = time.Time{}, true
	i.mu.Unlock()
	i.collect()
	i.mu.Lock()
	i.running = false
	i.mu.Unlock()
}

func (i *Idle) Stop() {
	if i == nil {
		return
	}
	i.mu.Lock()
	defer i.mu.Unlock()
	i.closed = true
	if i.timer != nil {
		i.timer.Stop()
	}
}
