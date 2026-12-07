package termstatus

import (
	"bytes"
	"encoding/base64"
	"strconv"
	"strings"
	"sync"
	"unicode"
	"unicode/utf8"
)

const (
	maxSequence = 4096
	reply       = "\x1b]7501;?:states=idle,working,done,blocked,error:kinds=permission,question,auth\x1b\\"
)

type escapeState uint8

const (
	ground escapeState = iota
	escape
	osc
	oscEscape
	controlString
	controlEscape
)

type report struct {
	StatusRecord
	clear bool
}

// Observer reads OSC 7501 alongside the terminal emulator. Assign OnStatus
// before using it. The callback receives immutable snapshots in stream order
// and must not call back into the observer.
type Observer struct {
	OnStatus func(ProgramStatus)

	mu      sync.Mutex
	records statuses
	mode    escapeState
	body    [maxSequence - 2]byte
	size    int
}

// Observe consumes bytes from the program in read order, including escape
// sequences split across reads. Reply writes directly to the program's input.
func (o *Observer) Observe(output []byte, writeReply func([]byte)) {
	o.mu.Lock()
	changed, queries := false, 0
	for len(output) != 0 {
		if o.mode == ground {
			i := bytes.IndexByte(output, 0x1b)
			if i < 0 {
				break
			}
			o.mode, output = escape, output[i+1:]
			continue
		}
		b := output[0]
		output = output[1:]
		if b == 0x18 || b == 0x1a {
			o.mode = ground
			continue
		}
		switch o.mode {
		case escape:
			if b == 'c' {
				changed = o.records.remove(func(*StatusRecord) bool { return true }) || changed
			}
			o.startEscape(b)
		case osc:
			switch b {
			case 0x07:
				o.finishOSC(1, &queries, &changed)
				o.mode = ground
			case 0x1b:
				o.mode = oscEscape
			default:
				if o.size < len(o.body) {
					o.body[o.size] = b
					o.size++
				}
			}
		case oscEscape:
			if b == '\\' {
				o.finishOSC(2, &queries, &changed)
				o.mode = ground
			} else {
				o.startEscape(b)
			}
		case controlString:
			if b == 0x1b {
				o.mode = controlEscape
			}
		case controlEscape:
			if b == '\\' {
				o.mode = ground
			} else if b != 0x1b {
				o.mode = controlString
			}
		}
	}
	o.publish(changed)
	o.mu.Unlock()
	if writeReply != nil {
		for range queries {
			writeReply([]byte(reply))
		}
	}
}

func (o *Observer) startEscape(b byte) {
	switch b {
	case ']':
		o.mode, o.size = osc, 0
	case 'P', 'X', '^', '_':
		o.mode = controlString
	case 0x1b:
		o.mode = escape
	default:
		o.mode = ground
	}
}

func (o *Observer) finishOSC(terminator int, queries *int, changed *bool) {
	if o.size+2+terminator > maxSequence {
		return
	}
	body := string(o.body[:o.size])
	if body == "133;A" || strings.HasPrefix(body, "133;A;") {
		*changed = o.records.ended() || *changed
		return
	}
	value, ok := strings.CutPrefix(body, "7501;")
	if !ok {
		return
	}
	if value == "?" {
		*queries = *queries + 1
		return
	}
	if record, ok := parseReport(value); ok {
		*changed = o.records.apply(record) || *changed
	}
}

func (o *Observer) publish(changed bool) {
	if changed && o.OnStatus != nil {
		o.OnStatus(o.records.snapshot())
	}
}

// Snapshot returns the current status records.
func (o *Observer) Snapshot() ProgramStatus {
	o.mu.Lock()
	defer o.mu.Unlock()
	return o.records.snapshot()
}

// Seen acknowledges work that finished or failed.
func (o *Observer) Seen() {
	o.mu.Lock()
	defer o.mu.Unlock()
	o.publish(o.records.seen())
}

// Ended discards unfinished work when its process exits or gives control back
// to the shell.
func (o *Observer) Ended() {
	o.mu.Lock()
	defer o.mu.Unlock()
	o.publish(o.records.ended())
}

func parseReport(s string) (report, bool) {
	pairs := make(map[string]string, 7)
	for pair := range strings.SplitSeq(s, ":") {
		key, value, ok := strings.Cut(pair, "=")
		key, value = strings.TrimSpace(key), strings.TrimSpace(value)
		if len(key) > 16 {
			return report{}, false
		}
		if !ok || key == "" {
			continue
		}
		valid := !strings.ContainsFunc(value, func(r rune) bool {
			return !idChar(r) && r != ',' && r != '/' && r != '='
		})
		if !valid && key == "id" {
			return report{}, false
		}
		if valid {
			pairs[key] = value
		}
	}
	id := pairs["id"]
	app := pairs["app"]
	if len(id) > 128 || strings.Count(id, "/") >= 8 || len(app) > 32 {
		return report{}, false
	}
	if _, ok := pairs["id"]; ok {
		for part := range strings.SplitSeq(id, "/") {
			if !idPart(part) {
				return report{}, false
			}
		}
	}
	msg, ok := reportText(pairs["msg"], 2048)
	if !ok {
		return report{}, false
	}
	title, ok := reportText(pairs["title"], 192)
	if !ok {
		return report{}, false
	}
	r := report{StatusRecord: StatusRecord{ID: id, Progress: -1, Title: title, Message: msg}}
	if idPart(app) {
		r.App = app
	}
	switch pairs["state"] {
	case "idle":
		r.State = StatusIdle
	case "working":
		r.State = StatusWorking
	case "done":
		r.State = StatusDone
	case "blocked":
		r.State = StatusBlocked
	case "error":
		r.State = StatusError
	case "clear":
		r.clear = true
	default:
		return report{}, false
	}
	if r.State == StatusWorking || r.State == StatusBlocked {
		if n, err := strconv.ParseUint(pairs["progress"], 10, 8); err == nil && n <= 100 {
			r.Progress = int(n)
		}
	}
	if r.State == StatusBlocked {
		switch pairs["kind"] {
		case "permission":
			r.Kind = KindPermission
		case "question":
			r.Kind = KindQuestion
		case "auth":
			r.Kind = KindAuth
		}
	}
	return r, true
}

func idChar(r rune) bool {
	return r >= 'A' && r <= 'Z' || r >= 'a' && r <= 'z' || r >= '0' && r <= '9' || strings.ContainsRune("_.+-", r)
}

func idPart(s string) bool {
	return len(s) > 0 && len(s) <= 32 && !strings.ContainsFunc(s, func(r rune) bool { return !idChar(r) })
}

func reportText(v string, max int) (string, bool) {
	if len(v) > base64.StdEncoding.EncodedLen(max) {
		return "", false
	}
	encoding := base64.RawStdEncoding
	if strings.ContainsRune(v, '=') {
		encoding = base64.StdEncoding
	}
	p, err := encoding.DecodeString(v)
	if err != nil || len(p) > max || !utf8.Valid(p) {
		return "", false
	}
	s := string(p)
	return s, !strings.ContainsFunc(s, unicode.IsControl)
}
