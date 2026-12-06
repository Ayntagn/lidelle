package taskrunner

import (
	"fmt"
	"slices"
	"strings"
	"testing"
)

func TestMakeTargets(t *testing.T) {
	makefile := "include other.mk\n" +
		"VAR ::= value\nVAR:::= another\n" +
		"define BODY\ninside: no\nendef\n" +
		"build check &: deps\n\t@echo ignored \\\ncontinued: only-recipe\n" +
		"check:: prereq\n" +
		"-option: no\n$(DYNAMIC): no\n%.o: %.c\n.c.o: no\n.PHONY: build\n" +
		"static: %.o: %.c\nset: private FLAGS := no\n" +
		"with \\\n continuation: foo ; echo ignored: value=a\n" +
		".RECIPEPREFIX := >\n>only-recipe: no\nnested/file.js: deps\n"
	got := makeTargets(t.Context(), makefile)
	want := []string{"build", "check", "with", "continuation", "nested/file.js"}
	if !slices.Equal(got, want) {
		t.Fatalf("targets = %q, want %q", got, want)
	}
}

func TestMakeTargetLimits(t *testing.T) {
	var file strings.Builder
	for i := range maxTasksPerManifest + 1 {
		fmt.Fprintf(&file, "target%d:\n", i)
	}
	if got := makeTargets(t.Context(), file.String()); len(got) != maxTasksPerManifest {
		t.Fatalf("read %d targets", len(got))
	}
	if got := makeTargets(t.Context(), strings.Repeat("# comment\n", maxMakeLines)+"too-late:\n"); len(got) != 0 {
		t.Fatalf("read targets after the line limit: %q", got)
	}
}
