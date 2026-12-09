//go:build android || (!linux && !windows)

package core

func workRecoveryAllows(CoreMethod) bool { return true }

func stopDesktopWork() {}
