package memtune

import (
	"testing"
	"time"
)

func TestIdleCollectionIsOneShot(t *testing.T) {
	collected := make(chan struct{}, 2)
	idle := &Idle{collect: func() { collected <- struct{}{} }}
	t.Cleanup(idle.Stop)
	idle.Activity()
	if idle.timer != nil {
		t.Fatal("input alone scheduled heap reclamation")
	}
	// A batch of closures resets the deadline on the same timer.
	for range 3 {
		idle.arm(10*time.Millisecond, true)
	}
	select {
	case <-collected:
	case <-time.After(time.Second):
		t.Fatal("idle window did not collect")
	}
	select {
	case <-collected:
		t.Fatal("the same activity burst collected twice")
	case <-time.After(20 * time.Millisecond):
	}
	idle.arm(time.Hour, true)
	idle.Stop()
	if idle.timer.Stop() {
		t.Fatal("stopping the window left collection scheduled")
	}
}
