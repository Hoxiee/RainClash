//go:build !linux

package main

func procRSS() uint64 { return 0 }

func procCPU() (user, sys float64, ok bool) { return 0, 0, false }
