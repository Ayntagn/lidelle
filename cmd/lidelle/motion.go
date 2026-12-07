package main

import (
	"math"
	"time"

	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
)

// Lidelle's motion, in one place. Every animation in the UI takes its
// length from one of these, so that what moves alike moves alike;
// TestMotionUsesTokens fails on a length written out elsewhere.
//
// What a person does a hundred times a day does not move: a key that
// opens a dialog shows it at once (keyedOpen), and the choice in a list
// moves with the keys. Motion is for what the pointer did, for where a
// thing came from, and for a state that changed on its own.
const (
	// motionTap is a mark that comes and goes with the pointer, as a
	// tab's cross.
	motionTap = 100 * time.Millisecond
	// motionHover is a color that follows the pointer or the keyboard:
	// a hover, a focus ring, a mark.
	motionHover = 120 * time.Millisecond
	// motionShow is a box or a row that comes in or goes, or a value
	// that glides: long enough to see where it came from, short enough
	// never to wait for.
	motionShow = 150 * time.Millisecond
	// motionLeave is a row that goes, as a session a reading dropped:
	// shorter than motionShow, which it came in over, as going out is.
	motionLeave = 110 * time.Millisecond
	// motionMove is a thing that moves across the screen to its new
	// place, as a scroll to a change or a chip's thumb, and the theme's
	// colors as they fade to another.
	motionMove = 200 * time.Millisecond
	// motionEnter is a page's blocks coming in once, as the welcome page
	// shows: the longest, and only for what shows rarely.
	motionEnter = 240 * time.Millisecond
)

// motionSpin is how long a ring that turns while something runs takes to
// turn once, as the checks of a pull request that run, and the shapes of
// what loads to pulse once; spinRate is how many times a second they are
// painted, which looks as smooth at their size.
const (
	motionSpin = 1200 * time.Millisecond
	spinRate   = 30
)

// motionGlow is how long a row that a link brought into view glows, as
// a preference the settings window jumps to: it fades back as it is seen,
// slow enough to find it by.
const motionGlow = 1600 * time.Millisecond

// readingShows is how long a file is read before its tab says so: one
// read sooner, as most are, shows no spinner that flickers.
const readingShows = 300 * time.Millisecond

// hoverDwell is how long the pointer rests on a name in the editor before
// its hover card is asked for: the pointer passing over the text asks for
// none, and one that stops there does not wait long.
const hoverDwell = 500 * time.Millisecond

// keyedWithin is how soon after a key ran a binding a dialog that opens
// counts as opened by it.
const keyedWithin = 100 * time.Millisecond

// keyedOpen reports whether what opens now was opened by a key: a
// binding ran in the last few frames. It shows at once then, as a key
// wants to type in it straight away; opened with the pointer, it fades in.
func (a *app) keyedOpen() bool {
	c := ui.Current()
	return !a.keyedAt.IsZero() && c.Now().Sub(a.keyedAt) <= keyedWithin
}

// showIn is the sequence of what comes in as it shows: from 0 to 1 over
// motionShow, easing out; or at 1 at once, as for a dialog a key opened.
func showIn(now bool) []ui.Keyframe {
	if now {
		return []ui.Keyframe{{Value: 1}, {At: time.Nanosecond, Value: 1}}
	}
	return []ui.Keyframe{{Value: 0}, {At: motionShow, Value: 1, Ease: ui.EaseOut}}
}

// popIn is how a box over an editor comes in, as find's: it fades in,
// from a little above where it settles, and goes back up as it fades out.
// Only its colors follow it after.
var popIn = s.Of(ui.Animate(&ui.Transition{Animation: motionAnimation(motionShow), Colors: true}),
	s.Enter(s.Y(-6), s.Opacity(0)), s.Exit(s.Y(-4), s.Opacity(0)))

// barIn is how a line that floats at the foot of a pane comes in, as the
// GitHub view's that it could not be read: it rises a little as it fades
// in, and sinks back as it fades out.
var barIn = s.Of(ui.Animate(&ui.Transition{Animation: motionAnimation(motionShow), Colors: true}),
	s.Enter(s.Y(6), s.Opacity(0)), s.Exit(s.Y(4), s.Opacity(0)))

// hoverFade is how a button's background follows the pointer: it fades
// in and out rather than blinks.
var hoverFade = ui.Animate(&ui.Transition{Colors: true, Animation: motionAnimation(motionHover)})

// revealFade is hoverFade for a small button that shows only while the
// pointer is over its row, as the actions of a group of changes: it fades
// in and out too, rather than pops.
var revealFade = s.Of(hoverFade, s.Enter(s.Opacity(0)), s.Exit(s.Opacity(0)))

// tabMotion is how a tab moves along its strip: it grows in as it opens,
// folds away as it closes, and the others slide to their places.
var tabMotion = s.Of(ui.Animate(&ui.Transition{Animation: motionAnimation(motionShow), Position: true, Size: true}),
	s.Enter(s.Width(0), s.Opacity(0)), s.Exit(s.Width(0), s.Opacity(0)))

// wordIn is how a word that comes into a line takes its place, as the
// state of a session that starts to run before its agent: it opens its
// width as it fades in, and closes it as it fades out. slideAlong moves
// the words after it over in step.
var (
	wordIn     = tabMotion
	slideAlong = ui.Animate(&ui.Transition{Animation: motionAnimation(motionShow), Position: true})
)

// crumbIn is how a crumb that comes into the breadcrumbs takes its
// place, as a heading the reader comes into: it opens its width as it
// fades in, and slides along as those before it change. One that goes
// goes at once, as fading out where another comes in would blur both.
var crumbIn = s.Of(slideAlong, s.Enter(s.Width(0), s.Opacity(0)))

// dotPop is how a small mark comes and goes, as the dot of a tab's
// unsaved changes: it grows from half its size and shrinks back.
var dotPop = s.Of(ui.Animate(&ui.Transition{Animation: ui.Snappy}),
	s.Enter(s.Scale(0.5), s.Opacity(0)), s.Exit(s.Scale(0.5), s.Opacity(0)))

// pickMark marks the row chosen in a list, first in the row's children.
// It moves at once with the keys that move the choice.
func (a *app) pickMark(on bool) {
	if !on {
		return
	}

	ui.Box().Key("pick-mark").Style(s.Position(s.Absolute), s.Left(0), s.Right(0), s.Top(0), s.Bottom(0), s.Radius(6), s.Background(a.pal.active)).PassThrough(true)
}

// riseIn brings a block of a page in as the page shows: it fades in from
// a little below, after delay, so that blocks delayed more follow.
func riseIn(e ui.Element, delay time.Duration) ui.Element {
	return enterFrom(e, 8, motionEnter, delay)
}

// fadePage brings a page in as it is chosen, as a section of the
// settings: it fades in, without moving.
func fadePage(e ui.Element) ui.Element {
	return e.Style(ui.LiveOpacity(ui.Keyframes(showIn(false))))
}

// fadeIn brings a pane in as it shows, as the sidebar or the panel does
// once toggled on: it fades in. Its motion starts the first time it is
// built, so it plays again each time the pane comes back.
func fadeIn(e ui.Element) ui.Element {
	return e.Style(ui.LiveOpacity(ui.Keyframes(showIn(false))))
}

// dropIn brings a box that floats from what opened it in, as a popover
// or a tip: it fades in, from dy above where it settles (below, for a
// negative dy), as popIn does for a box in a parent that was there.
func dropIn(e ui.Element, dy float32) ui.Element {
	return enterFrom(e, -dy, motionShow, 0)
}

func motionAnimation(d time.Duration) ui.Animation {
	return ui.Animation{Duration: d, Ease: ui.EaseOut}
}

func enterFrom(e ui.Element, y float32, duration, delay time.Duration) ui.Element {
	opts := ui.KeyframeOptions{Delay: delay}
	opacity := ui.Keyframes([]ui.Keyframe{{Value: 0}, {At: duration, Value: 1, Ease: ui.EaseOut}}, opts)
	move := ui.Keyframes([]ui.Keyframe{{Value: y}, {At: duration, Value: 0, Ease: ui.EaseOut}}, opts)
	return e.Style(ui.LiveOpacity(opacity), ui.LivePose(ui.AnimatedPose{Y: move}))
}

// appearing follows the rows of a list by their keys, so that a row new
// to it comes in rather than pops, as those of a group just opened: the
// rows the list had when last noted, and when each that came since did.
type appearing struct {
	had map[string]bool
	at  map[string]time.Time
}

// note takes the rows of the list at now, keys giving each one's: one it
// did not have comes. A first note, one after none, or a fresh one, as
// for the list showing other rows, takes them as they are.
func (ap *appearing) note(n int, key func(int) string, now time.Time, fresh bool) {
	first := len(ap.had) == 0 || fresh
	if ap.had == nil {
		ap.had, ap.at = map[string]bool{}, map[string]time.Time{}
	}
	for k, at := range ap.at {
		if first || now.Sub(at) >= motionShow {
			delete(ap.at, k)
		}
	}
	if !first {
		for i := range n {
			if k := key(i); !ap.had[k] {
				ap.at[k] = now
			}
		}
	}
	clear(ap.had)
	for i := range n {
		ap.had[key(i)] = true
	}
}

// shown returns how far in the row of key is at now, from 0, as it
// comes, to 1.
func (ap *appearing) shown(key string, now time.Time) float32 {
	at, ok := ap.at[key]
	if !ok {
		return 1
	}
	return ui.EaseOut(min(float32(now.Sub(at))/float32(motionShow), 1))
}

// resume has the row of key, which comes again as it was going, come on
// from k, how far in it shows at now, rather than from nothing.
func (ap *appearing) resume(key string, k float32, now time.Time) {
	if _, ok := ap.at[key]; !ok || k <= 0 {
		return
	}
	if k >= 1 {
		delete(ap.at, key)
		return
	}
	// The inverse of EaseOut, 1-(1-t)³.
	t := 1 - math.Cbrt(float64(1-k))
	ap.at[key] = now.Add(-time.Duration(t * float64(motionShow)))
}

// chevron is the arrow of what folds: it points to the side while
// closed, and turns down as it opens.
func chevron(open bool) ui.Element {
	turn := float32(0)
	if open {
		turn = 90
	}

	return ui.Icon(iconChevronRight()).Key("chevron").Style(s.Rotate(turn), ui.Animate(&ui.Transition{Animation: ui.Snappy}))
}

// pressPose sinks a button a little as it is held down, as a key does.
func pressPose(b ui.Element) {
	b.Style(s.Pressed(s.Scale(0.96)), ui.Animate(&ui.Transition{Animation: ui.Snappy}))
}

// shakeFor is how long a box shakes its head, as a password field of the
// Mac does at a wrong password.
const shakeFor = 360 * time.Millisecond

// shake moves a box side to side for a moment from at, as it finds
// nothing for the Return pressed in it, and settles where it was. A box
// shaken long ago, or never, stays put; with less motion, it does too.
func shake(e ui.Element, at time.Time) ui.Element {
	c := ui.Current()
	since := c.Now().Sub(at)
	if at.IsZero() || since < 0 || since >= shakeFor || c.Preferences().ReduceMotion {
		return e
	}
	return e.Style(ui.LivePose(ui.AnimatedPose{X: ui.Keyframes(shakeFrames(since))}))
}

func shakeFrames(since time.Duration) []ui.Keyframe {
	const steps = 12
	frames := make([]ui.Keyframe, steps+1)
	for i := range frames {
		when := since + (shakeFor-since)*time.Duration(i)/steps
		t := float64(when) / float64(shakeFor)
		frames[i] = ui.Keyframe{At: when - since, Value: float32(7 * (1 - t) * math.Sin(t*6*math.Pi))}
	}
	return frames
}

// popUp brings the badge of an empty view in as the view shows: it grows
// from a little smaller to its size, and fades in.
func popUp(e ui.Element) ui.Element {
	opacity := ui.Keyframes([]ui.Keyframe{{Value: 0}, {At: motionEnter, Value: 1, Ease: ui.EaseOut}})
	scale := ui.Keyframes([]ui.Keyframe{{Value: 0.92}, {At: motionEnter, Value: 1, Ease: ui.EaseOut}})
	return e.Style(ui.LiveOpacity(opacity), ui.LivePose(ui.AnimatedPose{Scale: scale}))
}

// fieldFocus is how a field's border follows the keyboard: the accent
// fades in as the field takes it, and out as it leaves.
var fieldFocus = hoverFade

// spinRing is a ring size across, of col, with an arc of it that turns
// once each motionSpin while something runs, as the checks of a pull
// request that run. It is painted again without the view being built,
// and only while it shows.
func spinRing(key any, size float32, col s.Color) ui.Element {
	return ui.Box().Key(key).Style(s.Width(size), s.Height(size), s.NoShrink(true)).Draw(func(pt *ui.Painter, b ui.Rect) {
		pt.RepaintAfter(time.Second / spinRate)
		const width, arc, steps = 1.5, 0.3, 12
		cx, cy, r := b.X+b.W/2, b.Y+b.H/2, b.W/2-width/2-0.5
		var track ui.Path
		track.Circle(cx, cy, r)
		pt.StrokePath(&track, width, col.Alpha(0.25))
		turn := float64(pt.Now().UnixNano()%int64(motionSpin)) / float64(motionSpin)
		var path ui.Path
		for i := range steps + 1 {
			t := 2*math.Pi*(turn+arc*float64(i)/steps) - math.Pi/2
			x, y := cx+r*float32(math.Cos(t)), cy+r*float32(math.Sin(t))
			if i == 0 {
				path.MoveTo(x, y)
			} else {
				path.LineTo(x, y)
			}
		}
		pt.StrokePath(&path, width, col)
	})
}

// pulseShape paints e as a shape of what loads, in col, the k-th from the
// top: it brightens and dims once each motionSpin while it shows, each a
// little after the one above, so that a wave runs down them. It is painted
// again without the view being built; with less motion, it stays still.
func pulseShape(e ui.Element, col s.Color, radius float32, k int, reduce bool) ui.Element {
	return e.Draw(func(pt *ui.Painter, b ui.Rect) {
		glow := float32(1)
		if !reduce {
			pt.RepaintAfter(time.Second / spinRate)
			turn := float64(pt.Now().UnixNano()%int64(motionSpin))/float64(motionSpin) - 0.06*float64(k)
			glow += 0.8 * float32(0.5-0.5*math.Cos(2*math.Pi*turn))
		}
		pt.Fill(b, col.Alpha(glow), radius)
	})
}
