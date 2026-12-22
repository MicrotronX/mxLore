package main

import (
	"context"
	"os"
	"os/exec"
	"sync"
	"syscall"

	"github.com/creack/pty"
	"golang.org/x/sys/unix"
)

// unixProc is a login shell on a pseudo terminal. The shell is a session
// leader (setsid), so its process group id equals its pid; kill(-pgid) reaches
// the processes that stayed in that group (see Kill for the others).
type unixProc struct {
	cmd       *exec.Cmd
	f         *os.File // pty master
	pgid      int
	done      chan struct{}
	code      int
	closeOnce sync.Once
	closeErr  error
}

func winsize(cols, rows int) *pty.Winsize {
	clamp := func(v int) uint16 {
		if v < 1 {
			return 1
		}
		if v > 0xFFFF {
			return 0xFFFF
		}
		return uint16(v)
	}
	return &pty.Winsize{Cols: clamp(cols), Rows: clamp(rows)}
}

// startProcess starts spec in the user's login shell on a pseudo terminal of
// cols x rows. pty.StartWithSize runs the child in a new session with the pty
// as controlling terminal (SysProcAttr.Setsid and Setctty).
func startProcess(spec launchSpec, cols, rows int, dir string, env []string, logf func(string, ...any)) (ptyProc, error) {
	sh := userShell()
	cmd := exec.Command(sh, shellArgs(sh, spec)...)
	cmd.Dir = dir
	cmd.Env = env
	f, err := pty.StartWithSize(cmd, winsize(cols, rows))
	if err != nil {
		return nil, err
	}
	p := &unixProc{cmd: cmd, f: f, pgid: cmd.Process.Pid, done: make(chan struct{})}
	go func() {
		cmd.Wait() // reaps the shell; the exit status is read from ProcessState
		p.code = exitCode(cmd.ProcessState)
		close(p.done)
	}()
	return p, nil
}

// exitCode follows the shell convention: 128+signal for a killed process.
func exitCode(ps *os.ProcessState) int {
	if ps == nil {
		return -1
	}
	if ws, ok := ps.Sys().(syscall.WaitStatus); ok && ws.Signaled() {
		return 128 + int(ws.Signal())
	}
	return ps.ExitCode()
}

func (p *unixProc) Read(b []byte) (int, error)  { return p.f.Read(b) }
func (p *unixProc) Write(b []byte) (int, error) { return p.f.Write(b) }
func (p *unixProc) Resize(cols, rows int) error { return pty.Setsize(p.f, winsize(cols, rows)) }

func (p *unixProc) Wait(ctx context.Context) (int, error) {
	select {
	case <-p.done:
		return p.code, nil
	case <-ctx.Done():
		return -1, ctx.Err()
	}
}

// foregroundPgid returns the foreground process group of the pty (ioctl
// TIOCGPGRP, tty(4)), or 0 if it cannot be read.
func (p *unixProc) foregroundPgid() int {
	rc, err := p.f.SyscallConn()
	if err != nil {
		return 0
	}
	pg := 0
	rc.Control(func(fd uintptr) {
		if v, err := unix.IoctlGetInt(int(fd), unix.TIOCGPGRP); err == nil {
			pg = v
		}
	})
	return pg
}

// Kill sends SIGKILL to the shell's process group and to the foreground
// process group of the pty. An interactive shell has job control, so a command
// it runs (such as the claude CLI) sits in a process group of its own, which
// kill(-pgid) of the shell does not reach. Background jobs of the shell in
// further groups are not signalled: nothing here ends them.
func (p *unixProc) Kill() {
	fg := p.foregroundPgid()
	syscall.Kill(-p.pgid, syscall.SIGKILL)
	if fg > 1 && fg != p.pgid {
		syscall.Kill(-fg, syscall.SIGKILL)
	}
}

// Close ends what is left of the group and closes the pty master.
func (p *unixProc) Close() error {
	p.closeOnce.Do(func() {
		p.Kill()
		p.closeErr = p.f.Close()
	})
	return p.closeErr
}

// consoleMode names the terminal back end, for the startup log.
func consoleMode() string { return "pty" }
