package locales

import (
	"reflect"
	"regexp"
	"slices"
	"strings"
	"testing"
)

func TestWave2BMessages(t *testing.T) {
	formats := regexp.MustCompile(`%[sd]`)
	en := reflect.ValueOf(In("en").Wave2B())
	for _, lang := range []string{"en", "zh-Hans", "ja"} {
		msgs := reflect.ValueOf(In(lang).Wave2B())
		for i := range msgs.NumField() {
			msg := msgs.Field(i).String()
			if strings.TrimSpace(msg) == "" || !slices.Equal(formats.FindAllString(msg, -1), formats.FindAllString(en.Field(i).String(), -1)) {
				t.Errorf("%s %s has missing copy or different arguments: %q", lang, msgs.Type().Field(i).Name, msg)
			}
			for _, old := range []string{"mayoi", "まよい", "迷い"} {
				if strings.Contains(strings.ToLower(msg), old) {
					t.Errorf("%s %s contains an old name: %q", lang, msgs.Type().Field(i).Name, msg)
				}
			}
		}
	}
	for tag, want := range map[string]string{"en-US": "en", "fr": "en", "zh-CN": "zh-Hans", "ja-JP": "ja"} {
		if got := In(tag).Wave2B(); got != In(want).Wave2B() {
			t.Errorf("%s did not use %s", tag, want)
		}
	}
}
