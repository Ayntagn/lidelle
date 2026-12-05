package pagedtext

import (
	"context"
	"io"
	"slices"
	"strings"
	"unicode/utf8"

	"lidelle/internal/kernel/text"
)

type byteChange struct {
	start, end, length int64
}

type pageHistory struct {
	before, after *pieceState
	changes       []byteChange
	repairs       []byteChange
}

type pageMapping struct {
	version uint64
	changes []byteChange
	repairs []byteChange
}

func (p *Paged) History() (canUndo, canRedo bool) {
	p.mu.RLock()
	defer p.mu.RUnlock()
	return len(p.undo) != 0, len(p.redo) != 0
}

func (p *Paged) MapOffset(page Page, physical int64) int64 {
	p.mu.RLock()
	defer p.mu.RUnlock()
	if page.source != p {
		return min(physical, p.state.size())
	}
	for _, mapping := range p.mappings {
		if mapping.version <= page.version {
			continue
		}
		physical = mapPageOffset(mapPageOffset(physical, mapping.changes), mapping.repairs)
	}
	return min(physical, p.state.size())
}

func mapPageOffset(physical int64, changes []byteChange) int64 {
	var delta int64
	for _, change := range changes {
		if physical <= change.start {
			break
		}
		if physical < change.end {
			return change.start + min(physical-change.start, change.length) + delta
		}
		delta += change.length - (change.end - change.start)
	}
	return physical + delta
}

func (p *Paged) advance(state *pieceState, changes, repairs []byteChange) {
	p.version++
	p.state = state
	const mappingsRetained = 256
	if len(p.mappings) == mappingsRetained {
		copy(p.mappings, p.mappings[1:])
		p.mappings = p.mappings[:mappingsRetained-1]
	}
	p.mappings = append(p.mappings, pageMapping{p.version, changes, repairs})
}

func (p *Paged) undoEdit(redo bool) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	if redo {
		if len(p.redo) == 0 {
			return false
		}
		history := p.redo[len(p.redo)-1]
		p.redo = removeLast(p.redo)
		p.pushUndo(history)
		p.advance(history.after, history.changes, history.repairs)
		return true
	}
	if len(p.undo) == 0 {
		return false
	}
	history := p.undo[len(p.undo)-1]
	p.undo = removeLast(p.undo)
	p.undoPieces -= len(history.before.pieces)
	p.redo = append(p.redo, history)
	p.advance(history.before, invertChanges(history.repairs), invertChanges(history.changes))
	return true
}

func (p *Paged) pushUndo(history pageHistory) {
	// Bound the metadata retained by immutable piece-table versions. The
	// inserted text itself is shared by pieces across all those versions.
	const maxUndoPieces = 200000
	const maxUndoSteps = 10000
	p.undo = append(p.undo, history)
	p.undoPieces += len(history.before.pieces)
	for len(p.undo) > maxUndoSteps || len(p.undo) > 1 && p.undoPieces > maxUndoPieces {
		p.undoPieces -= len(p.undo[0].before.pieces)
		p.undo[0] = pageHistory{}
		p.undo = p.undo[1:]
	}
}

func invertChanges(changes []byteChange) []byteChange {
	inverse := make([]byteChange, 0, len(changes))
	var delta int64
	for _, change := range changes {
		at := change.start + delta
		inverse = append(inverse, byteChange{start: at, end: at + change.length, length: change.end - change.start})
		delta += change.length - (change.end - change.start)
	}
	return inverse
}

func removeLast(history []pageHistory) []pageHistory {
	last := len(history) - 1
	history[last] = pageHistory{}
	return history[:last]
}

func (p *Paged) applyEdits(page *Page, edits []Edit) (bool, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return false, ErrNotOpen
	}
	if page != nil && (page.source != p || page.version != p.version) {
		return false, ErrStale
	}
	if len(edits) == 0 {
		return false, nil
	}
	if err := p.source.check(); err != nil {
		return false, err
	}
	version := p.state
	if page != nil && (page.Start < version.start() || page.End < page.Start || page.End > version.size()) {
		return false, ErrPageRange
	}
	capture := pageCapture{source: p.source, state: version, index: p.index}
	coords := func(value int) (int64, error) {
		if page != nil {
			return page.PhysicalOffset(value)
		}
		ctx := context.Background()
		off, err := capture.offset(ctx, metricUTF8, int64(value))
		if err != nil {
			return 0, err
		}
		point, err := capture.metricAt(ctx, off)
		if err == nil && point.utf8 != int64(value) {
			err = ErrEdit
		}
		return off, err
	}
	next := make([]textPiece, 0, len(version.pieces)+2*len(edits))
	changes := make([]byteChange, 0, len(edits))
	prevEnd := version.start()
	previousLogical := 0
	for _, edit := range edits {
		if edit.Span.Start < previousLogical || edit.Span.End < edit.Span.Start || !utf8.ValidString(edit.Text) {
			return false, ErrEdit
		}
		previousLogical = edit.Span.End
		start, err := coords(edit.Span.Start)
		if err != nil {
			return false, err
		}
		end, err := coords(edit.Span.End)
		if err != nil {
			return false, err
		}
		if start == end && edit.Text == "" {
			continue
		}
		if page != nil && page.Text[edit.Span.Start:edit.Span.End] == edit.Text {
			continue
		}
		next = version.appendRange(next, prevEnd-version.start(), start-version.start())
		breaks := page
		if version.forced {
			breaks = nil
		}
		replace := replacementBytes(edit, breaks, version.meta.LineEnding, p.prefer)
		if replace != "" {
			next = append(next, textPiece{length: int64(len(replace)), added: replace})
		}
		prevEnd = end
		changes = append(changes, byteChange{start: start, end: end, length: int64(len(replace))})
	}
	if len(changes) == 0 {
		return false, nil
	}
	next = version.appendRange(next, prevEnd-version.start(), version.length())
	next, repairs, err := normalizePieceJoins(next, p.source.reader, version.start())
	if err != nil {
		return false, err
	}
	if err := p.source.check(); err != nil {
		return false, err
	}
	result := pieceLayout(next, version.meta, version.forced)
	p.pushUndo(pageHistory{before: version, after: result, changes: changes, repairs: repairs})
	clear(p.redo)
	p.redo = p.redo[:0]
	p.advance(result, changes, repairs)
	return true, nil
}

func replacementBytes(edit Edit, page *Page, ending, preferred text.LineEnding) string {
	value := edit.Text
	if !strings.ContainsAny(value, "\r\n") {
		return strings.Clone(value)
	}
	mixed := ending == text.Mixed || page != nil && (len(page.crlf) != 0 || len(page.cr) != 0)
	if ending == text.Mixed {
		ending = preferred
	}
	if strings.IndexByte(value, '\r') >= 0 {
		value = strings.ReplaceAll(strings.ReplaceAll(value, "\r\n", "\n"), "\r", "\n")
	}
	if mixed && page != nil {
		return mixedReplacement(value, page, edit.Span, ending)
	}
	if ending == text.CRLF {
		return strings.Clone(strings.ReplaceAll(value, "\n", "\r\n"))
	}
	if ending == text.CR {
		return strings.Clone(strings.ReplaceAll(value, "\n", "\r"))
	}
	return strings.Clone(value)
}

func mixedReplacement(value string, page *Page, span text.Span, fallback text.LineEnding) string {
	old := page.Text[span.Start:span.End]
	var oldOffset, previous = span.Start, text.LF
	if next := strings.IndexByte(page.Text[span.End:], '\n'); next >= 0 {
		fallback = page.endingAt(span.End + next + 1)
	} else if prior := strings.LastIndexByte(page.Text[:span.End], '\n'); prior >= 0 {
		fallback = page.endingAt(prior + 1)
	}
	var out strings.Builder
	out.Grow(len(value))
	for {
		next := strings.IndexByte(value, '\n')
		if next < 0 {
			out.WriteString(value)
			return out.String()
		}
		out.WriteString(value[:next])
		ending := fallback
		if consumed := strings.IndexByte(old, '\n'); consumed >= 0 {
			oldOffset += consumed + 1
			ending = page.endingAt(oldOffset)
			old = old[consumed+1:]
		}
		if next == 0 && previous == text.CR && ending == text.LF {
			ending = text.CRLF
		}
		switch ending {
		case text.CRLF:
			out.WriteString("\r\n")
		case text.CR:
			out.WriteByte('\r')
		default:
			out.WriteByte('\n')
		}
		previous = ending
		value = value[next+1:]
	}
}

func (p *Page) endingAt(after int) text.LineEnding {
	_, ok := slices.BinarySearch(p.crlf, uint16(after))
	if ok {
		return text.CRLF
	}
	if _, ok := slices.BinarySearch(p.cr, uint16(after)); ok {
		return text.CR
	}
	return text.LF
}

func (s *pieceState) appendRange(dst []textPiece, start, end int64) []textPiece {
	if start == end {
		return dst
	}
	index, local := s.pieceAt(start)
	for remaining := end - start; remaining > 0; {
		piece := s.pieces[index]
		n := min(remaining, piece.length-local)
		dst = append(dst, piece.slice(local, local+n))
		remaining -= n
		index++
		local = 0
	}
	return dst
}

// Upgrade the LF at a new CR+LF seam to CRLF so two old breaks remain two.
func normalizePieceJoins(pieces []textPiece, reader io.ReaderAt, offset int64) ([]textPiece, []byteChange, error) {
	if len(pieces) < 2 {
		return pieces, nil, nil
	}
	result := make([]textPiece, 0, len(pieces))
	result = append(result, pieces[0])
	offset += pieces[0].length
	var repairs []byteChange
	for _, piece := range pieces[1:] {
		seam := offset
		offset += piece.length
		prev := result[len(result)-1]
		if prev.added == "" && piece.added == "" && prev.start+prev.length == piece.start {
			result[len(result)-1].length += piece.length
			continue
		}
		// The only bytes that need examination are at the new seam.
		left, err := pieceByte(reader, prev, prev.length-1)
		if err != nil {
			return nil, nil, err
		}
		if left == '\r' {
			right, err := pieceByte(reader, piece, 0)
			if err != nil {
				return nil, nil, err
			}
			if right == '\n' {
				repairs = append(repairs, byteChange{start: seam, end: seam + 1, length: 2})
				result = append(result, textPiece{length: 2, added: "\r\n"})
				if piece.length == 1 {
					continue
				}
				piece = piece.slice(1, piece.length)
			}
		}
		result = append(result, piece)
	}
	return result, repairs, nil
}

func pieceByte(reader io.ReaderAt, piece textPiece, off int64) (byte, error) {
	if piece.added != "" {
		return piece.added[off], nil
	}
	var value [1]byte
	err := readAt(reader, value[:], piece.start+off)
	return value[0], err
}

func (p *Paged) setMeta(meta text.TextMeta) (bool, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return false, ErrNotOpen
	}
	state := p.state
	if meta.BOM == state.meta.BOM && meta.LineEnding == state.meta.LineEnding {
		return false, nil
	}
	changeEnding := meta.LineEnding != state.meta.LineEnding
	if changeEnding && meta.LineEnding >= text.Mixed {
		return false, ErrEnding
	}
	updated := *state
	updated.meta = meta
	updated.forced = state.forced || changeEnding
	var changes []byteChange
	if updated.start() != state.start() {
		changes = []byteChange{{start: 0, end: state.start(), length: updated.start()}}
	}
	// Metadata follows the document, including edits undone after toggling it.
	for _, history := range [][]pageHistory{p.undo, p.redo} {
		for i, entry := range history {
			before, after := *entry.before, *entry.after
			before.meta, after.meta = meta, meta
			before.forced, after.forced = updated.forced, updated.forced
			history[i].before, history[i].after = &before, &after
			if shift := updated.start() - state.start(); shift != 0 {
				history[i].changes = shiftChanges(entry.changes, shift)
				history[i].repairs = shiftChanges(entry.repairs, shift)
			}
		}
	}
	p.advance(&updated, changes, nil)
	return true, nil
}

func shiftChanges(changes []byteChange, shift int64) []byteChange {
	shifted := slices.Clone(changes)
	for i := range shifted {
		shifted[i].start += shift
		shifted[i].end += shift
	}
	return shifted
}
