package extensions

// Subprocess sockets cannot use Core's transport barrier; pause them before armed.
func (m *Manager) PauseNetwork(paused bool) {
	m.networkPauseMu.Lock()
	defer m.networkPauseMu.Unlock()
	m.networkMu.Lock()
	m.networkPaused.Store(paused)
	m.networkMu.Unlock()
	if !paused {
		return
	}
	m.mu.Lock()
	for _, n := range m.nodes {
		m.stopLocked(n, errWorkProtection.Error())
		m.removeLocked(n)
	}
	egress := m.egress
	m.egress = nil
	m.mu.Unlock()
	m.starts.Wait()
	if egress != nil {
		egress.close()
	}
}

func (m *Manager) HasSubprocessHistory() bool { return m.subprocessHistory.Load() }
