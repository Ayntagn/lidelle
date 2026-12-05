package locales

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestSettingsWindowTitle(t *testing.T) {
	for _, tt := range []struct {
		locale string
		want   string
	}{
		{"en", "Lidelle Settings"},
		{"zh-Hans", "Lidelle 设置"},
		{"ja", "Lidelle の設定"},
	} {
		if got := In(tt.locale).PrefsTitle(); got != tt.want {
			t.Errorf("%s settings window title = %q, want %q", tt.locale, got, tt.want)
		}
	}
}

func TestCatalogKeyParity(t *testing.T) {
	read := func(lang string) map[string]json.RawMessage {
		t.Helper()
		data, err := files.ReadFile(lang + ".json")
		if err != nil {
			t.Fatal(err)
		}
		var catalog map[string]json.RawMessage
		if err := json.Unmarshal(data, &catalog); err != nil {
			t.Fatal(err)
		}
		return catalog
	}
	en := read("en")
	for _, lang := range []string{"zh-Hans", "ja"} {
		other := read(lang)
		for key := range en {
			if strings.HasPrefix(key, "@") {
				continue
			}
			if value := string(other[key]); value == "" || value == `""` {
				t.Errorf("%s missing message %s", lang, key)
			}
		}
		for key := range other {
			if _, ok := en[key]; !ok && !strings.HasPrefix(key, "@") {
				t.Errorf("%s extra message %s", lang, key)
			}
		}
	}
}
