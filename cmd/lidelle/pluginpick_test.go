package main

import (
	"testing"

	"lidelle/internal/workspace"
)

func TestPluginPickerReentrantCallback(t *testing.T) {
	for _, tc := range []struct {
		name    string
		replace bool
		choice  int
	}{
		{name: "close", choice: 0},
		{name: "replace", replace: true, choice: -1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			a := &app{focus: paneTerminal}
			oldCalls, replacedCalls, nextCalls := 0, 0, 0
			a.openPluginPicker([]pickItem{{Label: "Old"}}, "Old", func(i int) {
				oldCalls++
				if i != tc.choice {
					t.Errorf("old picker chose %d, want %d", i, tc.choice)
				}
				if pk := &a.pluginPick; pk.placeholder == "Old" || pk.results != nil {
					t.Fatal("old picker state is still present in its callback")
				}
				a.openPluginPicker([]pickItem{{Label: "Next"}}, "Next", func(i int) {
					nextCalls++
					if i != 0 {
						t.Errorf("next picker chose %d, want 0", i)
					}
				})
			})
			a.pluginPick.results = []workspace.Match{{Index: 0}}
			if tc.replace {
				a.openPluginPicker([]pickItem{{Label: "Replacement"}}, "Replacement", func(i int) {
					replacedCalls++
					if i != -1 {
						t.Errorf("superseded picker chose %d, want -1", i)
					}
				})
			} else {
				a.closePluginPicker(0)
			}
			pk := &a.pluginPick
			if !pk.open || pk.placeholder != "Next" || len(pk.items) != 1 || pk.items[0].Label != "Next" ||
				len(pk.labels) != 1 || pk.labels[0] != "Next" || pk.results != nil {
				t.Fatal("the picker opened in the callback was lost")
			}
			a.closePluginPicker(0)
			if pk.open || pk.items != nil || pk.labels != nil || pk.results != nil || pk.done != nil {
				t.Fatal("closing the next picker retained its state")
			}
			if oldCalls != 1 || nextCalls != 1 || (replacedCalls == 1) != tc.replace {
				t.Errorf("callback counts: old %d, replacement %d, next %d", oldCalls, replacedCalls, nextCalls)
			}
		})
	}
}
