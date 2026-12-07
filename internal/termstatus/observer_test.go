package termstatus

import (
	"encoding/base64"
	"strings"
	"testing"
)

func TestObserverSplitReports(t *testing.T) {
	var replies []string
	var snapshot ProgramStatus
	observer := Observer{OnStatus: func(status ProgramStatus) { snapshot = status }}
	write := func(reply []byte) { replies = append(replies, string(reply)) }
	message := base64.RawStdEncoding.EncodeToString([]byte("Confirm\u202e?"))
	stream := "\x1b]7501;?\x07" +
		"\x1b]7501;state=working:app=build\x1b\\" +
		"\x1b]7501;id=local:state=done\x07" +
		"\x1b]7501;state=blocked:id=remote:kind=permission:progress=40:msg=" + message + "\x1b\\"
	for i := range len(stream) {
		observer.Observe([]byte(stream[i:i+1]), write)
	}
	if len(replies) != 1 || replies[0] != reply {
		t.Fatalf("feature detection replies = %q", replies)
	}
	if got, ok := snapshot.Top(); !ok || got.ID != "remote" || got.App != "build" ||
		got.Kind != KindPermission || got.Progress != 40 || got.Message != "Confirm?" {
		t.Fatalf("top record = %+v, present = %t", got, ok)
	}
	observer.Observe([]byte("\x1b]133;A\x07"), nil)
	if got := observer.Snapshot().Records; len(got) != 1 || got[0].ID != "local" || got[0].State != StatusDone {
		t.Fatalf("records at the next shell prompt = %+v", got)
	}
	observer.Seen()
	if got, _ := snapshot.Top(); got.State != StatusIdle {
		t.Fatalf("seen record = %+v", got)
	}
	observer.Observe([]byte("\x1bc"), nil)
	if len(snapshot.Records) != 0 {
		t.Fatalf("records after terminal reset = %+v", snapshot.Records)
	}
}

func TestObserverRejectsInvalidReports(t *testing.T) {
	var observer Observer
	observer.Observe([]byte("\x1b]7501;state=working:app=agent\x07"), nil)
	for _, body := range []string{
		"state=clear:id=/missing",
		"state=clear:id=bad;id",
		"state=error:msg=" + base64.RawStdEncoding.EncodeToString([]byte("bad\ntext")),
		"state=error:msg=" + strings.Repeat("a", maxSequence),
	} {
		observer.Observe([]byte("\x1b]7501;"+body+"\x07"), nil)
		if got, ok := observer.Snapshot().Top(); !ok || got.State != StatusWorking || got.App != "agent" {
			t.Fatalf("record changed after an invalid report: %+v", got)
		}
	}
}
