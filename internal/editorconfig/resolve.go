package editorconfig

import (
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"path/filepath"
	"unicode/utf8"

	"lidelle/internal/fileio"
)

const (
	maxConfigBytes = 64 << 10
	maxAncestors   = 128
)

// Resolve merges .editorconfig sections that match a local file. path may
// designate a file that has yet to be created. Results are never cached.
func Resolve(ctx context.Context, path string) (Properties, error) {
	return resolve(ctx, path, readConfig)
}

func resolve(ctx context.Context, path string, read func(string) (string, error)) (Properties, error) {
	file, err := filepath.Abs(path)
	if err != nil {
		return Properties{}, err
	}
	var merged pairs
	dir := filepath.Dir(file)
	rel := filepath.Base(file)
	for depth := 0; depth < maxAncestors; depth++ {
		if err := ctx.Err(); err != nil {
			return Properties{}, err
		}
		configPath := filepath.Join(dir, ".editorconfig")
		data, err := read(configPath)
		switch {
		case err == nil:
			values, root := parse(data, filepath.ToSlash(rel))
			for prop, value := range values {
				// Search nearest first. An explicit unset shadows values
				// from all more distant files just like any other value.
				if merged[prop] == "" {
					merged[prop] = value
				}
			}
			if root {
				return merged.properties(), nil
			}
		case !errors.Is(err, fs.ErrNotExist):
			return Properties{}, fmt.Errorf("%s: %w", configPath, err)
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			return merged.properties(), nil
		}
		rel = filepath.Join(filepath.Base(dir), rel)
		dir = parent
	}
	return Properties{}, fmt.Errorf("EditorConfig: path exceeds %d parent directories", maxAncestors)
}

func readConfig(path string) (string, error) {
	f, info, err := fileio.Open(path)
	if err != nil {
		return "", err
	}
	defer f.Close()
	if info.Size() > maxConfigBytes {
		return "", fileio.ErrTooLarge
	}
	data, err := io.ReadAll(io.LimitReader(f, maxConfigBytes+1))
	if err != nil {
		return "", err
	}
	if len(data) > maxConfigBytes {
		return "", fileio.ErrTooLarge
	}
	if !utf8.Valid(data) {
		return "", errors.New("expected UTF-8 text")
	}
	if err := fileio.CheckVersion(path, f, info); err != nil {
		return "", err
	}
	return string(data), nil
}
