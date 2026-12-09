package main

import (
	"net"
	"os"
	"testing"
)

func TestWorkHelperAuthenticatesTheTCPServer(t *testing.T) {
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	client, err := net.Dial("tcp4", listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	server, err := listener.Accept()
	if err != nil {
		t.Fatal(err)
	}
	defer server.Close()
	pid, err := windowsTCPServerPID(client)
	if err != nil || pid != uint32(os.Getpid()) {
		t.Fatalf("TCP server PID: %d, %v", pid, err)
	}
	if err := verifyWindowsWorkHelper(client); err == nil {
		t.Fatal("an arbitrary loopback process impersonated the Helper")
	}
}
