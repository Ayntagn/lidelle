package text

import (
	"bytes"
	"strings"
)

type LineEnding uint8

const (
	LF LineEnding = iota
	CRLF
	CR
	Mixed
)

// TextMeta records the BOM and original line endings. For mixed files, newline
// ordinals retain their original endings and new ordinals use the dominant ending.
type TextMeta struct {
	LineEnding LineEnding
	BOM        bool
	endings    []LineEnding
	dominant   LineEnding
}

const utf8BOM = "\xef\xbb\xbf"

func NormalizeLineEndings(raw []byte) (string, TextMeta) {
	raw, meta := trimBOM(raw)
	if bytes.IndexByte(raw, '\r') < 0 {
		return string(raw), meta
	}
	var normalized strings.Builder
	normalized.Grow(len(raw))
	meta = scanEndings(raw, meta, &normalized)
	return normalized.String(), meta
}

// InspectLineEndings reads serialization metadata without constructing LF text.
func InspectLineEndings(raw []byte) TextMeta {
	raw, meta := trimBOM(raw)
	if bytes.IndexByte(raw, '\r') < 0 {
		return meta
	}
	return scanEndings(raw, meta, nil)
}

func trimBOM(raw []byte) ([]byte, TextMeta) {
	if content, ok := bytes.CutPrefix(raw, []byte(utf8BOM)); ok {
		return content, TextMeta{BOM: true}
	}
	return raw, TextMeta{}
}

func scanEndings(raw []byte, meta TextMeta, normalized *strings.Builder) TextMeta {
	var counts [3]int
	var first LineEnding
	total, pending := 0, 0
	for i := 0; i < len(raw); i++ {
		c := raw[i]
		if c != '\r' && c != '\n' {
			continue
		}
		if normalized != nil {
			normalized.Write(raw[pending:i])
			normalized.WriteByte('\n')
		}
		ending := LF
		if c == '\r' {
			ending = CR
			if i+1 < len(raw) && raw[i+1] == '\n' {
				ending = CRLF
				i++
			}
		}
		pending = i + 1
		if total == 0 {
			first = ending
		}
		if ending != first && meta.endings == nil {
			meta.endings = make([]LineEnding, total, total+1)
			for j := range meta.endings {
				meta.endings[j] = first
			}
		}
		if meta.endings != nil {
			meta.endings = append(meta.endings, ending)
		}
		counts[ending]++
		total++
	}
	if normalized != nil {
		normalized.Write(raw[pending:])
	}
	meta.dominant = first
	for ending, count := range counts {
		if count > counts[meta.dominant] {
			meta.dominant = LineEnding(ending)
		}
	}
	meta.LineEnding = meta.dominant
	if meta.endings != nil {
		meta.LineEnding = Mixed
	}
	return meta
}

func RestoreLineEndings(lfText string, meta TextMeta) []byte {
	if !meta.BOM && meta.LineEnding == LF {
		return []byte(lfText)
	}
	out := make([]byte, 0, len(lfText))
	if meta.BOM {
		out = append(out, utf8BOM...)
	}
	for line := 0; ; line++ {
		end := strings.IndexByte(lfText, '\n')
		if end < 0 {
			return append(out, lfText...)
		}
		out = append(out, lfText[:end]...)
		ending := meta.LineEnding
		if ending == Mixed {
			ending = meta.dominant
			if line < len(meta.endings) {
				ending = meta.endings[line]
			}
		}
		switch ending {
		case CRLF:
			out = append(out, '\r', '\n')
		case CR:
			out = append(out, '\r')
		default:
			out = append(out, '\n')
		}
		lfText = lfText[end+1:]
	}
}
