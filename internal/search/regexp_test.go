package search

import (
	"regexp"
	"testing"
)

func TestRequiredLiteral(t *testing.T) {
	for _, tt := range []struct {
		pattern, match, other string
		mightMatchOther       bool
	}{
		{`(?i)register[f]unc\b`, "RegiſterFUNc", "register-files", false},
		{`(?i)[a-z]+[0-9]+[a-z]+ key\b`, "x42y KEY", "x42y id", false},
		{`(?m)^pre(?:existing){1,2}$`, "preexisting", "prefix", false},
		{`a+(optional)?`, "aa", "no", true},
		{`first|second`, "first", "other", true},
		{`(?:alpha)*`, "", "other", true},
		{`(?i)élan`, "Élan", "other", true},
	} {
		t.Run(tt.pattern, func(t *testing.T) {
			re := regexp.MustCompile(tt.pattern)
			if !re.MatchString(tt.match) {
				t.Fatalf("bad fixture %q", tt.match)
			}
			literal := RequiredLiteral(re)
			if !literal.MayMatch([]byte(tt.match)) {
				t.Fatalf("excluded a regex match in %q", tt.match)
			}
			if got := literal.MayMatch([]byte(tt.other)); got != tt.mightMatchOther {
				t.Fatalf("MayMatch(%q) = %v, want %v", tt.other, got, tt.mightMatchOther)
			}
		})
	}
}
