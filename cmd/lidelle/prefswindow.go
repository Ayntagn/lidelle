package main

import (
	"encoding/json"
	"fmt"
	"math"
	"slices"
	"strings"
	"time"

	"github.com/egoist/mygo"
	"github.com/egoist/mygo/i18n"
	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"lidelle/internal/settings"
	"lidelle/locales"
)

var iconPalette = lucide(`<path d="M12 22a1 1 0 0 1 0-20 10 9 0 0 1 10 9 5 5 0 0 1-5 5h-2.25a1.75 1.75 0 0 0-1.4 2.8l.3.4a1.75 1.75 0 0 1-1.4 2.8z"/><circle cx="13.5" cy="6.5" r=".5" fill="currentColor"/><circle cx="17.5" cy="10.5" r=".5" fill="currentColor"/><circle cx="6.5" cy="12.5" r=".5" fill="currentColor"/><circle cx="8.5" cy="7.5" r=".5" fill="currentColor"/>`)

// prefsShortcuts is the section of the settings window of the keyboard
// shortcuts, after the categories of the preferences.
const prefsShortcuts = "shortcuts"

// prefsIcons are the icons of the sections of the settings window.
var prefsIcons = map[string]*ui.SVG{
	settings.CatAppearance: iconPalette(), settings.CatFonts: iconType(), settings.CatEditor: iconFileCode(),
	settings.CatMarkdown: iconFileText(), settings.CatTerminal: iconTerminal(), settings.CatDiff: iconDiff(),
	settings.CatGit: iconBranch(), settings.CatVim: iconCommand(), settings.CatPlugins: iconPlug(), settings.CatGeneral: iconSettings(),
	prefsShortcuts: iconKeyboard(),
}

// prefsWindow is the settings window, of which the app has one: the
// preferences by their categories, the folders' own, and the keyboard
// shortcuts.
type prefsWindow struct {
	m        *lidelle
	win      *mygo.Window
	pal      *palette
	fade     paletteFade
	revision *ui.Signal[uint64]
	// section is the category shown, or prefsShortcuts, and query what
	// the search finds the preferences of, in every category.
	section string
	query   string
	// folder is the folder whose own preferences show, "" for the
	// person's.
	folder string
	// jump is the preference to bring into view and mark, as a link to
	// it asks, from jumpAt.
	jump   string
	jumpAt time.Time
	// numbers holds the sliders' draft values. editing tracks the text
	// preference fields that have focus.
	numbers map[string]*float64
	editing map[string]bool
	// held is the key of the number whose slider is being dragged, which
	// applies as it is let go.
	held   string
	errors []string
	// notes are the toasts to show next, as a reset's with its Undo.
	notes []ui.Toast
	keys  keysPane
	// plugins is what the Plugins page keeps.
	plugins pluginsPage
	// searchH and sectionsH are the search and the sections of the
	// sidebar, and sectionH each section, of whose place the mark under
	// the one chosen slides.
	searchH, sectionsH ui.Element
	searchInput        *ui.TextInputElement
	// firstH is the first control of the page, which bindFirst binds as
	// the page builds.
	firstH    ui.Element
	bindFirst bool
	// finding asks for the keyboard to go to the search.
	finding bool
	// families are the names offered by the font pickers once listed.
	families            fontFamilyNames
	familiesAsked       bool
	monospacedFontsOnly bool
	// peek is the font family the picker of the fonts is on, which the
	// code of the fonts shows, "" for none.
	peek string
	// drafts applies the text fields' pending edits by preference key.
	drafts map[string]func()
}

// newPrefsWindow is the settings window of m, at its first section, yet
// to show.
func newPrefsWindow(m *lidelle) *prefsWindow {
	w := &prefsWindow{m: m, section: settings.CatAppearance, numbers: map[string]*float64{},
		editing: map[string]bool{}, drafts: map[string]func(){}, revision: ui.NewSignal(uint64(0))}
	w.keys.w = w
	return w
}

// showPrefs opens the settings window, or brings it to the front, at
// section and the preference of key, "" for none: of the folder of from
// when key is a preference a folder chooses there.
func (m *lidelle) showPrefs(section, key string, from *desktop) {
	w := m.prefs
	if w == nil {
		w = newPrefsWindow(m)
		w.win = mygo.NewWindow(mygo.WindowOptions{
			Title: locales.PrefsTitle(), Width: 940, Height: 680, MinWidth: 640, MinHeight: 420,
			StateKey: "settings", BackgroundColor: "#131317", Content: ui.View(w.view),
		})
		// A field closed with the window, which no frame draws without,
		// keeps what was typed in it.
		w.win.OnClose(func(*mygo.CloseEvent) { w.closing() })
		w.win.OnClosed(func() {
			if m.prefs == w {
				m.prefs = nil
			}
		})
		m.prefs = w
	}
	if section != "" {
		w.section, w.query = section, ""
	}
	// The details of a plugin, on the Plugins page.
	if name, ok := strings.CutPrefix(key, pluginDetailKey); ok {
		w.section, w.query, key = prefsPlugins, "", ""
		w.openDetail(name)
	}
	if key != "" {
		if f, ok := settings.FieldOf(key); ok {
			w.section, w.query = f.Category, ""
			w.folder = ""
			if from != nil && f.Folder && from.a.folderPrefs != nil && from.a.folderPrefs.f.Has(key) {
				w.folder = from.a.root
			}
		}
		w.jump, w.jumpAt = key, time.Now()
	}
	if w.win.IsMinimized() {
		w.win.Restore()
	}
	w.win.Show()
	w.win.Focus()
	w.invalidate()
}

// prefsChanged draws the settings window anew, as the preferences or the
// shortcuts changed.
func (m *lidelle) prefsChanged() {
	if m.prefs != nil {
		m.prefs.invalidate()
	}
	m.syncClaudeTheme()
}

// claudeThemeChanged shows what syncing Claude Code's theme found.
func (m *lidelle) claudeThemeChanged() {
	if m.prefs != nil {
		m.prefs.invalidate()
	}
}

// closePrefs closes the settings window.
func (m *lidelle) closePrefs() {
	if m.prefs != nil && m.prefs.win != nil {
		m.prefs.win.Close()
	}
}

func (w *prefsWindow) changes() uint64 {
	if w.revision == nil {
		w.revision = ui.NewSignal(uint64(0))
	}
	return w.revision.Get()
}

func (w *prefsWindow) changed() {
	if w.revision == nil {
		w.revision = ui.NewSignal(uint64(0))
	}
	w.revision.Set(w.revision.Peek() + 1)
}

// invalidate schedules the settings window's bindings to update.
func (w *prefsWindow) invalidate() {
	if w.win != nil {
		w.win.Update(w.changed)
	} else {
		w.changed()
	}
}

func (w *prefsWindow) bindPrefText(model *string) *ui.Signal[string] {
	value := ui.NewSignal(*model)
	ui.Watch(value.Get, func(text, _ string) {
		if text != *model {
			*model = text
			w.changed()
		}
	})
	ui.Watch(func() string { w.changes(); return *model }, func(text, _ string) { value.Set(text) })
	return value
}

// prefText is a message of the settings window by its key, as those of
// each preference are: "prefTitleFontSize" for fontSize's title.
func prefText(prefix, name string) string {
	return prefTextIn(i18n.Locale(), prefix, name)
}

func prefTextIn(lang, prefix, name string) string {
	if name == "editorConfig" {
		switch prefix {
		case "prefTitle":
			return locales.In(lang).Wave2A(locales.EditorConfigPrefTitle)
		case "prefDesc":
			return locales.In(lang).Wave2A(locales.EditorConfigPrefDescription)
		}
	}
	return locales.Catalog.Format(lang, prefKey(prefix, name), nil)
}

// prefKey is the key of the message of prefix for name, a key of the
// preferences or a category: "prefTitle" and "fontSize" are
// "prefTitleFontSize".
func prefKey(prefix, name string) string {
	name = strings.NewReplacer("-", "", ".", "").Replace(name)
	if name == "" {
		return prefix
	}
	return prefix + strings.ToUpper(name[:1]) + name[1:]
}

func prefTitle(key string) string    { return prefText("prefTitle", key) }
func prefDesc(key string) string     { return prefText("prefDesc", key) }
func prefSection(name string) string { return prefText("prefSection", name) }

// prefOption is how an option of a preference of options reads: the
// languages in themselves.
func prefOption(key, opt string) string {
	if key == "locale" && opt != "" {
		return i18n.Autonym(opt)
	}
	if opt == "" {
		return prefText("prefDefault", key)
	}
	return prefText(prefKey("prefOpt", key), opt)
}

// prefFolder is a folder whose own preferences the window can show: an
// open window's.
type prefFolder struct {
	dir string
	h   *desktop
	f   *settings.Folder
}

// prefFolders are the folders whose own preferences the window can show.
func (w *prefsWindow) prefFolders() []prefFolder {
	var out []prefFolder
	for _, h := range w.m.wins {
		if fp := h.a.folderPrefs; fp != nil && !slices.ContainsFunc(out, func(o prefFolder) bool { return o.dir == h.a.root }) {
			out = append(out, prefFolder{h.a.root, h, fp.f})
		}
	}
	slices.SortFunc(out, func(x, y prefFolder) int { return strings.Compare(x.dir, y.dir) })
	return out
}

// scope is the folder whose own preferences show, nil for the person's.
func (w *prefsWindow) scope() *prefFolder {
	if w.folder == "" {
		return nil
	}
	for _, f := range w.prefFolders() {
		if f.dir == w.folder {
			return &f
		}
	}
	w.folder = ""
	return nil
}

// shown are the preferences the window shows: those of its category, or
// those the search finds, of a folder those it may choose.
func (w *prefsWindow) shown(folder bool) []settings.Field {
	words := strings.Fields(strings.ToLower(w.query))
	var out []settings.Field
	for _, f := range settings.Schema {
		if f.Memory || folder && !f.Folder || !folder && f.FolderOnly {
			continue
		}
		if len(words) == 0 {
			if f.Category == w.section {
				out = append(out, f)
			}
			continue
		}
		text := strings.ToLower(f.Key + " " + prefTitle(f.Key) + " " + prefDesc(f.Key) + " " + prefSection(f.Category))
		if !slices.ContainsFunc(words, func(word string) bool { return !strings.Contains(text, word) }) {
			out = append(out, f)
		}
	}
	return out
}

func (w *prefsWindow) view() {
	c := ui.Current()
	m := w.m
	if m.s == nil {
		return
	}
	initial := *applyTheme(&m.s.Prefs, &w.fade)
	w.pal = &initial
	var apply func()
	apply = func() {
		*w.pal = *applyTheme(&m.s.Prefs, &w.fade)
		if w.fade.from != nil && w.fade.next == nil {
			w.fade.next = c.After(time.Second/60, func() {
				w.fade.next = nil
				apply()
				w.changed()
			})
		}
	}
	ui.OnCleanup(func() {
		if w.fade.next != nil {
			w.fade.next()
			w.fade.next = nil
		}
	})
	type appearance struct {
		theme, mode string
		dark        bool
	}
	ui.Watch(func() appearance {
		w.changes()
		return appearance{m.s.Theme, m.s.Appearance, c.Theme().Dark}
	}, func(_, _ appearance) { apply(); w.changed() })
	ui.Watch(func() float32 { w.changes(); return m.s.ZoomLevel }, func(zoom, _ float32) {
		c.SetZoom(float32(math.Pow(1.2, float64(zoom))))
	})
	if title := locales.PrefsTitle(); w.win != nil && w.win.Title() != title {
		w.win.SetTitle(title)
	}
	if !macKeys() {
		ui.Shortcut(ui.Cmd, ui.KeyW, w.m.closePrefs)
		ui.Shortcut(ui.Cmd, ui.KeyF, w.find)
	}
	ui.Row().Style(style.Width(style.Fill), style.Height(style.Fill),
		style.Background(func() style.Color { w.changes(); return w.pal.editor }), style.Align(style.Stretch)).Children(func() {
		w.sidebar()
		ui.Column().Key("prefs-main").Style(style.Grow(1), style.MinWidth(0)).Children(func() {
			type page struct{ section, query, folder string }
			ui.DynamicOn(func() page {
				w.changes()
				folder := ""
				if scope := w.scope(); scope != nil {
					folder = scope.dir
				}
				return page{w.section, w.query, folder}
			}, func(shown page) {
				if pg := &w.plugins; (pg.detail != "" || pg.back) && (shown.section != settings.CatPlugins || shown.query != "") {
					pg.detail, pg.back, pg.info = "", false, pluginInfo{}
				}
				switch {
				case shown.section == prefsShortcuts && shown.query == "":
					w.keys.view()
				case shown.section == settings.CatPlugins && shown.query == "" && shown.folder == "":
					w.pluginsPane()
				default:
					w.prefsPane()
				}
			})
		})
	})
	w.keys.recordView()
	w.toasts()
	var clearJump func()
	ui.OnCleanup(func() {
		if clearJump != nil {
			clearJump()
		}
	})
	ui.Watch(func() time.Time {
		w.changes()
		if w.jump != "" {
			return w.jumpAt
		}
		return time.Time{}
	}, func(at, _ time.Time) {
		if clearJump != nil {
			clearJump()
			clearJump = nil
		}
		if !at.IsZero() {
			clearJump = c.After(motionGlow, func() {
				clearJump = nil
				w.jump, w.jumpAt = "", time.Time{}
				w.changed()
			})
		}
	})
	ui.Watch(w.changes, func(_, _ uint64) {
		w.focusSearch()
		for _, msg := range w.errors {
			c.AddToast(ui.Toast{ID: msg, Title: msg, Type: "error"})
		}
		for _, t := range w.notes {
			c.AddToast(t)
		}
		w.errors, w.notes = w.errors[:0], w.notes[:0]
	})
}

// find asks for the keyboard to go to the search of what shows, its text
// chosen, as the window is drawn next.
func (w *prefsWindow) find() {
	w.finding = true
	w.invalidate()
}

// focusSearch gives the keyboard to the search, as find asked: the
// shortcuts' while they show, else the preferences'.
func (w *prefsWindow) focusSearch() {
	if !w.finding {
		return
	}
	w.finding = false
	if w.section == prefsShortcuts && w.query == "" {
		w.keys.focusSearch()
	} else {
		w.searchH.Focus()
		if in := w.searchInput; in != nil {
			in.SetTextSelection(0, len([]rune(w.query)))
		}
	}
}

// focusContent gives the keyboard to what the section shows, from the
// sidebar: the list of the shortcuts, or the first control of the
// preferences.
func (w *prefsWindow) focusContent() {
	if w.section == prefsShortcuts && w.query == "" {
		w.keys.listH.Focus()
	} else {
		w.firstH.Focus()
	}
}

// toSidebar gives the keyboard back to the sidebar from a control of the
// page, as Escape there asks: to the search while it finds, else to the
// sections, on the one chosen, as Left does from the list of the
// shortcuts. Left itself moves a slider or a segmented control.
func (w *prefsWindow) toSidebar() {
	if w.query != "" {
		w.searchH.Focus()
	} else {
		w.sectionsH.Focus()
	}
}

// first binds e to the handle of the first control of the page, while
// the page builds it.
func (w *prefsWindow) first(e ui.Element) ui.Element {
	if w.bindFirst {
		w.bindFirst = false
		e.Ref(&w.firstH)
	}
	return e
}

// sidebar is the window's search and its sections. Down goes from the
// search to the sections, whose Right and Enter go on to the section.
func (w *prefsWindow) sidebar() {
	p := w.pal
	ui.Column().Key("prefs-sidebar").Style(style.Width(prefsSidebarW), style.NoShrink(true), style.Padding(14, 10, 10, 10),
		style.Gap(10), style.Background(func() style.Color { w.changes(); return p.chrome }),
		style.BorderColor(func() style.Color { w.changes(); return p.border }), style.BorderWidth(0, 1, 0, 0)).Children(func() {
		in := ui.SearchField(w.bindPrefText(&w.query)).Placeholder(locales.PrefsSearch())
		w.searchInput = in
		in.Element.Key("prefs-search").Label(locales.PrefsSearch()).AutoFocus().Ref(&w.searchH)
		w.searchH.OnShortcut(0, ui.KeyDown, func() {
			if w.query == "" {
				w.sectionsH.Focus()
			} else {
				w.firstH.Focus()
			}
		})
		section := ui.NewSignal(w.section)
		ui.Watch(func() string {
			w.changes()
			if w.query != "" {
				return ""
			}
			return w.section
		}, func(cat, _ string) { section.Set(cat) })
		ui.Watch(section.Get, func(cat, _ string) {
			if cat != "" && (cat != w.section || w.query != "") {
				w.section, w.query = cat, ""
				w.changed()
			}
		})
		ui.Sidebar(section, func() {
			for _, cat := range append(slices.Clone(settings.Categories), prefsShortcuts) {
				item := ui.SidebarItem(cat, prefsIcons[cat], prefSection(cat)).Key("prefs-section-" + cat)
				item.Style(hoverFade, style.TextColor(func() style.Color {
					w.changes()
					if cat == section.Get() {
						return p.text
					}
					return p.muted
				}), style.Background(func() style.Color {
					w.changes()
					if cat == section.Get() {
						if w.sectionsH.FocusWithin() {
							return p.accent.Alpha(0.16)
						}
						return p.active
					}
					return style.Transparent
				}))
				count := func() int { w.changes(); return w.changedIn(cat, w.scope()) }
				item.Children(func() {
					ui.Show(func() bool { return count() > 0 }, func() {
						ui.Text(func() string { return fmt.Sprint(count()) }).Key("count").
							Style(style.FontSize(10.5), style.FontWeight(600), style.FontFeatures("tnum"), style.TextColor(p.muted),
								style.Padding(0, 6), style.Radius(8), style.MinWidth(18), style.NoShrink(true), style.TextAlign(style.Center), style.Background(p.text.Alpha(0.07)), dotPop).
							Tooltip(func() string { return locales.PrefsChangedCount(count()) }).
							ContentTransition(ui.ContentTransition{Numeric: true})
					})
				})
			}
		}).Key("prefs-sections-list").
			Style(style.Background(style.Transparent), style.Padding(0), style.Gap(1), style.Grow(1), style.MinHeight(0)).Ref(&w.sectionsH)
		w.sectionsH.OnShortcut(0, ui.KeyRight, w.focusContent)
		w.sectionsH.OnShortcut(0, ui.KeyEnter, w.focusContent)
		ui.Column().Key("prefs-links").Style(style.Gap(1), style.Padding(8, 0, 0, 0), style.BorderColor(p.border), style.BorderWidth(1, 0, 0, 0)).Children(func() {
			w.footLink("json", "settings.json", locales.CmdFileSettingsJSON(), func() { w.inFront(func(a *app) { a.openSettings() }) })
			w.footLink("keys-json", "keybindings.json", locales.CmdFileKeybindingsJSON(), func() { w.inFront(func(a *app) { a.openKeybindings() }) })
		})
	})
}

// prefsSidebarW is how wide the sidebar of the window is.
const prefsSidebarW = 220

// changedIn is how many of the person's preferences of the category are
// not as a first launch has them, or the folder chooses while its own
// show, or of the shortcuts how many commands have keys of the person's.
func (w *prefsWindow) changedIn(cat string, scope *prefFolder) int {
	n := 0
	if cat == prefsShortcuts {
		if km := w.m.keys; km != nil {
			seen := map[string]bool{}
			for _, b := range km.Bindings {
				name := strings.TrimPrefix(b.Command, "-")
				if b.When == nil && len(b.Args) == 0 && !seen[name] {
					seen[name] = true
					n++
				}
			}
		}
		return n
	}
	user := w.m.s.Prefs
	for _, f := range settings.Schema {
		if f.Category != cat || f.Memory {
			continue
		}
		if scope != nil && f.Folder && scope.f.Has(f.Key) || scope == nil && !user.IsDefaultKey(f.Key) {
			n++
		}
	}
	return n
}

// footLink is a link of the foot of the sidebar to the file name, which
// label says what opening does.
func (w *prefsWindow) footLink(key, name, label string, fn func()) {
	p := w.pal
	b := ui.ButtonBase().Key("prefs-link-"+key).Style(style.Padding(6, 8), style.Gap(8), style.Radius(6), style.Align(style.Center)).Label(label).Tooltip(label)
	col := p.muted
	b.Style(style.Hover(style.Background(p.hover)))
	b.Style(hoverFade)
	b.Children(func() {
		ui.Icon(iconFileJSON()).Style(style.FontSize(13), style.TextColor(col), style.NoShrink(true))
		ui.Text(name).Style(style.Font(w.monoFont()), style.FontSize(11.5), style.TextColor(col), style.SingleLine(true), style.Grow(1), style.Shrink(1))
		ui.Icon(iconExternal()).Style(style.FontSize(11), style.TextColor(p.faint), style.NoShrink(true))
	})
	b.OnClick(func() {
		fn()
	})
}

// inFront runs fn on the window in front, which comes forward.
func (w *prefsWindow) inFront(fn func(a *app)) {
	if len(w.m.wins) == 0 {
		return
	}
	h := w.m.wins[0]
	h.do(func() { fn(h.a) })
	h.show()
}

// prefsPane is the preferences of the section, or those the search
// finds, with the choice of whose they are.
func (w *prefsWindow) prefsPane() {
	p := w.pal
	scope := w.scope()
	fields := w.shown(scope != nil)
	title, icon := prefSection(w.section), prefsIcons[w.section]
	if w.query != "" {
		title, icon = locales.PrefsFound(len(fields)), iconSearch()
	}
	w.head("prefs-head", icon, title, func() { w.scopePicker(scope) })
	if scope != nil {
		ui.Row().Key("prefs-folder-note").Style(style.Padding(10, 24), style.Gap(8), style.Align(style.Center), style.Background(p.accent.Alpha(0.08)), style.BorderColor(p.border), style.BorderWidth(0, 0, 1, 0)).Style(popIn).Children(func() {
			ui.Icon(iconFolder()).Style(style.FontSize(13), style.TextColor(p.accent), style.NoShrink(true))
			ui.Text(locales.PrefsFolderNote(settings.FolderDir+"/"+settings.FolderFile)).Style(style.FontSize(12), style.TextColor(p.text), style.Grow(1), style.Shrink(1))
			ui.Button(locales.PrefsOpenFile()).Key("prefs-folder-open").Style(style.FontSize(12), style.Padding(3, 10)).OnClick(func() {
				h := scope.h
				h.do(h.a.openFolderSettings)
				h.show()
			})
		})
	}
	// A page of its own for each section and for the search, so that it
	// fades in as it shows, and keeps where it was scrolled to.
	page := w.section
	if w.query != "" {
		page = "search"
	}
	ui.ScrollView().Key("prefs-rows-"+page).Style(style.Grow(1), style.MinHeight(0)).Children(func() {
		fadePage(ui.Column().Key("prefs-page-"+page).Style(style.Padding(20, 28, 32, 28), style.Gap(8), style.AlignSelf(style.Center), style.Width(style.Percent(
			100)), style.MaxWidth(prefsPageWidth))).OnShortcut(0, ui.KeyEscape, func() { w.toSidebar() }).Children(func() {
			if len(fields) == 0 {
				w.noneFound(locales.PrefsNoneFound(), func() {
					w.query = ""
					w.find()
				})
				return
			}
			w.bindFirst = true
			defer func() { w.bindFirst = false }()
			if w.query == "" && w.section == settings.CatFonts && scope == nil {
				w.fontPreview()
			}
			for len(fields) > 0 {
				// The search finds them by category, each under its name.
				n := 1
				for n < len(fields) && fields[n].Category == fields[0].Category {
					n++
				}
				if w.query == "" {
					n = len(fields)
				} else {
					cat := fields[0].Category
					ui.Row().Key("prefs-cat-"+cat).Style(style.Gap(6), style.Align(style.Center), style.Padding(10, 4, 0, 4)).Style(revealFade).Children(func() {
						ui.Icon(prefsIcons[cat]).Style(style.FontSize(11.5), style.TextColor(p.faint))
						ui.Text(strings.ToUpper(prefSection(cat))).Style(style.FontSize(10.5), style.FontWeight(600), style.LetterSpacing(0.7), style.TextColor(p.faint), style.SingleLine(true))
					})
				}
				group := fields[:n]
				fields = fields[n:]
				w.card("prefs-card-"+group[0].Category, func() {
					for i, f := range group {
						if i > 0 {
							ui.Row().Key("prefs-rule-"+f.Key).Style(style.Height(1), style.Margin(0, 16), style.Background(p.border), style.NoShrink(true))
						}
						w.row(f, scope)
					}
				})
			}
		})
	})
}

// prefsPageWidth is how wide the preferences grow, at most: wider, a line
// of them is too long to read across.
const prefsPageWidth = 760

// head is the head of a pane of the window: its icon and title, and the
// controls fn adds at its end.
func (w *prefsWindow) head(key string, icon *ui.SVG, title string, fn func()) {
	p := w.pal
	ui.Row().Key(key).Style(style.Height(56), style.Padding(0, 20, 0, 24), style.Gap(10), style.Align(style.Center), style.NoShrink(true), style.BorderColor(p.border), style.BorderWidth(0, 0, 1, 0)).Children(func() {
		ui.Box().Key("icon").Style(style.Width(26), style.Height(26)).Style(style.Radius(7), style.NoShrink(true), style.Justify(style.Center), style.Align(style.Center), style.Background(p.text.Alpha(0.06))).Children(func() {
			ui.Icon(icon).Style(style.FontSize(14), style.TextColor(p.muted))
		})
		ui.Text(title).Key("title").Style(style.FontSize(16), style.FontWeight(600), style.TextColor(p.text), style.SingleLine(true), style.Grow(1), style.Shrink(1), style.MinWidth(0))
		fn()
	})
}

// card is a box of rows of the window, as a group of System Settings.
func (w *prefsWindow) card(key string, fn func()) {
	p := w.pal
	ui.Column().Key(key).Style(style.Radius(10), style.Overflow(style.Clip), style.Background(p.text.Alpha(0.025)), style.BorderWidth(1), style.BorderColor(p.border)).Children(fn)
}

// noneFound says a search found nothing, and offers to clear it when
// clear is set: the next step, back to all there is.
func (w *prefsWindow) noneFound(text string, clear func()) {
	p := w.pal
	ui.Column().Key("none-found").Style(style.Padding(48, 16), style.Gap(10), style.Align(style.Center)).Children(func() {
		popUp(ui.Box().Key("badge").Style(style.Width(44), style.Height(44)).Style(style.Radius(22), style.Background(p.text.Alpha(0.06)), style.Justify(style.Center), style.Align(style.Center))).Children(func() {
			ui.Icon(iconSearch()).Style(style.FontSize(19), style.TextColor(p.muted))
		})
		ui.Text(text).Style(style.FontSize(13), style.TextColor(p.muted), style.TextAlign(style.Center))
		if clear != nil {
			ui.Button(locales.PrefsClearSearch()).Key("clear").Style(style.FontSize(12), style.Padding(3, 10), style.Margin(4, 0, 0, 0)).OnClick(func() {
				clear()
			})
		}
	})
}

// found is text, with the words the search looks for highlighted in it
// while there is one, as VS Code's settings show them, in col.
func (w *prefsWindow) found(key, text string, col style.Color) ui.Element {
	if w.query == "" {
		return ui.Text(text).Key(key).Style(style.TextColor(col))
	}
	return ui.Spans(foundSpans(text, w.query, col, w.pal.accent.Alpha(0.24))).Key(key)
}

// foundSpans is text in spans, the runs of it that a word of query
// matches, whatever their case, on hit. A text whose lower case is not as
// long as it, which the runs could not be found back in, shows plain.
func foundSpans(text, query string, col, hit style.Color) []ui.Span {
	lower := strings.ToLower(text)
	if len(lower) != len(text) {
		return []ui.Span{{Text: text, Style: style.TextColor(col)}}
	}
	on := make([]bool, len(text))
	for _, word := range strings.Fields(strings.ToLower(query)) {
		for at := 0; ; {
			i := strings.Index(lower[at:], word)
			if i < 0 {
				break
			}
			for j := at + i; j < at+i+len(word); j++ {
				on[j] = true
			}
			at += i + len(word)
		}
	}
	var spans []ui.Span
	start := 0
	for i := 1; i <= len(text); i++ {
		if i == len(text) || on[i] != on[start] {
			sp := ui.Span{Text: text[start:i], Style: style.TextColor(col)}
			if on[start] {
				sp.Style = style.Of(style.TextColor(col), style.Background(hit), style.Radius(3))
			}
			spans = append(spans, sp)
			start = i
		}
	}
	return spans
}

// scopePicker chooses whose preferences show: the person's, or a
// folder's own, of the folders open.
func (w *prefsWindow) scopePicker(scope *prefFolder) {
	folders := w.prefFolders()
	if len(folders) == 0 {
		return
	}
	labels := []string{locales.PrefsUser()}
	chosen := labels[0]
	for _, f := range folders {
		label := locales.PrefsFolder(shortenHome(f.dir))
		labels = append(labels, label)
		if scope != nil && f.dir == scope.dir {
			chosen = label
		}
	}
	picked := ui.NewSignal(chosen)
	ui.Select(picked, labels).Key("prefs-scope").Label(locales.PrefsScope()).Style(style.Width(260))
	ui.Watch(picked.Get, func(chosen, _ string) {
		w.folder = ""
		if i := slices.Index(labels, chosen); i > 0 {
			w.folder = folders[i-1].dir
		}
		w.changed()
	})
}

// row is a preference: its name and what it does, and its control, with
// a mark while it is not as a first launch has it, or a folder chooses
// it, and the button that takes that back.
func (w *prefsWindow) row(f settings.Field, scope *prefFolder) {
	p, m := w.pal, w.m
	changed := func() bool { _, changed := w.prefValue(f, scope); return changed }
	row := ui.Column().Key("prefs-row-"+f.Key).Style(style.Padding(14, 16), style.Gap(10), style.Enter(style.Y(4)),
		ui.Animate(&ui.Transition{Colors: true, Animation: ui.Animation{Duration: motionShow, Ease: ui.EaseOut}}))
	jump := ui.NewAnimated(0, ui.Animation{Duration: motionGlow, Ease: ui.Linear, NonMotion: true})
	ui.Watch(func() time.Time {
		w.changes()
		if f.Key == w.jump {
			return w.jumpAt
		}
		return time.Time{}
	}, func(at, _ time.Time) {
		if !at.IsZero() {
			row.ScrollIntoView(ui.ScrollIntoViewOptions{})
			jump.Jump(1)
			jump.Set(0)
		}
	})
	row.Style(style.Background(func() style.Color { return p.accent.Alpha(0.14 * jump.Get()) }))
	wide := f.Kind == settings.KindList || f.Kind == settings.KindStyles || f.Key == "theme" || f.Key == "appIcon"
	row.Children(func() {
		ui.Row().Style(style.Gap(12), style.Align(style.Center)).Children(func() {
			ui.Column().Style(style.Gap(3), style.Grow(1), style.Shrink(1), style.MinWidth(0)).Children(func() {
				ui.Row().Style(style.Gap(7), style.Align(style.Center)).Children(func() {
					w.found("title", prefTitle(f.Key), p.text).Style(style.FontSize(13), style.FontWeight(500), style.Shrink(1))
					ui.Show(changed, func() {
						ui.Box().Key("changed").Style(style.Width(6), style.Height(6)).Style(style.Radius(3), style.NoShrink(true), style.Background(p.accent)).Style(dotPop)
						w.resetButton(f, scope)
					})
				})
				w.found("desc", prefDesc(f.Key), p.muted).Style(style.FontSize(12), style.LineHeight(1.4))
				if f.Key == claudeThemeKey && scope == nil {
					if msg, failed := claudeThemeMessage(claudeSync.current()); msg != "" {
						col := p.text
						if failed {
							col = p.dangerFg
						}
						ui.Text(msg).Key("claude-theme-status").Style(style.FontSize(12), style.LineHeight(1.4), style.TextColor(col)).Style(revealFade)
					}
				}
				if f.Key == "appIcon" {
					message := ui.NewMemo(func() string {
						w.changes()
						if m.appIconErr != nil {
							return locales.FailAppIcon(m.appIconErr.Error())
						}
						return ""
					})
					ui.Show(func() bool { return message.Get() != "" }, func() {
						ui.Text(message).Key("app-icon-status").Style(style.FontSize(12), style.LineHeight(1.4), style.TextColor(p.dangerFg)).Style(revealFade)
					})
				}
				ui.Text(f.Key).Style(style.Font(w.monoFont()), style.FontSize(10.5), style.TextColor(p.faint), style.SingleLine(true), style.Shrink(1))
			})
			if !wide {
				ui.Row().Key("control").Style(style.NoShrink(true)).Children(func() { w.control(f, scope) })
			}
		})
		if wide {
			w.control(f, scope)
		}
	})
}

// monoFont is the code's font, for the keys of the preferences.
func (w *prefsWindow) monoFont() string { return w.m.s.FontFamily }

// resetButton takes the preference back to its default, or the folder's
// choice of it away, by the mark that says it changed. It stands on a
// box of no height, so that its title's line keeps its own, and what the
// row says and its control stay put as it comes and goes.
func (w *prefsWindow) resetButton(f settings.Field, scope *prefFolder) {
	p := w.pal
	label := locales.PrefsReset()
	if scope != nil {
		label = locales.PrefsInherit()
	}
	ui.Box().Key("reset-slot").Style(style.Width(prefsResetW), style.Height(0)).Style(style.NoShrink(true)).Children(func() {
		b := ui.ButtonBase().Key("prefs-reset-"+f.Key).Style(style.Position(style.Absolute), style.Left(0), style.Top(-prefsResetW/2), style.Radius(5), style.Align(style.Center), style.Justify(style.Center)).Style(style.Width(prefsResetW), style.Height(prefsResetW)).
			Label(label).Tooltip(label)
		col := p.faint
		b.Style(style.Hover(style.Background(p.hover)))
		b.Style(revealFade)
		pressPose(b)
		b.Children(func() {
			ui.Icon(iconUndo()).Style(style.FontSize(12), style.TextColor(col))
		})
		b.OnClick(func() {
			w.reset(f.Key, scope)
		})
	})
}

// prefsResetW is how wide and high the reset button of a row is.
const prefsResetW = 20

// reset takes the preference of key back to its default, or the folder's
// choice of it away, with a toast that undoes it.
func (w *prefsWindow) reset(key string, scope *prefFolder) {
	name := prefTitle(key)
	if scope != nil {
		dir, was := scope.dir, scope.f.Raw(key)
		w.setFolder(scope, key, nil)
		w.undoable("reset:"+key, locales.PrefsWasInherited(name), func() {
			for _, f := range w.prefFolders() {
				if f.dir == dir {
					w.setFolder(&f, key, was)
				}
			}
		})
		return
	}
	was := w.m.s.Prefs.Raw(key)
	d := settings.Default().Prefs
	w.set(key, d.Raw(key))
	w.undoable("reset:"+key, locales.PrefsWasReset(name), func() { w.set(key, was) })
}

// control is the control that changes a preference.
func (w *prefsWindow) prefValue(f settings.Field, scope *prefFolder) (json.RawMessage, bool) {
	w.changes()
	prefs := w.m.s.Prefs
	if scope == nil {
		return prefs.Raw(f.Key), !prefs.IsDefaultKey(f.Key)
	}
	if f.FolderOnly {
		prefs.Reset(f.Key)
	}
	prefs = scope.f.Apply(prefs)
	return prefs.Raw(f.Key), scope.f.Has(f.Key)
}

// prefSignal binds a widget to the current setting and applies widget edits.
func prefSignal[T any](read func() T, equal func(T, T) bool, apply func(T)) *ui.Signal[T] {
	value := ui.NewSignalFunc(read(), equal)
	ui.WatchFunc(value.Get, func(next, _ T) {
		if !equal(next, read()) {
			apply(next)
		}
	}, equal)
	ui.WatchFunc(read, func(next, _ T) { value.Set(next) }, equal)
	return value
}

func (w *prefsWindow) control(f settings.Field, scope *prefFolder) {
	key := "prefs-control-" + f.Key
	raw := func() json.RawMessage { v, _ := w.prefValue(f, scope); return v }
	apply := func(v any) {
		data, _ := json.Marshal(v)
		if scope != nil {
			w.setFolder(scope, f.Key, data)
		} else {
			w.set(f.Key, data)
		}
	}
	readString := func() string { var value string; json.Unmarshal(raw(), &value); return value }
	readNumber := func() float64 { var value float64; json.Unmarshal(raw(), &value); return value }
	switch f.Kind {
	case settings.KindBool:
		on := prefSignal(func() bool {
			var value bool
			json.Unmarshal(raw(), &value)
			return value
		}, func(a, b bool) bool { return a == b }, func(value bool) { apply(value) })
		w.first(w.toggle(on).Key(key).Label(prefTitle(f.Key)))
	case settings.KindEnum:
		switch f.Key {
		case "theme":
			w.themeTiles(readString())
			return
		case "appIcon":
			w.appIconTiles(readString(), apply)
			return
		}
		labels := make([]string, len(f.Options))
		for i, o := range f.Options {
			labels[i] = prefOption(f.Key, o)
		}
		disabled := func() bool {
			w.changes()
			return f.Key == "appearance" && (alwaysDark(w.m.s.Theme) || w.m.s.Theme == themeAyuLight)
		}
		current := readString()
		if !slices.Contains(f.Options, current) {
			labels = append(labels, current)
		}
		if segmentedFits(labels) {
			selected := prefSignal(func() int { return slices.Index(f.Options, readString()) }, func(a, b int) bool { return a == b }, func(i int) {
				if i >= 0 && i < len(f.Options) {
					apply(f.Options[i])
				}
			})
			w.segmented(key, selected, labels, prefTitle(f.Key), disabled)
			return
		}
		selected := prefSignal(func() string {
			if i := slices.Index(f.Options, readString()); i >= 0 {
				return labels[i]
			}
			return readString()
		}, func(a, b string) bool { return a == b }, func(label string) {
			if i := slices.Index(labels, label); i >= 0 && i < len(f.Options) {
				apply(f.Options[i])
			}
		})
		w.first(ui.Select(selected, labels).Key(key).Label(prefTitle(f.Key)).Style(style.MinWidth(180)).Disabled(disabled))
	case settings.KindNumber:
		if prefSliders[f.Key] {
			w.sliderControl(f, readNumber, apply)
			return
		}
		n := prefSignal(readNumber, func(a, b float64) bool { return a == b }, func(v float64) { apply(v) })
		w.first(ui.NumberInput(n, f.Min, f.Max, f.Step).Key(key).Label(prefTitle(f.Key)).Style(style.Width(132)))
	case settings.KindText:
		if f.Key == "iconTheme" {
			w.iconThemeSelect(f, readString, apply)
			return
		}
		if prefFonts[f.Key] {
			w.fontPicker(f, readString, apply)
			return
		}
		value := ui.NewSignal(readString())
		in := ui.TextInput(value)
		if ph := prefText("prefHint", f.Key); ph != prefKey("prefHint", f.Key) {
			in.Placeholder(ph)
		}
		el := w.first(in.Element.Key(key).Label(prefTitle(f.Key)).Style(style.Width(240)))
		in.OnSubmit(w.trackDraft(f.Key, el, value, readString, apply))
	case settings.KindList:
		tokens := prefSignal(func() []string {
			var items []string
			json.Unmarshal(raw(), &items)
			return items
		}, slices.Equal, func(v []string) {
			if v == nil {
				v = []string{}
			}
			apply(v)
		})
		field := ui.TokenField(tokens, w.listSuggestions(f.Key))
		w.first(field.Element.Key(key).Label(prefTitle(f.Key)))
	case settings.KindStyles:
		w.stylesControl()
	case settings.KindJSON:
		ui.Button(locales.PrefsEditInJSON()).Key(key).Style(style.FontSize(12), style.Padding(3, 10)).OnClick(func() {
			if scope != nil {
				h := scope.h
				h.do(h.a.openFolderSettings)
				h.show()
			} else {
				w.inFront(func(a *app) { a.openSettings() })
			}
		})
	}
}

// trackDraft saves edited text on submit, blur and removal, and keeps a
// pending save available to the window's close handler.
func (w *prefsWindow) trackDraft(key string, el ui.Element, text *ui.Signal[string], read func() string, apply func(any), hold ...func() bool) func() {
	commit := func() {
		delete(w.drafts, key)
		if value := text.Peek(); value != read() {
			apply(value)
		}
	}
	el.OnFocus(func(focused bool) {
		was := w.editing[key]
		w.editing[key] = focused
		if was && !focused && (len(hold) == 0 || !hold[0]()) {
			commit()
		}
	})
	ui.Watch(text.Get, func(value, _ string) {
		if value != read() {
			w.drafts[key] = commit
		} else {
			delete(w.drafts, key)
		}
	})
	ui.Watch(read, func(value, _ string) {
		if !w.editing[key] {
			text.Set(value)
		}
	})
	ui.OnCleanup(func() {
		w.editing[key] = false
		if save := w.drafts[key]; save != nil {
			save()
		}
	})
	return commit
}

// commitDrafts applies what was typed in the fields the window closes with.
// A field that goes away with its page applies as the window is drawn
// without it, but a window closing draws no frame after the one that typed:
// it applies here instead.
func (w *prefsWindow) commitDrafts() {
	for key, apply := range w.drafts {
		delete(w.drafts, key)
		w.editing[key] = false
		apply()
	}
}

// closing applies what was typed in the fields the window closes with,
// and has the window in front show what failed, as this one no longer
// draws.
func (w *prefsWindow) closing() {
	w.commitDrafts()
	if len(w.errors) == 0 || len(w.m.wins) == 0 {
		return
	}
	errs := slices.Clone(w.errors)
	w.errors = w.errors[:0]
	h := w.m.wins[0]
	h.do(func() {
		for _, msg := range errs {
			h.a.fail("%s", msg)
		}
	})
}

// listSuggestions are what a list of a preference offers.
func (w *prefsWindow) listSuggestions(key string) []string {
	switch key {
	case "syncIgnored":
		return append([]string{settings.SyncSettings, settings.SyncKeybindings}, settings.PrefKeys...)
	case "fontFeatures":
		return []string{"calt=0", "liga=0", "zero", "ss01", "ss02", "ss03", "ss04", "ss05", "cv01", "cv02"}
	}
	return nil
}

// stylesControl edits the looks of the projects on the rail: a label and
// a color for each folder that has one, and what takes it away.
func (w *prefsWindow) stylesControl() {
	p := w.pal
	dirs := func() []string {
		w.changes()
		items := make([]string, 0, len(w.m.s.ProjectTabStyle))
		for dir := range w.m.s.ProjectTabStyle {
			items = append(items, dir)
		}
		slices.Sort(items)
		return items
	}
	ui.Column().Key("prefs-styles").Style(style.Gap(6)).Children(func() {
		ui.Show(func() bool { return len(dirs()) == 0 }, func() {
			ui.Text(locales.PrefsNoStyles()).Style(style.FontSize(12), style.TextColor(p.faint))
		})
		colors, labels := []string{""}, []string{locales.PrefsStyleOwnColor()}
		for _, rc := range railColors {
			colors, labels = append(colors, rc.name), append(labels, rc.label())
		}
		ui.For(dirs, func(dir string) string { return dir }, func(dir string) {
			current := func() settings.TabStyle { w.changes(); return w.m.s.ProjectTabStyle[dir] }
			ui.Row().Key("prefs-style-"+dir).Style(style.Gap(8), style.Align(style.Center), style.Padding(6, 10), style.Radius(6), style.Background(p.hover)).Children(func() {
				ui.Text(shortenHome(dir)).Style(style.FontSize(12), style.TextColor(p.text), style.SingleLine(true), style.Grow(1), style.Shrink(1), style.MinWidth(0))
				label := prefSignal(func() string { return current().Label }, func(a, b string) bool { return a == b }, func(text string) {
					st := current()
					st.Label = railLabel(text)
					w.setTabStyle(dir, st)
				})
				ui.TextInput(label).Placeholder(locales.PrefsStyleLabel()).Key("prefs-style-label-" + dir).
					Label(locales.PrefsStyleLabel()).Style(style.Width(72))
				color := prefSignal(func() string { return labels[max(slices.Index(colors, current().Color), 0)] },
					func(a, b string) bool { return a == b }, func(label string) {
						if i := slices.Index(labels, label); i >= 0 {
							st := current()
							st.Color = colors[i]
							w.setTabStyle(dir, st)
						}
					})
				ui.Select(color, labels).Key("prefs-style-color-" + dir).Label(locales.PrefsStyleColor()).Style(style.Width(130))
				ui.Show(func() bool { return current().Icon != "" }, func() {
					ui.Icon(iconImage()).Style(style.FontSize(13), style.TextColor(p.muted)).Tooltip(func() string { return current().Icon })
				})
				ui.ButtonBase().Key("prefs-style-x-"+dir).Style(style.Width(24), style.Height(24), style.Radius(5), style.Align(style.Center),
					style.Justify(style.Center), style.Hover(style.Background(p.surfaceHover))).Label(locales.PrefsStyleRemove()).Tooltip(locales.PrefsStyleRemove()).
					Children(func() { ui.Icon(iconX()).Style(style.FontSize(12), style.TextColor(p.muted)) }).
					OnClick(func() { w.setTabStyle(dir, settings.TabStyle{}) })
			})
		})
	})
}

// setTabStyle gives the project of dir its look on the rail, letting go
// of the icon it no longer shows.
func (w *prefsWindow) setTabStyle(dir string, st settings.TabStyle) {
	old := w.m.s.ProjectTabStyle[dir].Icon
	w.m.s.SetTabStyle(dir, st)
	if st.Icon != old {
		w.m.forgetIcon(old)
	}
	for _, h := range w.m.wins {
		h.a.invalidate()
	}
	w.changed()
}

// set makes raw the person's preference of key, in every window at once.
func (w *prefsWindow) set(key string, raw json.RawMessage) {
	p := w.m.s.Prefs
	if err := p.Set(key, raw); err != nil {
		w.errors = append(w.errors, err.Error())
		w.changed()
		return
	}
	w.m.reload(p)
	w.m.s.Changed()
	w.changed()
}

// setFolder has the folder choose raw for the preference of key, or no
// longer choose it for nil.
func (w *prefsWindow) setFolder(scope *prefFolder, key string, raw json.RawMessage) {
	if err := scope.f.Set(key, raw); err != nil {
		w.errors = append(w.errors, locales.FailSave(scope.f.Path, err.Error()))
	}
	a := scope.h.a
	a.post(a.folderPrefsChanged)
	w.invalidate()
}

// iconThemeSelect chooses the file icon theme: Lidelle's icons, or one a
// plugin that is on contributes. An id no plugin has shows as it is.
func (w *prefsWindow) iconThemeSelect(f settings.Field, read func() string, apply func(any)) {
	ids, labels := []string{""}, []string{"Lidelle"}
	for _, t := range pluginIconThemes() {
		ids, labels = append(ids, t.contrib.ID), append(labels, t.contrib.Label)
	}
	v := read()
	if !slices.Contains(ids, v) {
		ids, labels = append(ids, v), append(labels, v)
	}
	chosen := prefSignal(func() string {
		if i := slices.Index(ids, read()); i >= 0 {
			return labels[i]
		}
		return read()
	}, func(a, b string) bool { return a == b }, func(label string) {
		if j := slices.Index(labels, label); j >= 0 {
			apply(ids[j])
		}
	})
	w.first(ui.Select(chosen, labels).Key("prefs-control-" + f.Key).Label(prefTitle(f.Key)).Style(style.MinWidth(180)))
}
