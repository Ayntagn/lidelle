package editorconfig

import (
	"regexp"
	"strconv"
	"strings"
	"unicode/utf8"
)

func matches(pattern, rel string) bool {
	if pattern == "" || utf8.RuneCountInString(pattern) > 1024 {
		return false
	}
	// A leading slash anchors even a basename glob to this directory.
	body, rooted := strings.CutPrefix(pattern, "/")
	g := globBuilder{relative: rooted}
	g.write(body)
	if g.Len() > 64<<10 {
		return false
	}
	prefix := "(?s:^"
	if !g.relative {
		// Begin at any path component. A glob like a**z.c can still
		// match multiple components despite containing no slash itself.
		prefix += "(?:.*/)?"
	}
	expr, err := regexp.Compile(prefix + g.String() + "$)")
	return err == nil && expr.MatchString(rel)
}

type globBuilder struct {
	strings.Builder
	relative bool
}

func (g *globBuilder) literal(s string) {
	g.WriteString(regexp.QuoteMeta(s))
	g.relative = g.relative || strings.Contains(s, "/")
}

func (g *globBuilder) write(pattern string) {
	for i := 0; i < len(pattern); {
		switch pattern[i] {
		case '\\':
			if i+1 < len(pattern) {
				_, n := utf8.DecodeRuneInString(pattern[i+1:])
				g.literal(pattern[i+1 : i+1+n])
				i += n + 1
				continue
			}
		case '*':
			if strings.HasPrefix(pattern[i:], "**") {
				if strings.HasPrefix(pattern[i:], "**/") && (i == 0 || pattern[i-1] == '/') {
					g.WriteString("(?:.*/)?")
					g.relative = true
					i += 3
				} else {
					g.WriteString(".*")
					i += 2
				}
			} else {
				g.WriteString("[^/]*")
				i++
			}
			continue
		case '?':
			g.WriteString("[^/]")
			i++
			continue
		case '[':
			if class, n := globClass(pattern[i:]); n > 0 {
				g.WriteString(class)
				i += n
				continue
			}
		case '{':
			if parts, n := globBrace(pattern[i:]); n > 0 {
				switch {
				case len(parts) > 1:
					g.WriteString("(?:")
					for j, part := range parts {
						if j > 0 {
							g.WriteByte('|')
						}
						g.write(part)
					}
					g.WriteByte(')')
				case len(parts) == 1:
					if expr, ok := globRange(parts[0]); ok {
						g.WriteString(expr)
					} else {
						g.literal(pattern[i : i+n])
					}
				}
				i += n
				continue
			}
		}
		_, n := utf8.DecodeRuneInString(pattern[i:])
		g.literal(pattern[i : i+n])
		i += n
	}
}

func globClass(s string) (string, int) {
	var expr strings.Builder
	i := 1
	expr.WriteByte('[')
	if i < len(s) && s[i] == '!' {
		expr.WriteString("^/")
		i++
	}
	start := i
	for i < len(s) {
		switch s[i] {
		case '/':
			return "", 0 // a path separator makes the brackets literal
		case ']':
			if i == start {
				expr.WriteString(`\]`)
				i++
				continue
			}
			expr.WriteByte(']')
			return expr.String(), i + 1
		case '\\':
			i++
			if i == len(s) {
				return "", 0
			}
			if s[i] == '-' {
				expr.WriteByte('\\')
			}
		}
		_, n := utf8.DecodeRuneInString(s[i:])
		expr.WriteString(regexp.QuoteMeta(s[i : i+n]))
		i += n
	}
	return "", 0
}

func globBrace(s string) ([]string, int) {
	var parts []string
	depth, start := 0, 1
	for i := 1; i < len(s); i++ {
		switch s[i] {
		case '\\':
			i++
		case '[':
			if _, n := globClass(s[i:]); n > 0 {
				i += n - 1
			}
		case '{':
			depth++
		case '}':
			if depth == 0 {
				return append(parts, s[start:i]), i + 1
			}
			depth--
		case ',':
			if depth == 0 {
				parts = append(parts, s[start:i])
				start = i + 1
			}
		}
	}
	return nil, 0
}

func globRange(body string) (string, bool) {
	left, right, ok := strings.Cut(body, "..")
	if !ok {
		return "", false
	}
	lo, loErr := strconv.ParseInt(left, 10, 64)
	hi, hiErr := strconv.ParseInt(right, 10, 64)
	if loErr != nil || hiErr != nil || lo >= hi {
		return "", false
	}
	if lo >= 0 {
		return unsignedRange(uint64(lo), uint64(hi)), true
	}
	if hi < 0 {
		return "-" + unsignedRange(magnitude(hi), magnitude(lo)), true
	}
	return "(?:-" + unsignedRange(1, magnitude(lo)) + "|" + unsignedRange(0, uint64(hi)) + ")", true
}

func magnitude(n int64) uint64 { return uint64(-(n + 1)) + 1 }

// unsignedRange partitions by digit count so integers are matched without
// enumerating the interval or accepting leading zeroes.
func unsignedRange(lo, hi uint64) string {
	lower, upper := strconv.FormatUint(lo, 10), strconv.FormatUint(hi, 10)
	if len(lower) == len(upper) {
		return digitSpan(lower, upper)
	}
	parts := []string{digitSpan(lower, strings.Repeat("9", len(lower)))}
	for n := len(lower) + 1; n < len(upper); n++ {
		parts = append(parts, "[1-9]"+anyDigits(n-1))
	}
	parts = append(parts, digitSpan("1"+strings.Repeat("0", len(upper)-1), upper))
	return "(?:" + strings.Join(parts, "|") + ")"
}

func digitSpan(lo, hi string) string {
	if lo == hi {
		return lo
	}
	if lo[0] == hi[0] {
		return lo[:1] + digitSpan(lo[1:], hi[1:])
	}
	n := len(lo) - 1
	if lo == strings.Repeat("0", n+1) && hi == strings.Repeat("9", n+1) {
		return anyDigits(n + 1)
	}
	first := lo[:1] + digitSpan(lo[1:], strings.Repeat("9", n))
	last := hi[:1] + digitSpan(strings.Repeat("0", n), hi[1:])
	if lo[0]+1 == hi[0] {
		return "(?:" + first + "|" + last + ")"
	}
	mid := byteRange(lo[0]+1, hi[0]-1) + anyDigits(n)
	return "(?:" + first + "|" + mid + "|" + last + ")"
}

func byteRange(lo, hi byte) string {
	if lo == hi {
		return string(lo)
	}
	return string([]byte{'[', lo, '-', hi, ']'})
}

func anyDigits(n int) string {
	if n == 0 {
		return ""
	}
	if n == 1 {
		return "[0-9]"
	}
	return "[0-9]{" + strconv.Itoa(n) + "}"
}
