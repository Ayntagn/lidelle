package locales

import (
	"regexp"
	"slices"
	"strings"
	"testing"
)

func TestWave2ALocaleParity(t *testing.T) {
	formatArg := regexp.MustCompile(`%[ds]`)
	for key := Wave2AMessage(0); key < wave2aMessageCount; key++ {
		params := formatArg.FindAllString(wave2aMessages[key][0], -1)
		var args []any
		for _, param := range params {
			if param == "%d" {
				args = append(args, 42)
			} else {
				args = append(args, "argument")
			}
		}
		for column, lang := range []string{"en", "zh-Hans", "ja"} {
			raw := wave2aMessages[key][column]
			if strings.TrimSpace(raw) == "" || In(lang).Wave2A(key) != raw {
				t.Errorf("%s message %d missing or resolved to the wrong locale", lang, key)
			}
			if got := formatArg.FindAllString(raw, -1); !slices.Equal(got, params) ||
				strings.Contains(formatArg.ReplaceAllString(raw, ""), "%") {
				t.Errorf("%s message %d has arguments %v, want %v", lang, key, got, params)
			}
			if got := In(lang).Wave2A(key, args...); strings.Contains(got, "%!") {
				t.Errorf("%s message %d did not format: %q", lang, key, got)
			}
			for _, legacy := range []string{"mayoi", "マヨイ", "まよい"} {
				if strings.Contains(strings.ToLower(raw), legacy) {
					t.Errorf("%s message %d contains old branding", lang, key)
				}
			}
		}
	}
}
