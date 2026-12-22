package main

import (
	"time"

	"golang.org/x/sys/unix"
)

// bootTime is when macOS last started (sysctl kern.boottime). Without a
// readable value it returns the zero time, which is never after a shutdown
// marker, so an unreadable boot time never blocks the restore.
func bootTime() time.Time {
	tv, err := unix.SysctlTimeval("kern.boottime")
	if err != nil {
		return time.Time{}
	}
	return time.Unix(int64(tv.Sec), int64(tv.Usec)*1000)
}
