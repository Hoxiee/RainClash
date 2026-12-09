//go:build (linux && !android) || windows

package core

import (
	"context"
	"sync/atomic"
	"time"

	"core/workpolicy"
)

var workBarrier = &workpolicy.Barrier{}
var recoveryStatus atomic.Pointer[workpolicy.HostStatus]
var workStatus atomic.Pointer[workpolicy.Status]
var workHostStatus atomic.Pointer[workpolicy.HostStatus]

func RestoreDesktopWork(status *workpolicy.HostStatus) error {
	if status == nil || status.Journal == nil || !status.Persisted {
		return workpolicy.ErrRefused
	}
	if err := workBarrier.Restore(*status.Journal); err != nil {
		return err
	}
	extensionManager.PauseNetwork(true)
	recoveryStatus.Store(status)
	workHostStatus.Store(status)
	report := workBarrier.Status()
	workStatus.Store(&report)
	return nil
}

func init() {
	registerMethod("workPolicyStatus", withoutArguments(func() any {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		return currentWorkReport(ctx)
	}))
}

func workRecoveryAllows(method CoreMethod) bool {
	switch method {
	case "workPolicyStatus", "workPolicyPrepare", "workPolicySubmit", getCoreInfoMethod, getIsInitMethod, shutdownMethod:
		return true
	default:
		return recoveryStatus.Load() == nil || workBarrier.Active()
	}
}
