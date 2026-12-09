package main

import (
	"context"
	"encoding/binary"
	"errors"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"unsafe"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
)

func recoverProtectedWork() (bool, error) { return false, nil }

func workStateDirectory() (string, error) {
	directory, err := windows.KnownFolderPath(windows.FOLDERID_ProgramFiles, 0)
	if err != nil {
		return "", err
	}
	return filepath.Join(directory, "RainClash Service"), nil
}

func openWorkJournal(path string) (*os.File, error) {
	name, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return nil, err
	}
	handle, err := windows.CreateFile(name, windows.GENERIC_READ, windows.FILE_SHARE_READ|windows.FILE_SHARE_WRITE|windows.FILE_SHARE_DELETE, nil, windows.OPEN_EXISTING, windows.FILE_FLAG_OPEN_REPARSE_POINT, 0)
	if err != nil {
		return nil, err
	}
	var info windows.ByHandleFileInformation
	if err = windows.GetFileInformationByHandle(handle, &info); err != nil || info.FileAttributes&(windows.FILE_ATTRIBUTE_REPARSE_POINT|windows.FILE_ATTRIBUTE_DIRECTORY) != 0 {
		windows.CloseHandle(handle)
		return nil, errors.New("work journal must be a regular file")
	}
	return os.NewFile(uintptr(handle), path), nil
}

func workHelperDial(ctx context.Context, _, _ string) (net.Conn, error) {
	key, err := registry.OpenKey(registry.LOCAL_MACHINE, `SYSTEM\CurrentControlSet\Services\RainClashService\Runtime`, registry.QUERY_VALUE)
	if err != nil {
		return nil, err
	}
	defer key.Close()
	port, kind, err := key.GetIntegerValue("Port")
	if err != nil {
		return nil, err
	}
	if kind != registry.DWORD || port == 0 || port > 65535 {
		return nil, errors.New("invalid Helper service port")
	}
	connection, err := new(net.Dialer).DialContext(ctx, "tcp4", net.JoinHostPort("127.0.0.1", strconv.FormatUint(port, 10)))
	if err != nil {
		return nil, err
	}
	if err := verifyWindowsWorkHelper(connection); err != nil {
		connection.Close()
		return nil, err
	}
	return connection, nil
}

func verifyWindowsWorkHelper(connection net.Conn) error {
	pid, err := windowsTCPServerPID(connection)
	if err != nil {
		return err
	}
	manager, err := windows.OpenSCManager(nil, nil, windows.SC_MANAGER_CONNECT)
	if err != nil {
		return err
	}
	defer windows.CloseServiceHandle(manager)
	name, _ := windows.UTF16PtrFromString("RainClashService")
	service, err := windows.OpenService(manager, name, windows.SERVICE_QUERY_STATUS)
	if err != nil {
		return err
	}
	defer windows.CloseServiceHandle(service)
	var status windows.SERVICE_STATUS_PROCESS
	var needed uint32
	if err := windows.QueryServiceStatusEx(service, windows.SC_STATUS_PROCESS_INFO, (*byte)(unsafe.Pointer(&status)), uint32(unsafe.Sizeof(status)), &needed); err != nil {
		return err
	}
	if status.CurrentState != windows.SERVICE_RUNNING || status.ProcessId == 0 || status.ProcessId != pid {
		return errors.New("work Helper connection does not belong to the running service")
	}
	process, err := windows.OpenProcess(windows.PROCESS_QUERY_LIMITED_INFORMATION|windows.SYNCHRONIZE, false, pid)
	if err != nil {
		return err
	}
	defer windows.CloseHandle(process)
	created, err := windowsProcessCreated(process)
	if err != nil {
		return err
	}
	return verifyWindowsProcess(process, pid, created, "S-1-5-18")
}

var workTCPTable = windows.NewLazySystemDLL("iphlpapi.dll").NewProc("GetExtendedTcpTable")

const (
	workTCPOwnerPIDAll = 5
	workTCPEstablished = 5
	workTCPRowWords    = 6
)

func windowsTCPServerPID(connection net.Conn) (uint32, error) {
	local, localOK := connection.LocalAddr().(*net.TCPAddr)
	remote, remoteOK := connection.RemoteAddr().(*net.TCPAddr)
	if !localOK || !remoteOK || !local.IP.IsLoopback() || !remote.IP.IsLoopback() {
		return 0, errors.New("work Helper must use a local TCP connection")
	}
	var size uint32
	for range 5 {
		if size > 8<<20 {
			return 0, errors.New("work Helper TCP table exceeds limit")
		}
		buffer := make([]uint32, (size+3)/4)
		var pointer uintptr
		if len(buffer) != 0 {
			pointer = uintptr(unsafe.Pointer(&buffer[0]))
		}
		status, _, _ := workTCPTable.Call(pointer, uintptr(unsafe.Pointer(&size)), 0, windows.AF_INET, workTCPOwnerPIDAll, 0)
		if windows.Errno(status) == windows.ERROR_INSUFFICIENT_BUFFER {
			continue
		}
		if status != 0 {
			return 0, windows.Errno(status)
		}
		if len(buffer) == 0 || uint64(buffer[0])*workTCPRowWords+1 > uint64(len(buffer)) {
			return 0, errors.New("invalid work Helper TCP table")
		}
		for i := uint32(0); i < buffer[0]; i++ {
			row := buffer[1+i*workTCPRowWords : 1+(i+1)*workTCPRowWords]
			var localIP, remoteIP [4]byte
			binary.LittleEndian.PutUint32(localIP[:], row[1])
			binary.LittleEndian.PutUint32(remoteIP[:], row[3])
			localPort := int(row[2]&0xff)<<8 | int(row[2]>>8&0xff)
			remotePort := int(row[4]&0xff)<<8 | int(row[4]>>8&0xff)
			if row[0] == workTCPEstablished && net.IP(localIP[:]).Equal(remote.IP) && localPort == remote.Port && net.IP(remoteIP[:]).Equal(local.IP) && remotePort == local.Port && row[5] != 0 {
				return row[5], nil
			}
		}
		return 0, errors.New("work Helper TCP peer identity is unavailable")
	}
	return 0, errors.New("work Helper TCP table kept changing")
}
