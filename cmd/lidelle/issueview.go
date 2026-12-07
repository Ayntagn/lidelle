package main

import (
	"errors"
	"net/url"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"

	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"lidelle/internal/bg"
	"lidelle/internal/git"
	"lidelle/internal/remote"
	"lidelle/locales"
)

// issueView is the tab of an issue, or of the conversation of a pull
// request: its state, labels, body and comments, with a box to comment;
// or, with no number, a new issue being written.
type issueView struct {
	repoRoot string
	number   int
	// info is what GitHub told of it, nil until read: reading is set while
	// gh runs, and err why it failed.
	info    *git.GHIssue
	reading bool
	err     string
	pane    ui.Element
	// texts are the body and the comments parsed, as of parsedOf; stale
	// is set once a picture of them arrived, for them to be parsed again.
	texts    [][]markdownBlock
	parsedOf *git.GHIssue
	stale    bool
	cache    markdownCache
	// reply is the comment being written, sending while it is sent, and
	// acting while the issue is being closed or opened again.
	reply   string
	sending bool
	acting  bool
	// title and body are those of a new issue, which creating sends.
	title, body string
	creating    bool
}

func (v *issueView) name() string {
	switch {
	case v.number == 0:
		return locales.GhNewIssueTitle()
	case v.info != nil && v.info.Title != "":
		return "#" + strconv.Itoa(v.number) + " " + v.info.Title
	}
	return "#" + strconv.Itoa(v.number)
}

func (v *issueView) icon() *ui.SVG {
	if v.info != nil && v.info.PR {
		return iconPullRequest()
	}
	return iconIssue()
}

// clone is the issue again, for another column, without its drafts.
func (v *issueView) clone() *issueView {
	return &issueView{repoRoot: v.repoRoot, number: v.number, info: v.info, err: v.err}
}

// issueTab is the column and place of the tab of issue n of the
// repository at root, nil for none.
func (a *app) issueTab(n int, root string) (*column, int) {
	for _, col := range a.cols {
		for i, t := range col.tabs {
			if t.issue != nil && t.issue.number == n && n > 0 && t.issue.repoRoot == root {
				return col, i
			}
		}
	}
	return nil, -1
}

// openIssue shows issue n, or the conversation of pull request n, in a
// tab, reading it again: in the preview tab of the file column, unless
// keep.
func (a *app) openIssue(ctx *gitContext, n int, keep bool) {
	r := ctx.git.repo
	if r == nil {
		return
	}
	if col, i := a.issueTab(n, r.Root); col != nil {
		if keep {
			a.keepTab(col.tabs[i])
		}
		a.activate(col, i, true)
		a.readIssue(col.tabs[i].issue)
		return
	}
	v := &issueView{repoRoot: r.Root, number: n}
	col := a.fileColumn()
	if keep {
		at := min(col.active+1, len(col.tabs))
		at = a.addTab(col, at, &colTab{issue: v})
		a.activate(col, at, true)
	} else {
		a.previewIn(col, func(at int) {
			at = a.addTab(col, at, &colTab{issue: v, transient: true})
			a.activate(col, at, false)
		})
	}
	a.rememberTabs()
	a.readIssue(v)
}

// newIssue opens the tab of a new issue of the repository.
func (a *app) newIssue(ctx *gitContext) {
	r := ctx.git.repo
	if r == nil {
		return
	}
	v := &issueView{repoRoot: r.Root}
	col := a.fileColumn()
	at := min(col.active+1, len(col.tabs))
	at = a.addTab(col, at, &colTab{issue: v})
	a.activate(col, at, true)
}

// issueContext is the work tree of the repository an issue's tab is of.
func (a *app) issueContext(v *issueView) *gitContext {
	if ctx := a.repositoryForRoot(v.repoRoot); ctx.git.repo != nil {
		return ctx
	}
	// One kept of a folder within its repository: the repository's.
	return a.repositoryForPath(v.repoRoot)
}

// fetchIssue reads issue n of a work tree, which the tests replace.
var fetchIssue = func(r *git.Repo, n int) (*git.GHIssue, error) { return r.Issue(n) }

// readIssue reads what GitHub has of an issue's tab, in the background.
func (a *app) readIssue(v *issueView) {
	r := a.issueContext(v).git.repo
	if v.number == 0 || v.reading || r == nil || !a.online() {
		return
	}
	v.reading = true
	n := v.number
	bg.Go(func() {
		defer recoverCrash()
		info, err := fetchIssue(r, n)
		a.post(func() {
			v.reading = false
			switch {
			case err == nil && info.PR:
				// A pull request shows in a tab of its own.
				a.issueIsPR(v, info)
				return
			case err == nil:
				v.info, v.err = info, ""
			case errors.Is(err, remote.ErrOffline):
			case errors.Is(err, git.ErrNoPR):
				v.err = locales.GhIssueNotFound("#" + strconv.Itoa(n))
			default:
				v.err = ghMessage(err)
			}
			a.rememberTabs()
			a.invalidate()
		})
	})
}

// issueIsPR has the tab of an issue that turned out to be a pull request,
// as one an older version kept of its conversation, show the pull
// request's tab at its conversation in its place.
func (a *app) issueIsPR(v *issueView, info *git.GHIssue) {
	for _, col := range a.cols {
		for i, t := range col.tabs {
			if t.issue != v {
				continue
			}
			pv := a.openedDiff(newPendingPR(parseDiffLayout(a.settings.DiffLayout), info.Number, info.Title))
			pv.repoRoot = v.repoRoot
			col.tabs[i] = &colTab{id: t.id, diff: pv, transient: t.transient}
			a.rememberTabs()
			a.invalidate()
			return
		}
	}
}

// ghPictureHost reports whether a picture of an issue may be fetched: it
// is of GitHub, which holds what its people attach.
func ghPictureHost(raw, repoURL string) bool {
	u, err := url.Parse(raw)
	if err != nil {
		return false
	}
	host := strings.ToLower(u.Hostname())
	if host == "github.com" || strings.HasSuffix(host, ".githubusercontent.com") {
		return true
	}
	if r, err := url.Parse(repoURL); err == nil && r.Hostname() != "" {
		return host == strings.ToLower(r.Hostname())
	}
	return false
}

// parseIssue parses the body and the comments of an issue's tab, as they
// were read or as their pictures arrive.
func (a *app) parseIssue(v *issueView) {
	is := v.info
	if is == nil || v.parsedOf == is && !v.stale {
		return
	}
	v.parsedOf, v.stale = is, false
	v.cache.arrived = func() {
		a.post(func() {
			v.stale = true
			a.invalidate()
		})
	}
	v.cache.allow = func(u string) bool { return ghPictureHost(u, is.URL) }
	// Relative links are of the repository's files, as GitHub has them.
	path := filepath.Join(v.repoRoot, "ISSUE.md")
	v.texts = v.texts[:0]
	v.texts = append(v.texts, parseMarkdown([]byte(ghPictures(is.Body)), path, v.repoRoot, nil, &v.cache))
	for _, c := range is.Comments {
		v.texts = append(v.texts, parseMarkdown([]byte(ghPictures(c.Body)), path, v.repoRoot, nil, &v.cache))
	}
}

var (
	ghImgTag  = regexp.MustCompile(`(?i)<img\b[^>]*>`)
	ghImgAttr = regexp.MustCompile(`(?i)\b(src|alt)\s*=\s*("([^"]*)"|'([^']*)')`)
)

// ghPictures writes the pictures of a text of GitHub as Markdown's: a
// picture pasted into an issue is an <img> tag, which Markdown would
// show as its text.
func ghPictures(text string) string {
	return ghImgTag.ReplaceAllStringFunc(text, func(tag string) string {
		var src, alt string
		for _, m := range ghImgAttr.FindAllStringSubmatch(tag, -1) {
			val := m[3] + m[4]
			if strings.EqualFold(m[1], "src") {
				src = val
			} else {
				alt = val
			}
		}
		if src == "" {
			return tag
		}
		alt = strings.NewReplacer("[", "", "]", "").Replace(alt)
		return "![" + alt + "](<" + src + ">)"
	})
}

// issueWidth is the most the text of an issue's tab spans.
const issueWidth = 760

// issueViewUI draws the tab of an issue.
func (a *app) issueViewUI(v *issueView) {
	p := a.pal
	ctx := a.issueContext(v)
	if v.info == nil && v.err == "" && !v.reading && v.number > 0 {
		a.readIssue(v)
	}
	a.parseIssue(v)
	pane := ui.Column().Key("issue").Ref(&v.pane).Style(s.Width(s.Fill), s.Height(s.Fill), s.Background(p.editor)).Focusable().FocusRing(false).Label(func() string { a.uiChanges(); return v.name() })
	ui.Watch(a.uiChanges, func(_, _ uint64) { a.parseIssue(v) })
	pane.Children(func() {
		ui.Show(func() bool { a.uiChanges(); return v.reading && v.info == nil }, func() {
			ui.ProgressBar(-1).Key("issue-activity").Style(s.Height(2), s.Radius(0)).Label(locales.GhReadingIssue(v.name()))
		}, func() { ui.Box().Key("issue-activity").Style(s.Height(2)) })
		ui.ScrollView().Key("issue-scroll").Style(s.Grow(1)).Children(func() {
			ui.Column().Style(s.Width(s.Fill), s.Align(s.Center), s.Padding(24, 24, 48, 24)).Children(func() {
				ui.Column().Style(s.Width(s.Fill), s.MaxWidth(issueWidth), s.Gap(14)).Children(func() {
					type issuePage struct {
						composing bool
						info      *git.GHIssue
						err       string
					}
					ui.DynamicOn(func() issuePage {
						a.uiChanges()
						return issuePage{v.number == 0, v.info, v.err}
					}, func(page issuePage) {
						switch {
						case page.composing:
							a.issueCompose(ctx, v)
						case page.info != nil:
							a.issueContent(ctx, v)
						case page.err != "":
							a.issueFailed(v)
						default:
							a.issueSkeleton()
						}
					})
					ui.Show(func() bool { a.uiChanges(); return v.info != nil }, func() { a.issueReply(ctx, v) })
				})
			})
		})
	})
}

// issueSkeleton is the shapes of an issue while it is read.
func (a *app) issueSkeleton() {
	bar := a.pal.text.Alpha(0.07)
	ui.Column().Key("issue-skeleton").Style(s.Gap(12)).Children(func() {
		ui.Box().Style(s.Width(70), s.Height(18)).Style(s.Radius(9), s.Background(bar))
		ui.Box().Style(s.Width(s.Percent(70)), s.Height(16), s.Radius(5), s.Background(bar))
		ui.Row().Style(s.Gap(6), s.Align(s.Center)).Children(func() {
			ui.Box().Style(s.Width(issueMetaAvatar), s.Height(issueMetaAvatar)).Style(s.Radius(issueMetaAvatar/2), s.Background(bar))
			ui.Box().Style(s.Width(s.Percent(40)), s.Height(8), s.Radius(4), s.Background(bar))
		})
		ui.Box().Style(s.Width(s.Fill), s.Height(120), s.Radius(8), s.Background(bar), s.Margin(8, 0, 0, 0))
	})
}

// issueFailed says why an issue could not be read, with what to do, on
// the card of the GitHub view's states.
func (a *app) issueFailed(v *issueView) {
	a.githubCard("issue-failed", iconTriangleAlert(), locales.GhIssueFailed(v.name()), v.err, time.Time{}, func() {
		ui.PrimaryButton(locales.GhRetry()).OnClick(func() {
			v.err = ""
			a.readIssue(v)
		})
	})
}

// issueState is how an issue's state shows: its word and color.
func (a *app) issueState(is *git.GHIssue) (string, s.Color) {
	p := a.pal
	switch {
	case is.State == "MERGED":
		return locales.PrMerged(), p.accent
	case is.State == "CLOSED" && is.StateReason == "NOT_PLANNED":
		return locales.GhNotPlanned(), p.muted
	case is.State == "CLOSED" && is.PR:
		return locales.PrClosed(), p.dangerFg
	case is.State == "CLOSED":
		return locales.PrClosed(), p.accent
	}
	return locales.PrOpen(), p.addedFg
}

// issueContent is an issue as read: its state and title, who opened it
// and when, its labels, assignees and milestone, what it can do, the pull
// requests that close it, its body and comments, and the box to comment.
func (a *app) issueContent(ctx *gitContext, v *issueView) {
	c := ui.Current()
	p := a.pal
	is := v.info
	now := c.Now()
	state, col := a.issueState(is)
	ui.Row().Key("issue-head").Style(s.Gap(8), s.Align(s.Center)).Children(func() {
		ui.Text(state).Style(s.FontSize(12), s.FontWeight(600), s.TextColor(col), s.Padding(2, 9), s.Radius(10), s.Background(col.Alpha(0.14)))
		ui.Text("#"+strconv.Itoa(is.Number)).Style(s.FontSize(13), s.TextColor(p.muted), s.FontFeatures("tnum"))
		if is.PR && is.HeadRef != "" {
			ui.Text(is.BaseRef+" ← "+is.HeadRef).Style(s.FontSize(12), s.TextColor(p.muted), s.SingleLine(true), s.Shrink(1), s.MinWidth(0))
		}
		ui.Spacer()
		if v.reading {
			ui.Text(locales.GhReading()).Style(s.FontSize(11.5), s.TextColor(p.faint))
		}
	})
	ui.Text(is.Title).Key("issue-title").Style(s.FontSize(20), s.FontWeight(600), s.TextColor(p.text), s.LineHeight(1.3)).Selectable()
	// Who opened it, by their picture, and when; then its labels, on the
	// chips of the list, who it is assigned to and its milestone.
	ui.Row().Key("issue-meta").Style(s.Gap(6), s.Align(s.Center), s.Wrap(true)).Children(func() {
		var parts []string
		if !is.Created.IsZero() {
			parts = append(parts, locales.GhOpenedBy(is.Author, ago(is.Created, now)))
		}
		if is.AllComments > 0 {
			parts = append(parts, locales.GhComments(is.AllComments))
		}
		ui.Row().Style(s.Gap(6), s.Align(s.Center)).Children(func() {
			if is.Author != "" {
				a.ghAvatar(is.Author, is.Avatars[is.Author], issueMetaAvatar, now)
			}
			ui.Text(strings.Join(parts, " · ")).Style(s.FontSize(12), s.TextColor(p.muted))
		})
		for _, l := range is.Labels {
			a.ghLabel(l, 10.5)
		}
		if len(is.Assignees) > 0 {
			ui.Row().Style(s.Gap(6), s.Align(s.Center), s.Margin(0, 0, 0, 4)).Children(func() {
				ui.Row().Style(s.Gap(2)).Children(func() {
					for _, as := range is.Assignees {
						a.ghAvatar(as, is.Avatars[as], issueMetaAvatar, now)
					}
				})
				ui.Text(locales.GhAssignees(strings.Join(is.Assignees, ", "))).Style(s.FontSize(12), s.TextColor(p.muted))
			})
		}
		if is.Milestone != "" {
			ui.Text(locales.GhMilestone(is.Milestone)).Style(s.FontSize(12), s.TextColor(p.muted), s.Margin(0, 0, 0, 4))
		}
	})
	a.issueActions(ctx, v)
	for _, l := range is.Linked {
		n := l.Number
		b := ui.ButtonBase().Key("linked:"+strconv.Itoa(n)).Style(s.Padding(6, 10), s.Gap(8), s.Radius(6), s.Align(s.Center), s.BorderWidth(1), s.BorderColor(p.border)).Label(l.Title)
		b.Style(s.Hover(s.Background(p.hover)))
		b.Style(hoverFade)
		b.Children(func() {
			ui.Icon(iconPullRequest()).Style(s.FontSize(13), s.TextColor(p.accent))
			ui.Text(locales.GhLinkedPR("#"+strconv.Itoa(n), l.Title)).Style(s.FontSize(12.5), s.TextColor(p.text), s.SingleLine(true), s.Shrink(1), s.MinWidth(0))
		})
		b.OnClick(func() {
			title := l.Title
			a.post(func() { ctx.openPullRequestWith(n, prConversation, false, true, title) })
		})
	}
	if len(v.texts) > 0 {
		a.issueCard("issue-body", is.Author, is.Avatars[is.Author], is.Created, "", v.texts[0], now)
	}
	for i, cm := range is.Comments {
		if i+1 < len(v.texts) {
			a.issueCard("comment:"+strconv.Itoa(i), cm.Author, is.Avatars[cm.Author], cm.Created, cm.URL, v.texts[i+1], now)
		}
	}
	if more := is.AllComments - len(is.Comments); more > 0 {
		b := ui.ButtonBase().Key("issue-more").Style(s.Padding(4, 2)).Label(locales.GhMoreComments(more))
		b.Children(func() {
			ui.Text(locales.GhMoreComments(more)).Style(s.FontSize(12), s.TextColor(p.accent))
		})
		b.OnClick(func() {
			a.services.OpenURL(is.URL)
		})
	}
}

// issueActions are the buttons of an issue's tab.
func (a *app) issueActions(ctx *gitContext, v *issueView) {
	is := v.info
	o := ctx.githubOverview()
	ui.Row().Key("issue-actions").Style(s.Gap(6), s.Wrap(true)).Children(func() {
		if is.State == "OPEN" {
			ui.PrimaryButton(locales.GhWorkOnIssue()).Disabled(!ctx.git.canMutate() || o == nil || o.DefaultBranch == "").OnClick(func() {
				a.post(func() { a.workOnIssue(ctx, is.Number) })
			})
			ui.Button(locales.GhSendIssue()).Key("issue-send").OnClick(func() {
				a.post(func() { a.sendIssue(ctx, is.Number) })
			})
		}
		if !is.PR && is.CanUpdate {
			if is.State == "OPEN" {
				ui.Button(locales.GhCloseIssue()).Key("issue-close").Disabled(func() bool { a.uiChanges(); return v.acting }).OnClick(func() {
					a.post(func() { a.setIssueOpen(ctx, v, false, false) })
				})
				ui.Button(locales.GhCloseNotPlanned()).Key("issue-close-np").Disabled(func() bool { a.uiChanges(); return v.acting }).OnClick(func() {
					a.post(func() { a.setIssueOpen(ctx, v, false, true) })
				})
			} else {
				ui.Button(locales.GhReopenIssue()).Key("issue-reopen").Disabled(func() bool { a.uiChanges(); return v.acting }).
					OnClick(func() { a.post(func() { a.setIssueOpen(ctx, v, true, false) }) })
			}
		}
		ui.Button(locales.PrOpenOnGitHub()).Key("issue-web").OnClick(func() {
			a.services.OpenURL(is.URL)
		})
		ui.Button(locales.GhCopyLink()).Key("issue-copy").OnClick(func() {
			a.services.WriteClipboard(is.URL)
			a.tell(note{message: locales.GhLinkCopied("#" + strconv.Itoa(is.Number))})
		})
	})
}

// issueMetaAvatar is how wide a person's picture is by the line of who
// opened an issue, and issueCardAvatar by the name over a comment.
const (
	issueMetaAvatar = 18
	issueCardAvatar = 20
)

// issueCard is the body or a comment of an issue: who wrote it, by their
// picture at avatar, and when, over its text.
func (a *app) issueCard(key, author, avatar string, at time.Time, link string, blocks []markdownBlock, now time.Time) {
	p := a.pal
	ui.Column().Key(key).Style(s.Radius(8), s.BorderWidth(1), s.BorderColor(p.border), s.Overflow(s.Clip)).Children(func() {
		ui.Row().Style(s.Height(36), s.Padding(0, 8, 0, 10), s.Gap(8), s.Align(s.Center), s.Background(p.chrome), s.BorderColor(p.border), s.BorderWidth(0, 0, 1, 0)).Children(func() {
			name := author
			if name == "" {
				name = locales.GhGhost()
			}
			a.ghAvatar(name, avatar, issueCardAvatar, now)
			ui.Text(name).Style(s.FontSize(12.5), s.FontWeight(600), s.TextColor(p.text), s.SingleLine(true))
			if !at.IsZero() {
				ui.Text(ago(at, now)).Style(s.FontSize(12), s.TextColor(p.muted), s.SingleLine(true)).Tooltip(dateTime(at.Local()))
			}
			ui.Spacer()
			if link != "" {
				a.smallButton(iconExternal(), locales.PrOpenOnGitHub()).OnClick(func() {
					a.services.OpenURL(link)
				})
			}
		})
		ui.Column().Style(s.Padding(10, 14, 12, 14), s.Gap(8)).Selectable().Children(func() {
			if len(blocks) == 0 {
				ui.Text(locales.GhNoDescription()).Style(s.FontSize(13), s.TextColor(p.faint), s.Italic(true))
				return
			}
			a.issueMarkdown(blocks)
		})
	})
}

// issueMarkdown draws the blocks of an issue's text: headings, paragraphs
// whose links open, lists, quotes, code and the pictures GitHub holds.
func (a *app) issueMarkdown(blocks []markdownBlock) {
	p := a.pal
	size := a.settings.FontSize
	width := float32(issueWidth - 28)
	for k, b := range blocks {
		indent := float32(b.indent)*16 + float32(b.quote)*14
		// A marker stands by the first line of its item, not the middle.
		row := ui.Row().Key(k).Style(s.Gap(6), s.Padding(0, 0, 0, indent), s.Align(s.Start))
		if b.quote > 0 {
			row.Style(s.BorderWidth(0, 0, 0, 3)).Style(s.BorderColor(p.border))
		}
		row.Children(func() {
			if b.marker != "" {
				a.markdownMarker(b, size, nil)
			}
			ui.Column().Style(s.Grow(1), s.Shrink(1), s.MinWidth(0)).Children(func() {
				switch b.kind {
				case markdownHeading:
					sz := size * (1.5 - 0.12*float32(min(b.level, 4)))
					a.markdownText(nil, "", b.runs, sz, p.text, false, s.Start, nil)
				case markdownRule:
					ui.Box().Style(s.Width(s.Fill), s.Height(1), s.Background(p.border), s.Margin(4, 0))
				case markdownCodeBlock:
					var spans []ui.Span
					for _, r := range b.runs {
						spans = append(spans, a.markdownSpan(r, p.text, size*0.9, true))
					}
					ui.Spans(spans).Style(s.FontSize(size*0.9), s.Background(p.chrome), s.Padding(8, 10), s.Radius(6))
				case markdownImageBlock:
					for _, r := range b.runs {
						if r.bitmap != nil && r.w > 0 {
							a.markdownImage(nil, "", r, width)
						} else if r.image != "" {
							a.markdownNoImage(nil, "", r, size, s.Start)
						}
					}
				case markdownTable, markdownTableHeader:
					// A row of a table, its cells apart on a line.
					var runs []markdownInline
					for k, cell := range b.cells {
						if k > 0 {
							runs = append(runs, markdownInline{text: "  ·  ", raw: true})
						}
						for _, r := range cell {
							if r.bitmap == nil {
								r.bold = r.bold || b.kind == markdownTableHeader
								runs = append(runs, r)
							}
						}
					}
					a.markdownText(nil, "", runs, size, p.text, false, s.Start, nil)
				default:
					if len(b.runs) == 1 && b.runs[0].image != "" {
						if r := b.runs[0]; r.bitmap != nil && r.w > 0 {
							a.markdownImage(nil, "", r, width)
						} else {
							a.markdownNoImage(nil, "", r, size, s.Start)
						}
						return
					}
					color := p.text
					if b.quote > 0 {
						color = p.muted
					}
					a.markdownText(nil, "", b.runs, size, color, false, b.align, nil)
				}
			})
		})
	}
}

// issueReply is the box to comment on an issue: ⌘↵ sends what it has.
func (a *app) issueReply(ctx *gitContext, v *issueView) {
	p := a.pal
	ui.Column().Key("issue-reply").Style(s.Gap(8), s.Margin(6, 0, 0, 0)).Children(func() {
		value := a.bindSidebarText(&v.reply)
		busy := func() bool { a.uiChanges(); return v.sending }
		unavailable := func() bool { return busy() || strings.TrimSpace(value.Get()) == "" }
		send := func() {
			if !unavailable() {
				a.post(func() { a.sendComment(ctx, v) })
			}
		}
		in := ui.TextArea(value).Lines(3, 14).Placeholder(locales.GhCommentPlaceholder()).ReadOnly(busy)
		el := in.Element.Key("issue-reply-text").Style(s.FontSize(13), s.Padding(8, 10)).Label(locales.GhCommentLabel())
		a.textKeys(el.OnShortcut(ui.Cmd, ui.KeyEnter, send))
		ui.Row().Style(s.Gap(8), s.Align(s.Center)).Children(func() {
			ui.Text(locales.GhMarkdownHint()).Style(s.FontSize(11.5), s.TextColor(p.faint), s.Grow(1))
			ui.PrimaryButton(locales.GhComment()).Disabled(unavailable).OnClick(send)
		})
	})
}

// sendComment sends the comment written on an issue, and reads it again.
func (a *app) sendComment(ctx *gitContext, v *issueView) {
	r, is, body := ctx.git.repo, v.info, strings.TrimSpace(v.reply)
	if r == nil || is == nil || body == "" {
		return
	}
	if !a.online() {
		a.fail("%s", locales.NotConnectedTo(a.conn.Host))
		return
	}
	v.sending = true
	bg.Go(func() {
		defer recoverCrash()
		err := r.Comment(is, body)
		a.post(func() {
			v.sending = false
			if err != nil {
				// What was written stays, to send again.
				a.fail("%s", locales.GhCommentFailed(ghMessage(err)))
				return
			}
			v.reply = ""
			a.tell(note{message: locales.GhCommented("#" + strconv.Itoa(is.Number))})
			a.readIssue(v)
			ctx.refreshGitHubNow()
		})
	})
}

// setIssueOpen closes an issue, as completed or not planned, or opens it
// again; the toast that says so undoes it.
func (a *app) setIssueOpen(ctx *gitContext, v *issueView, open, notPlanned bool) {
	r, is := ctx.git.repo, v.info
	if r == nil || is == nil || v.acting {
		return
	}
	if !a.online() {
		a.fail("%s", locales.NotConnectedTo(a.conn.Host))
		return
	}
	v.acting = true
	n := is.Number
	bg.Go(func() {
		defer recoverCrash()
		var err error
		if open {
			err = r.ReopenIssue(n)
		} else {
			err = r.CloseIssue(n, notPlanned)
		}
		a.post(func() {
			v.acting = false
			if err != nil {
				a.fail("%s", locales.GhIssueActionFailed(ghMessage(err)))
				return
			}
			msg, undo := locales.GhReopened("#"+strconv.Itoa(n)), func() { a.setIssueOpen(ctx, v, false, false) }
			if !open {
				msg, undo = locales.GhClosed("#"+strconv.Itoa(n)), func() { a.setIssueOpen(ctx, v, true, false) }
			}
			a.tell(note{message: msg, label: locales.ButtonUndo(), action: undo})
			a.readIssue(v)
			ctx.refreshGitHubNow()
		})
	})
}

// issueCompose is the form of a new issue: its title and its body, which
// Create Issue sends.
func (a *app) issueCompose(ctx *gitContext, v *issueView) {
	p := a.pal
	o := ctx.githubOverview()
	ui.Text(locales.GhNewIssueTitle()).Key("compose-title").Style(s.FontSize(20), s.FontWeight(600), s.TextColor(p.text))
	if o != nil {
		ui.Text(o.Repo).Key("compose-repo").Style(s.FontSize(12), s.TextColor(p.muted))
	}
	busy := func() bool { a.uiChanges(); return v.creating }
	name := a.bindSidebarText(&v.title)
	unavailable := func() bool { return busy() || strings.TrimSpace(name.Get()) == "" }
	create := func() {
		if !unavailable() {
			a.post(func() { a.createIssue(ctx, v) })
		}
	}
	title := ui.TextInput(name).Placeholder(locales.GhIssueTitlePlaceholder()).ReadOnly(busy)
	a.textKeys(title.Element.Key("compose-title-input").Style(s.FontSize(14)).Label(locales.GhIssueTitleLabel()).AutoFocus().OnShortcut(ui.Cmd, ui.KeyEnter, create))
	body := ui.TextArea(a.bindSidebarText(&v.body)).Lines(8, 30).Placeholder(locales.GhIssueBodyPlaceholder()).ReadOnly(busy)
	a.textKeys(body.Element.Key("compose-body").Style(s.FontSize(13), s.Padding(8, 10)).Label(locales.GhIssueBodyLabel()).OnShortcut(ui.Cmd, ui.KeyEnter, create))
	ui.Row().Key("compose-actions").Style(s.Gap(8), s.Align(s.Center)).Children(func() {
		ui.Text(locales.GhMarkdownHint()).Style(s.FontSize(11.5), s.TextColor(p.faint), s.Grow(1))
		ui.PrimaryButton(locales.GhCreateIssue()).Disabled(unavailable).OnClick(create)
	})
}

// createIssue sends a new issue, and has its tab show it once made.
func (a *app) createIssue(ctx *gitContext, v *issueView) {
	r := ctx.git.repo
	if r == nil {
		return
	}
	if !a.online() {
		a.fail("%s", locales.NotConnectedTo(a.conn.Host))
		return
	}
	title, body := strings.TrimSpace(v.title), strings.TrimSpace(v.body)
	v.creating = true
	bg.Go(func() {
		defer recoverCrash()
		n, err := r.CreateIssue(title, body)
		a.post(func() {
			v.creating = false
			if err != nil {
				a.fail("%s", locales.GhCreateFailed(ghMessage(err)))
				return
			}
			v.number, v.title, v.body = n, "", ""
			a.tell(note{message: locales.GhCreated("#" + strconv.Itoa(n))})
			a.readIssue(v)
			a.rememberTabs()
			ctx.refreshGitHubNow()
		})
	})
}
