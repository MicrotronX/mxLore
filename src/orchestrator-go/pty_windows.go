package main

import (
	"context"
	"fmt"
	"unsafe"

	"golang.org/x/sys/windows"
	"mxloreorchestrator/internal/conpty"
)

// winProc is a ConPTY process whose tree lives in a kill-on-close job object.
type winProc struct {
	pty *conpty.ConPty
	job windows.Handle // 0 when no job could be created
}

// startProcess starts spec in a pseudo console of cols x rows. A missing
// kill job is reported through logf; the process still runs.
func startProcess(spec launchSpec, cols, rows int, dir string, env []string, logf func(string, ...any)) (ptyProc, error) {
	commandLine, err := buildCommandLine(spec)
	if err != nil {
		return nil, err
	}
	p, err := conpty.Start(commandLine, conpty.ConPtyDimensions(cols, rows), conpty.ConPtyWorkDir(dir), conpty.ConPtyEnv(env))
	if err != nil {
		return nil, err
	}
	job, jobErr := newKillJob(p.Pid())
	if jobErr != nil {
		logf("no kill job, child processes may survive close: %v", jobErr)
	}
	return &winProc{pty: p, job: job}, nil
}

func (w *winProc) Read(b []byte) (int, error)  { return w.pty.Read(b) }
func (w *winProc) Write(b []byte) (int, error) { return w.pty.Write(b) }
func (w *winProc) Resize(cols, rows int) error { return w.pty.Resize(cols, rows) }

func (w *winProc) Wait(ctx context.Context) (int, error) {
	code, err := w.pty.Wait(ctx)
	return int(code), err
}

// Kill terminates the whole process tree.
func (w *winProc) Kill() {
	if w.job != 0 {
		windows.TerminateJobObject(w.job, 1)
	}
}

// Close releases the pseudo console and the job handle. Closing the job
// handle also ends members still alive (JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE).
func (w *winProc) Close() error {
	err := w.pty.Close()
	if w.job != 0 {
		windows.CloseHandle(w.job)
		w.job = 0
	}
	return err
}

// consoleMode names the pseudo console in use, for the startup log.
func consoleMode() string { return conpty.Mode }

// newKillJob puts pid into a job object that kills the whole process tree when
// closed, so closing a tab (or exiting the server) takes the tree down. On
// failure it returns 0 and the reason, so the caller can log it.
func newKillJob(pid int) (windows.Handle, error) {
	job, err := windows.CreateJobObject(nil, nil)
	if err != nil {
		return 0, fmt.Errorf("CreateJobObject: %w", err)
	}
	info := windows.JOBOBJECT_EXTENDED_LIMIT_INFORMATION{}
	info.BasicLimitInformation.LimitFlags = windows.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
	if _, err := windows.SetInformationJobObject(job, windows.JobObjectExtendedLimitInformation,
		uintptr(unsafe.Pointer(&info)), uint32(unsafe.Sizeof(info))); err != nil {
		windows.CloseHandle(job)
		return 0, fmt.Errorf("SetInformationJobObject: %w", err)
	}
	h, err := windows.OpenProcess(windows.PROCESS_SET_QUOTA|windows.PROCESS_TERMINATE, false, uint32(pid))
	if err != nil {
		windows.CloseHandle(job)
		return 0, fmt.Errorf("OpenProcess: %w", err)
	}
	defer windows.CloseHandle(h)
	if err := windows.AssignProcessToJobObject(job, h); err != nil {
		windows.CloseHandle(job)
		return 0, fmt.Errorf("AssignProcessToJobObject: %w", err)
	}
	return job, nil
}
