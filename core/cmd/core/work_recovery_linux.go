//go:build linux && !android

package main

import (
	"context"
	"fmt"
	"net"
	"os"

	"golang.org/x/sys/unix"
)

func workStateDirectory() (string, error) {
	return fmt.Sprintf("/var/lib/rainclash-helper-%d", os.Getuid()), nil
}

func openWorkJournal(path string) (*os.File, error) {
	fd, err := unix.Open(path, unix.O_RDONLY|unix.O_CLOEXEC|unix.O_NOFOLLOW|unix.O_NONBLOCK, 0)
	if err != nil {
		return nil, err
	}
	return os.NewFile(uintptr(fd), path), nil
}

func workHelperDial(ctx context.Context, _, _ string) (net.Conn, error) {
	uid := os.Getuid()
	conn, err := new(net.Dialer).DialContext(ctx, "unix", fmt.Sprintf("/run/rainclash-helper-%d/helper.sock", uid))
	if err == nil {
		if err = verifyProtectedWorkHelper(conn); err != nil {
			conn.Close()
			return nil, err
		}
	}
	return conn, err
}
