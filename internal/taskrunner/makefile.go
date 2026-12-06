package taskrunner

import (
	"context"
	"slices"
	"strings"
)

const maxMakeLines = 10_000

// makeTargets reads literal rule names from the main Makefile. It leaves
// includes, expansions, and recipes to Make itself.
func makeTargets(ctx context.Context, input string) []string {
	var targets []string
	seen := make(map[string]bool)
	var logical strings.Builder
	var continued, recipe bool
	defineDepth, lines := 0, 0
	prefix := byte('\t')
	for raw := range strings.SplitSeq(input, "\n") {
		if lines >= maxMakeLines || ctx.Err() != nil {
			break
		}
		lines++
		raw = strings.TrimSuffix(raw, "\r")
		if !continued {
			recipe = defineDepth == 0 && len(raw) > 0 && raw[0] == prefix
		}
		// An escaped backslash at the end of the line is literal.
		continued = (len(raw)-len(strings.TrimRight(raw, "\\")))%2 != 0
		if recipe {
			continue
		}
		if continued {
			logical.WriteString(raw[:len(raw)-1])
			logical.WriteByte(' ')
			continue
		}
		line := raw
		if logical.Len() != 0 {
			logical.WriteString(raw)
			line = logical.String()
			logical.Reset()
		}
		line, _, _ = strings.Cut(line, "#")
		line = strings.TrimSpace(line)
		words := strings.Fields(line)
		for len(words) > 0 && (words[0] == "override" || words[0] == "export" || words[0] == "private") {
			words = words[1:]
		}
		if len(words) == 0 {
			continue
		}
		switch words[0] {
		case "define":
			defineDepth++
		case "endef":
			defineDepth = max(defineDepth-1, 0)
		case "include", "-include", "sinclude":
			continue
		default:
			if defineDepth > 0 {
				continue
			}
			if key, value, ok := strings.Cut(line, "="); ok && strings.TrimRight(key, " \t:+?!") == ".RECIPEPREFIX" {
				prefix = '\t'
				if value = strings.TrimSpace(value); value != "" {
					prefix = value[0]
				}
				continue
			}
			head, tail, ok := strings.Cut(line, ":")
			prereqs, _, _ := strings.Cut(strings.TrimPrefix(tail, ":"), ";")
			if !ok || strings.ContainsAny(head, "$=%") || strings.ContainsAny(prereqs, ":=") {
				continue
			}
			names := strings.Fields(strings.TrimSuffix(strings.TrimSpace(head), "&"))
			if slices.ContainsFunc(names, func(name string) bool { return !literalMakeTarget(name) }) {
				continue
			}
			for _, name := range names {
				if seen[name] {
					continue
				}
				seen[name] = true
				targets = append(targets, name)
				if len(targets) == maxTasksPerManifest {
					return targets
				}
			}
		}
	}
	return targets
}

func literalMakeTarget(name string) bool {
	if len(name) > maxTaskNameBytes || name[0] == '-' || name[0] == '.' && !strings.HasPrefix(name, "./") {
		return false
	}
	for _, r := range name {
		if !(r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || r >= '0' && r <= '9' ||
			strings.ContainsRune("_./+@-", r)) {
			return false
		}
	}
	return true
}
