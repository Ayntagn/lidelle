package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io/fs"
	"path/filepath"
	"strings"
	"unicode/utf8"

	"golang.org/x/text/encoding/charmap"

	"lidelle/internal/editorconfig"
	"lidelle/internal/kernel/text"
	"lidelle/internal/pagedtext"
	"lidelle/internal/remote"
	"lidelle/locales"
)

func (a *app) editorConfigAvailable() bool {
	return a.root != "" && a.folderPrefs != nil && !remote.Is(a.root)
}

func (a *app) editorConfigEnabled() bool {
	return a.editorConfigAvailable() && bytes.Equal(a.folderPrefs.f.Raw("editorConfig"), []byte("true"))
}

func (a *app) editorConfigApplies(path string) bool {
	if !a.editorConfigEnabled() || path == "" || remote.Is(path) {
		return false
	}
	rel, err := filepath.Rel(a.root, path)
	return err == nil && rel != "." && rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator))
}

func (a *app) toggleEditorConfig() {
	if !a.editorConfigAvailable() {
		a.tell(note{message: locales.Wave2A(locales.EditorConfigUnavailable)})
		return
	}
	raw, message := json.RawMessage("true"), locales.EditorConfigEnabled
	if a.editorConfigEnabled() {
		raw, message = json.RawMessage("false"), locales.EditorConfigDisabled
	}
	folder := a.folderPrefs.f
	if err := folder.Set("editorConfig", raw); err != nil {
		a.fail("%s", locales.FailSave(folder.Path, err.Error()))
		return
	}
	a.folderPrefsChanged()
	a.tell(note{message: locales.Wave2A(message)})
}

func editorConfigReadable(info fs.FileInfo) bool {
	return info != nil && info.Mode().IsRegular() && info.Size() < pagedtext.Threshold
}

// configLoad is computed in the existing local read worker. data is decoded
// UTF-8 with LF line endings. The original bytes stay with localLoad until its
// result is accepted, in case the user disables EditorConfig during the read.
type configLoad struct {
	data     []byte
	encoding *textEncoding
	ending   text.LineEnding
	props    editorconfig.Properties
	err      error
	warning  error
	decoded  bool
}

func readEditorConfig(ctx context.Context, path string, data []byte) *configLoad {
	props, err := editorconfig.Resolve(ctx, path)
	if err != nil {
		return &configLoad{warning: errors.New(locales.FailOpen(".editorconfig", err.Error()))}
	}
	if props == (editorconfig.Properties{}) {
		return nil
	}
	var encoding *textEncoding
	var warning error
	raw := data
	if props.Charset != "" {
		var ok bool
		data, encoding, ok = decodeEditorConfigText(raw, props.Charset)
		if !ok || !utf8.Valid(data) {
			warning = errors.New(locales.Wave2A(locales.EditorConfigCharsetMismatch, props.Charset))
			props.Charset = ""
		}
	}
	if props.Charset == "" {
		var ok bool
		data, encoding, ok = decodeText(raw, systemText())
		if !ok {
			return &configLoad{err: errBinary, warning: warning}
		}
	}
	ending := text.LF
	if bytes.IndexByte(data, '\r') >= 0 {
		// Preserve the on-disk ending until a save applies the policy.
		// Mixed files keep the editor's existing preference for CRLF.
		ending = text.CR
		if bytes.Contains(data, []byte("\r\n")) {
			ending = text.CRLF
		}
		data = bytes.ReplaceAll(data, []byte("\r\n"), []byte("\n"))
		data = bytes.ReplaceAll(data, []byte("\r"), []byte("\n"))
	}
	return &configLoad{data: data, encoding: encoding, ending: ending, props: props, warning: warning, decoded: true}
}

var (
	latin1Text       = &textEncoding{name: "Latin-1", enc: charmap.ISO8859_1}
	utf16LENoBOMText = &textEncoding{name: utf16LEText.name, enc: utf16LEText.enc}
	utf16BENoBOMText = &textEncoding{name: utf16BEText.name, enc: utf16BEText.enc}
)

func editorConfigEncoding(charset string, current *textEncoding) *textEncoding {
	switch charset {
	case "utf-8":
		return nil
	case "utf-8-bom":
		return utf8BOMText
	case "utf-16le":
		if current == utf16LENoBOMText {
			return current
		}
		return utf16LEText
	case "utf-16be":
		if current == utf16BENoBOMText {
			return current
		}
		return utf16BEText
	case "latin1":
		return latin1Text
	}
	return current
}

func decodeEditorConfigText(data []byte, charset string) ([]byte, *textEncoding, bool) {
	enc := editorConfigEncoding(charset, nil)
	// A byte order mark always identifies how the file was written.
	for _, bom := range []*textEncoding{utf8BOMText, utf16LEText, utf16BEText} {
		if bytes.HasPrefix(data, bom.bom) && bom != enc {
			return nil, nil, false
		}
	}
	switch {
	case enc == utf16LEText && !bytes.HasPrefix(data, enc.bom):
		enc = utf16LENoBOMText
	case enc == utf16BEText && !bytes.HasPrefix(data, enc.bom):
		enc = utf16BENoBOMText
	case enc == utf8BOMText && !bytes.HasPrefix(data, enc.bom):
		enc = nil
	}
	if enc == nil || enc.enc == nil {
		if enc != nil {
			data = data[len(enc.bom):]
		}
		return data, enc, utf8.Valid(data) && !controlHeavy(data)
	}
	return decodeAsLossless(data, enc, false)
}

// editorConfigIndent installs only effective indentation. The parser's files
// and save policies are released after the open or save. A manual selection
// of indentation remains in effect for this buffer.
func (d *document) editorConfigIndent(p editorconfig.Properties) {
	current := d.indent
	configured := p.IndentStyle != "" || p.IndentSize != 0 || p.TabWidth != 0
	if !configured && !current.configured {
		return
	}
	if current.configured && !current.manual {
		current = detectIndent(d.buf.Snapshot(), d.path)
	}
	current.configured = configured
	if p.IndentStyle != "" && !current.manual {
		current.tabs = p.IndentStyle == "tab"
	}
	width := p.TabWidth
	if width == 0 && p.IndentSize > 0 {
		width = p.IndentSize
	}
	current.tabStop = uint8(width)
	if !current.manual {
		switch {
		case p.IndentSize > 0:
			current.size = p.IndentSize
		case p.IndentSize == editorconfig.IndentTab || current.tabs:
			current.size = current.tabWidth()
		}
	}
	d.updateIndentStyle(current)
}

func (d *document) updateIndentStyle(style indentStyle) {
	if style == d.indent {
		return
	}
	resized := style.tabStop != d.indent.tabStop
	d.indent = style
	if resized {
		d.measureWidest()
	}
	for _, ed := range d.views {
		ed.deco.levels = nil
		ed.scopes = scopeCache{}
		if resized {
			ed.measured.version = 0
		}
	}
}

func (d *document) formatIndent() (size int, spaces bool) {
	if d.indent.tabs {
		return d.indent.tabWidth(), false
	}
	return max(d.indent.size, 1), true
}

func (a *app) configForSave(d *document) (editorconfig.Properties, error) {
	if d.paged != nil || !a.editorConfigApplies(d.path) || d.buf.Snapshot().ByteLen() >= pagedtext.Threshold {
		return editorconfig.Properties{}, nil
	}
	return editorconfig.Resolve(context.Background(), d.path)
}

func (a *app) applySaveConfig(d *document, p editorconfig.Properties) (text.LineEnding, *textEncoding) {
	ed := a.docEditor(d)
	switch p.TrimTrailingWhitespace {
	case editorconfig.Default:
		a.trimOnSave(d, d.waiters)
	case editorconfig.On:
		edits := whitespaceEdits(d.buf.Snapshot().String(), false, true, nil)
		applyConfigEdits(d, ed, edits)
	}
	if p.InsertFinalNewline != editorconfig.Default {
		snap := d.buf.Snapshot()
		n := snap.Len()
		if n > 0 {
			start := snap.Slice(n-1, n)
			switch {
			case p.InsertFinalNewline == editorconfig.On && start != "\n":
				applyConfigEdits(d, ed, []textEdit{{n, n, "\n"}})
			case p.InsertFinalNewline == editorconfig.Off && start == "\n":
				last := strings.TrimRight(snap.String(), "\n")
				applyConfigEdits(d, ed, []textEdit{{utf8.RuneCountInString(last), n, ""}})
			}
		}
	}
	encoding := editorConfigEncoding(p.Charset, d.encoding)
	ending := d.ending
	switch p.EndOfLine {
	case "lf":
		ending = text.LF
	case "crlf":
		ending = text.CRLF
	case "cr":
		ending = text.CR
	}
	return ending, encoding
}

func (a *app) reloadEditorConfig(d *document, info fs.FileInfo, data []byte) bool {
	if !a.editorConfigApplies(d.path) || !editorConfigReadable(info) {
		return false
	}
	loaded := readEditorConfig(context.Background(), d.path, data)
	if loaded == nil {
		d.editorConfigIndent(editorconfig.Properties{})
		return false
	}
	if loaded.warning != nil {
		a.tell(note{message: loaded.warning.Error()})
	}
	if !loaded.decoded {
		return loaded.err != nil
	}
	long := longLineOf(loaded.data)
	if long > 0 && !isJSONLPath(d.path) {
		return true
	}
	d.longLine = long
	d.takeText(loaded.data, loaded.encoding)
	d.ending, d.diskEnding = loaded.ending, loaded.ending
	d.editorConfigIndent(loaded.props)
	d.stamp = stampOf(info)
	return true
}

func applyConfigEdits(d *document, ed *editor, edits []textEdit) {
	if len(edits) == 0 {
		return
	}
	sortEdits(edits)
	if ed != nil {
		move := movedByEdits(edits)
		ed.edit([2]int{move(ed.sel[0]), move(ed.sel[1])}, edits...)
		return
	}
	for _, edit := range edits {
		d.buf.Replace(edit.start, edit.end, edit.text)
	}
}

func lineEndingLabel(ending text.LineEnding) string {
	switch ending {
	case text.CRLF:
		return "CRLF"
	case text.CR:
		return "CR"
	}
	return "LF"
}

func endingSeparator(ending text.LineEnding) string {
	switch ending {
	case text.CRLF:
		return "\r\n"
	case text.CR:
		return "\r"
	}
	return "\n"
}
