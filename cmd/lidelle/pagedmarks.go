package main

import (
	"context"
	"strings"

	"lidelle/internal/gitmarks"
)

func (a *app) refreshPagedMarks(d *editor) {
	p := d.paged
	if p == nil || p.Size() > gitmarks.MaxBytes {
		return
	}
	version := p.Version()
	d.git.RefreshText(d.path, version, func(ctx context.Context) (string, bool) {
		data, revision, err := p.Materialize(ctx, gitmarks.MaxBytes)
		if err != nil || revision != version {
			return "", false
		}
		return strings.ReplaceAll(string(data), "\r\n", "\n"), true
	}, a.post)
}
