package main

import (
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sync"
	"time"

	"github.com/egoist/mygo/plugins/terminal"

	"lidelle/internal/termpty"
	"lidelle/internal/termstatus"
)

// newObservedTerminal observes program reports before passing output to
// Ghostty. The same connection carries keyboard input and resize events.
func newObservedTerminal(opts terminal.Options, status *termstatus.Observer) (*terminal.Terminal, error) {
	if status == nil {
		return terminal.New(opts)
	}
	var process *terminalProcess
	if opts.Conn == nil {
		var err error
		process, err = openTerminalProcess(opts)
		if err != nil {
			return nil, err
		}
		opts.Conn = process
		opts.ShellIntegration = process.shellDir != ""
	}
	var t *terminal.Terminal
	ready := make(chan struct{})
	opts.Conn = &observedTerminalConn{
		ReadWriteCloser: opts.Conn, status: status, process: process,
		reply: func(data []byte) {
			<-ready
			if t != nil {
				t.Send(data)
			}
		},
		resume: func() {
			<-ready
			if t != nil {
				t.Feed([]byte(resetTerminalModes))
			}
		},
	}
	done := opts.OnExit
	notifyExit := !opts.NoExitMessage
	if process != nil {
		opts.NoExitMessage = true
	}
	opts.OnExit = func(code int) {
		<-ready
		if process != nil {
			code = process.exitCode()
			if notifyExit && t != nil && process.outputEnded() {
				msg := "[Process exited]"
				if code != 0 {
					msg = fmt.Sprintf("[Process exited with code %d]", code)
				}
				t.Feed([]byte("\r\n\x1b[0;2m" + msg + "\x1b[0m"))
			}
		}
		status.Ended()
		if done != nil {
			done(code)
		}
	}
	var err error
	t, err = terminal.New(opts)
	close(ready)
	if err != nil && process != nil {
		process.Close()
	}
	return t, err
}

type observedTerminalConn struct {
	io.ReadWriteCloser
	status  *termstatus.Observer
	process *terminalProcess
	reply   func([]byte)
	resume  func()
}

func (c *observedTerminalConn) Read(buf []byte) (int, error) {
	n, err := c.ReadWriteCloser.Read(buf)
	if n != 0 {
		if c.process != nil && c.process.shellResumed() {
			c.status.Ended()
			c.resume()
		}
		c.status.Observe(buf[:n], c.reply)
	}
	return n, err
}

func (c *observedTerminalConn) ResizePixels(cols, rows, cellW, cellH int) error {
	switch conn := c.ReadWriteCloser.(type) {
	case interface {
		ResizePixels(int, int, int, int) error
	}:
		return conn.ResizePixels(cols, rows, cellW, cellH)
	case interface{ Resize(int, int) error }:
		return conn.Resize(cols, rows)
	default:
		return nil
	}
}

func (c *observedTerminalConn) UseTheme(theme *terminal.Theme) error {
	if v, ok := c.ReadWriteCloser.(interface{ UseTheme(*terminal.Theme) error }); ok {
		return v.UseTheme(theme)
	}
	return nil
}

// terminalProcess launches at the view's first size, or at 80 by 24 if
// the terminal starts in a background tab.
type terminalProcess struct {
	mu         sync.Mutex
	ready      chan struct{}
	timer      *time.Timer
	opts       termpty.Options
	shellDir   string
	pty        *termpty.PTY
	started    bool
	closed     bool
	ended      bool
	err        error
	foreground int
}

// Reset modes a terminated foreground job might have left enabled.
const resetTerminalModes = "\x1b[?9;1000;1002;1003;1004;1005;1006;1015;1016l\x1b[=0;1u\x1b[>4;0m\x1b[?25h"

// shellResumed is called by the connection's single reader. It also
// detects shells that emit no OSC 133 prompt markers.
func (p *terminalProcess) shellResumed() bool {
	if p.pty == nil {
		return false
	}
	fg := p.pty.Foreground()
	if fg == 0 {
		return false
	}
	before := p.foreground
	p.foreground = fg
	return before != 0 && before != fg && fg == p.pty.Pid()
}

func openTerminalProcess(opts terminal.Options) (*terminalProcess, error) {
	path, args, err := terminalCommand(opts.Command)
	if err != nil {
		return nil, err
	}
	dir := opts.Dir
	if dir == "" {
		dir, _ = os.UserHomeDir()
	}
	p := &terminalProcess{ready: make(chan struct{}), opts: termpty.Options{
		Path: path, Args: args, Dir: dir, Env: terminalEnv(opts.Env),
	}}
	if opts.ShellIntegration && filepath.Base(path) == "zsh" {
		p.opts.Env, p.shellDir, err = terminalZshEnvironment(p.opts.Env)
		if err != nil {
			return nil, err
		}
	}
	p.timer = time.AfterFunc(500*time.Millisecond, func() { _ = p.ResizePixels(80, 24, 8, 16) })
	return p, nil
}

func (p *terminalProcess) ResizePixels(cols, rows, cellW, cellH int) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return os.ErrClosed
	}
	width, height := cols*cellW, rows*cellH
	if p.started {
		if p.pty != nil {
			return p.pty.Resize(cols, rows, width, height)
		}
		return p.err
	}
	p.started = true
	p.timer.Stop()
	p.opts.Cols, p.opts.Rows, p.opts.Width, p.opts.Height = cols, rows, width, height
	p.pty, p.err = termpty.Start(p.opts)
	close(p.ready)
	if p.pty != nil {
		go func(pty *termpty.PTY) {
			<-pty.Exited()
			// Let the reader drain output even when another process
			// inherited the slave end of the pseudo-terminal.
			time.AfterFunc(100*time.Millisecond, func() { _ = p.Close() })
		}(p.pty)
	}
	return p.err
}

func (p *terminalProcess) Read(buf []byte) (int, error) {
	<-p.ready
	if p.pty == nil {
		if p.err != nil {
			return copy(buf, "\x1b[31m"+p.err.Error()+"\x1b[0m"), p.err
		}
		return 0, io.EOF
	}
	n, err := p.pty.Read(buf)
	if err != nil {
		p.mu.Lock()
		p.ended = !p.closed
		p.mu.Unlock()
	}
	return n, err
}

func (p *terminalProcess) Write(buf []byte) (int, error) {
	<-p.ready
	if p.pty == nil {
		return 0, os.ErrClosed
	}
	return p.pty.Write(buf)
}

func (p *terminalProcess) Close() error {
	p.mu.Lock()
	if p.closed {
		p.mu.Unlock()
		return nil
	}
	p.closed = true
	p.timer.Stop()
	if !p.started {
		close(p.ready)
	}
	pty, shellDir := p.pty, p.shellDir
	p.mu.Unlock()
	if shellDir != "" {
		defer os.RemoveAll(shellDir)
	}
	if pty == nil {
		return nil
	}
	err := pty.Close()
	go func() {
		select {
		case <-pty.Exited():
		case <-time.After(2 * time.Second):
			_ = pty.Kill()
		}
	}()
	return err
}

func (p *terminalProcess) exitCode() int {
	<-p.ready
	if p.pty == nil {
		return -1
	}
	code, _ := p.pty.Wait()
	return code
}

func (p *terminalProcess) outputEnded() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.ended
}

func terminalCommand(command []string) (string, []string, error) {
	if len(command) != 0 {
		path, err := exec.LookPath(command[0])
		return path, command, err
	}
	if runtime.GOOS == "windows" {
		for _, name := range []string{"pwsh.exe", "powershell.exe", os.Getenv("COMSPEC"), "cmd.exe"} {
			if path, err := exec.LookPath(name); name != "" && err == nil {
				return path, []string{name}, nil
			}
		}
		return "", nil, errors.New("terminal: no shell found")
	}
	shell := os.Getenv("SHELL")
	if shell == "" {
		shell = "/bin/sh"
		if runtime.GOOS == "darwin" {
			shell = "/bin/zsh"
		}
	}
	return shell, []string{"-" + filepath.Base(shell)}, nil
}

func terminalEnv(extra []string) []string {
	env := []string{"TERM=xterm-256color", "COLORTERM=truecolor"}
	if runtime.GOOS != "windows" && os.Getenv("LANG") == "" && os.Getenv("LC_ALL") == "" && os.Getenv("LC_CTYPE") == "" {
		env = append(env, "LANG=en_US.UTF-8")
	}
	return append(append(os.Environ(), env...), extra...)
}
