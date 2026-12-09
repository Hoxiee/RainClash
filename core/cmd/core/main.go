//go:build !android

package main

import (
	"core"
	"fmt"
	"os"
)

func run() error {
	address, cleanup, err := prepareDesktopStartup(os.Args[1:])
	if err != nil {
		return err
	}
	defer cleanup()
	if err := recoverDesktopWork(); err != nil {
		return fmt.Errorf("work recovery: %w", err)
	}
	go core.ExitOnTermination()
	core.StartServer(address)
	return nil
}

func main() {
	if err := run(); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
