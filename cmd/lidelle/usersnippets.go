package main

import (
	"errors"
	"fmt"
	"io"
	"io/fs"
	"path/filepath"
	"sort"
	"strings"

	"lidelle/internal/fileio"
	"lidelle/internal/remote"
	"lidelle/locales"
)

type snippetSource uint8

const (
	snippetPlugin snippetSource = iota
	snippetWorkspace
	snippetUser

	maxSnippetFile  = 256 << 10
	maxFileSnippets = 128
)

func (source snippetSource) label(text locales.Wave2BMessages) string {
	switch source {
	case snippetWorkspace:
		return text.SnippetWorkspace
	case snippetUser:
		return text.SnippetUser
	default:
		return text.SnippetPlugin
	}
}

func snippetReadFailure(source, name string, err error) string {
	return fmt.Sprintf(wave2bText().SnippetReadFailed, source, name, firstLine(err.Error()))
}

// localSnippets reads the language file, then the shared file, for each
// source. The picker owns the result until it closes.
func localSnippets(root, userDir, lang string, failed func(snippetSource, string, error)) []snippet {
	files := []string{"global.jsonc"}
	if name := lang + ".jsonc"; lang != "" && !strings.EqualFold(lang, "global") &&
		!strings.ContainsAny(lang, "/\\:\x00") && filepath.IsLocal(name) {
		files = append([]string{name}, files...)
	}
	var list []snippet
	read := func(scope snippetSource, dir string) {
		for _, name := range files {
			items, err := readSnippetFile(filepath.Join(dir, name))
			if err != nil {
				if !errors.Is(err, fs.ErrNotExist) {
					failed(scope, name, err)
				}
				continue
			}
			for i := range items {
				items[i].source = scope
			}
			list = append(list, items...)
		}
	}
	if root != "" && !remote.Is(root) {
		read(snippetWorkspace, filepath.Join(root, ".lidelle", "snippets"))
	}
	if userDir != "" {
		read(snippetUser, filepath.Join(userDir, "snippets"))
	}
	return list
}

func readSnippetFile(path string) ([]snippet, error) {
	f, before, err := fileio.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	if before.Size() > maxSnippetFile {
		return nil, fileio.ErrTooLarge
	}
	data, err := io.ReadAll(io.LimitReader(f, maxSnippetFile+1))
	if err != nil {
		return nil, err
	}
	if len(data) > maxSnippetFile {
		return nil, fileio.ErrTooLarge
	}
	if err := fileio.CheckVersion(path, f, before); err != nil {
		return nil, err
	}
	items, err := parseSnippets(data, maxFileSnippets)
	if err != nil {
		return nil, err
	}
	sort.SliceStable(items, func(i, j int) bool { return items[i].prefix < items[j].prefix })
	return items, nil
}
