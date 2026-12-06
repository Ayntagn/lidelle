package editorconfig

import (
	"context"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"lidelle/internal/fileio"
)

func TestResolveHierarchy(t *testing.T) {
	root := t.TempDir()
	project := filepath.Join(root, "project")
	nested := filepath.Join(project, "dir", "nested")
	readPaths := []string{}
	files := map[string]string{
		filepath.Join(root, ".editorconfig"): "[*]\ncharset = latin1\n",
		filepath.Join(project, ".editorconfig"): "\ufeff  ROOT = true\r\nindent_size = 32\r\n" +
			"[*]\r\n indent_style = TAB\r\nindent_size = 4\r\ntab_width = 3\r\ncharset = UTF-16LE\r\n" +
			"end_of_line = CRLF\r\ntrim_trailing_whitespace = true\r\ninsert_final_newline = false\r\n" +
			"[dir/**/code.{ts,go}]\r\nend_of_line = CR\r\n",
		filepath.Join(project, "dir", ".editorconfig"): "[code.go]\nTAB_WIDTH = unset\n" +
			"trim_trailing_whitespace = FALSE\ninsert_final_newline = true\n" +
			"[*]\ncharset = broken\nindent_size = -4\nindent_size = 6 # not a comment\nroot = true\n",
	}
	read := func(path string) (string, error) {
		readPaths = append(readPaths, path)
		if text, found := files[path]; found {
			return text, nil
		}
		return "", fs.ErrNotExist
	}
	got, err := resolve(context.Background(), filepath.Join(nested, "code.go"), read)
	want := Properties{IndentStyle: "tab", IndentSize: 4, EndOfLine: "cr", Charset: "utf-16le",
		TrimTrailingWhitespace: Off, InsertFinalNewline: On}
	if err != nil || got != want {
		t.Fatalf("resolve = %+v, %v; want %+v", got, err, want)
	}
	wantPaths := []string{filepath.Join(nested, ".editorconfig"), filepath.Join(project, "dir", ".editorconfig"), filepath.Join(project, ".editorconfig")}
	if !reflect.DeepEqual(readPaths, wantPaths) {
		t.Fatalf("read paths = %v; want %v", readPaths, wantPaths)
	}
	readPaths = nil
	got, err = resolve(context.Background(), filepath.Join(nested, "x.txt"), read)
	if err != nil || got.TabWidth != 3 || got.EndOfLine != "crlf" || got.TrimTrailingWhitespace != On || got.InsertFinalNewline != Off {
		t.Fatalf("nonmatching sections gave %+v, %v", got, err)
	}
}

func TestResolveUntouchedAncestor(t *testing.T) {
	root := t.TempDir()
	config := filepath.Join(root, ".editorconfig")
	if err := os.WriteFile(config, []byte("root=true\n[*]\nindent_style=tab\nindent_size=tab"), 0o600); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(root, "nested", "new.txt")
	got, err := Resolve(context.Background(), path)
	if err != nil || got != (Properties{IndentStyle: "tab", IndentSize: IndentTab}) {
		t.Fatalf("resolve new file = %+v, %v", got, err)
	}
	if err := os.WriteFile(config, []byte(strings.Repeat("#", maxConfigBytes+1)), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := Resolve(context.Background(), path); !errors.Is(err, fileio.ErrTooLarge) {
		t.Fatalf("large config = %v", err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	_, err = resolve(ctx, path, func(string) (string, error) {
		t.Fatal("cancelled resolution tried to read")
		return "", nil
	})
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("cancelled resolution = %v", err)
	}
}

func TestEditorConfigGlobs(t *testing.T) {
	for _, tc := range []struct {
		pattern, path string
		want          bool
	}{
		{"*.go", "nested/x.go", true},
		{"/x.go", "nested/x.go", false},
		{"/x.go", "x.go", true},
		{"src/*.go", "src/inner/x.go", false},
		{"src/**/x.go", "src/x.go", true},
		{"src/**/x.go", "src/inner/sub/x.go", true},
		{"src/**", "lib/src/x.go", false},
		{"a**z.go", "dir/a/nested/z.go", true},
		{"a**z.go", "dir/ba/nested/z.go", false},
		{"?.go", "notes/😃.go", true},
		{"?.go", "ab.go", false},
		{`literal\[a\]\?.txt`, "dir/literal[a]?.txt", true},
		{"x[!ab].go", "xz.go", true},
		{"x[!ab].go", "xb.go", false},
		{"x[d-g].go", "xe.go", true},
		{"x[d-g].go", "xh.go", false},
		{"[]a].go", "].go", true},
		{"[!]a].go", "].go", false},
		{"[!]a].go", "b.go", true},
		{"ab[e/]cd.go", "ab[e/]cd.go", true},
		{"ab[e/]cd.go", "abecd.go", false},
		{"{*.{ts,tsx},a\u0020b}.go", "nested/x.tsx.go", true},
		{"{foo}.go", "foo.go", false},
		{`{a\,b,c}.go`, "a,b.go", true},
		{"x{3..120}.go", "x60.go", true},
		{"x{3..120}.go", "x060.go", false},
		{"x{-12..-3}.go", "x-5.go", true},
		{"x{-12..-3}.go", "x-1.go", false},
		{"x{-2..120}.go", "x120.go", true},
		{"x{-2..120}.go", "x-2.go", true},
		{"x{-2..120}.go", "x-3.go", false},
		{"x{-9223372036854775808..9223372036854775807}.go", "x9223372036854775807.go", true},
		{"x{-9223372036854775808..9223372036854775807}.go", "x9223372036854775808.go", false},
		{"x*{3..120}.go", "x2718.go", true},
		{"dir/", "dir/file", false},
	} {
		if got := matches(tc.pattern, tc.path); got != tc.want {
			t.Errorf("matches(%q, %q) = %t; want %t", tc.pattern, tc.path, got, tc.want)
		}
	}
}
