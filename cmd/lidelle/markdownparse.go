package main

import (
	"bytes"
	"path/filepath"
	"strings"
	"sync"
	"unicode/utf8"

	"github.com/egoist/mygo/ui"
	"github.com/yuin/goldmark/ast"
	"github.com/yuin/goldmark/text"
)

// markdownParse owns the immutable tree for one document revision. Live
// Preview needs offsets into the original text. Reading can use that tree
// unless its existing comment and MDX preprocessing modifies the source.
type markdownParse struct {
	snap ui.TextSnapshot
	path string
	math bool

	originalOnce sync.Once
	original     []byte
	body         []byte
	skip         int
	liveOnce     sync.Once
	live         ast.Node
	runeOnce     sync.Once
	runeAt       func(int) int
	readingOnce  sync.Once
	readingBody  []byte
	reading      ast.Node
}

func (d *document) markdownAtRevision(snap ui.TextSnapshot, math bool) *markdownParse {
	p := d.markdownParse
	if p == nil || p.snap.Version() != snap.Version() || p.path != d.path || p.math != math {
		p = &markdownParse{snap: snap, path: d.path, math: math}
		d.markdownParse = p
	}
	return p
}

func (p *markdownParse) source() []byte {
	p.originalOnce.Do(func() {
		if p.original == nil {
			p.original = []byte(p.snap.String())
		}
		p.body, p.skip = markdownSkipFrontMatter(p.original)
	})
	return p.original
}

func (p *markdownParse) liveTree() ast.Node {
	p.liveOnce.Do(func() {
		p.source()
		p.live = markdownParser(p.math).Parse(text.NewReader(p.body))
	})
	return p.live
}

func (p *markdownParse) readingTree() ([]byte, int, ast.Node) {
	p.readingOnce.Do(func() {
		p.source()
		body := markdownStripComments(p.body)
		if strings.EqualFold(filepath.Ext(p.path), ".mdx") {
			body = markdownMdx(body)
		}
		if bytes.Equal(body, p.body) {
			p.readingBody, p.reading = p.body, p.liveTree()
			return
		}
		p.readingBody = body
		p.reading = markdownParser(p.math).Parse(text.NewReader(body))
	})
	return p.readingBody, p.skip, p.reading
}

func (p *markdownParse) runeOffsets() func(int) int {
	p.runeOnce.Do(func() { p.runeAt = markdownRuneOffsets(p.source()) })
	return p.runeAt
}

// markdownRuneOffsets translates Goldmark's byte coordinates to MyGo rune
// offsets with a checkpoint every 256 bytes in Unicode text.
func markdownRuneOffsets(src []byte) func(int) int {
	if len(src) == utf8.RuneCount(src) {
		return func(b int) int { return max(0, min(b, len(src))) }
	}
	const stride = 256
	checkpoints := make([]int, len(src)/stride+1)
	n := 0
	for i, b := range src {
		if i%stride == 0 {
			checkpoints[i/stride] = n
		}
		if utf8.RuneStart(b) {
			n++
		}
	}
	return func(b int) int {
		b = max(0, min(b, len(src)))
		if b == len(src) {
			return n
		}
		for b > 0 && !utf8.RuneStart(src[b]) {
			b--
		}
		block := b / stride
		count := checkpoints[block]
		for _, ch := range src[block*stride : b] {
			if utf8.RuneStart(ch) {
				count++
			}
		}
		return count
	}
}

func (d *document) releaseLivePreview() {
	if d.live != nil && d.live.wait != nil {
		d.live.wait.Stop()
	}
	d.live = nil
}

func (d *document) releaseAnalysis() {
	d.cancelOfflineSyntax()
	if d.foldScan.timer != nil {
		d.foldScan.timer.Stop()
	}
	d.foldScan = foldScan{}
	d.markdownParse = nil
	d.releaseLivePreview()
}
