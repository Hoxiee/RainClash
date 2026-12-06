package extensions

import (
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"time"
)

const (
	verifiedMarker       = ".verified"
	unverifiedMarker     = ".unverified"
	maxExtensionArtifact = 128 << 20
)

type InstallArgs struct {
	ID string `json:"id"`
}

type ExtensionIDArgs struct {
	ID string `json:"id"`
}

type LocalInstallArgs struct {
	Path string `json:"path"`
}

func (m *Manager) Install(id string) (Installed, error) {
	m.operationMu.Lock()
	defer m.operationMu.Unlock()
	if !validID.MatchString(id) {
		return Installed{}, fmt.Errorf("invalid extension id %q", id)
	}
	if m.cfg.Home() == "" {
		return Installed{}, errors.New("Core home is not set")
	}
	if err := ensureExtensionsRoot(m.cfg.Home()); err != nil {
		return Installed{}, err
	}
	if runtime.GOOS == "android" {
		return Installed{}, errors.New("Android extension installation is not implemented")
	}
	if len(m.cfg.CatalogKey) != ed25519.PublicKeySize {
		return Installed{}, errors.New("extension catalog key is not configured")
	}
	entries, err := readSignedCatalog(m.cfg.Home(), m.cfg.CatalogKey)
	if err != nil {
		return Installed{}, err
	}
	entry, err := bestCatalogEntry(entries, id)
	if err != nil {
		return Installed{}, err
	}
	if inst, findErr := findInstallation(m.cfg.Home(), id); findErr == nil && inst.Version == entry.Version {
		if !inst.verified {
			return Installed{}, fmt.Errorf("extension %s %s is already installed unverified; remove it first", id, entry.Version)
		}
		return m.installedEntry(id)
	}
	artifact, err := artifactFor(entry)
	if err != nil {
		return Installed{}, err
	}
	if m.cfg.CatalogURL == "" {
		return Installed{}, errors.New("extension catalog URL is not configured")
	}
	archive, err := m.download(artifact)
	if err != nil {
		return Installed{}, err
	}
	defer os.Remove(archive)

	staging, err := os.MkdirTemp(extensionsRoot(m.cfg.Home()), ".install-*")
	if err != nil {
		return Installed{}, err
	}
	defer os.RemoveAll(staging)
	if err := extractArchive(archive, staging); err != nil {
		return Installed{}, err
	}
	manifest, err := validateStaged(staging, entry)
	if err != nil {
		return Installed{}, err
	}
	inst, err := installStaged(m.cfg.Home(), staging, manifest, true)
	if err != nil {
		return Installed{}, err
	}
	if err := m.verifyInstalled(inst); err != nil {
		return Installed{}, err
	}
	return m.installedEntry(id)
}

func (m *Manager) InstallLocal(path string) (Installed, error) {
	m.operationMu.Lock()
	defer m.operationMu.Unlock()
	if m.cfg.Home() == "" {
		return Installed{}, errors.New("Core home is not set")
	}
	if runtime.GOOS == "android" {
		return Installed{}, errors.New("Android extension installation is not implemented")
	}
	if err := ensureExtensionsRoot(m.cfg.Home()); err != nil {
		return Installed{}, err
	}
	staging, err := os.MkdirTemp(extensionsRoot(m.cfg.Home()), ".install-*")
	if err != nil {
		return Installed{}, err
	}
	defer os.RemoveAll(staging)
	if err := extractArchive(path, staging); err != nil {
		return Installed{}, err
	}
	manifest, err := validateStaged(staging, CatalogEntry{})
	if err != nil {
		return Installed{}, err
	}
	inst, err := installStaged(m.cfg.Home(), staging, manifest, false)
	if err != nil {
		return Installed{}, err
	}
	if err := m.verifyInstalled(inst); err != nil {
		return Installed{}, err
	}
	return m.installedEntry(manifest.ID)
}

func (m *Manager) Remove(id string) error {
	if !validID.MatchString(id) {
		return fmt.Errorf("invalid extension id %q", id)
	}
	if m.cfg.Home() == "" {
		return errors.New("Core home is not set")
	}
	m.operationMu.Lock()
	defer m.operationMu.Unlock()
	m.mu.Lock()
	m.busy[id] = true
	var waiting []*process
	var runs []<-chan struct{}
	for _, n := range m.nodes {
		if n.id == id {
			if n.proc != nil {
				waiting = append(waiting, n.proc)
			}
			if n.done != nil {
				runs = append(runs, n.done)
			}
			m.stopLocked(n, "extension removed")
			m.removeLocked(n)
		}
	}
	m.mu.Unlock()
	defer func() {
		m.mu.Lock()
		delete(m.busy, id)
		m.mu.Unlock()
	}()
	deadline := time.NewTimer(m.cfg.StopGrace + time.Second)
	defer deadline.Stop()
	for _, done := range runs {
		select {
		case <-done:
		case <-deadline.C:
			return errors.New("extension start did not finish")
		}
	}
	for _, p := range waiting {
		select {
		case <-p.exited:
		case <-deadline.C:
			p.kill()
			return errors.New("extension processes did not stop")
		}
	}
	return os.RemoveAll(filepath.Join(extensionsRoot(m.cfg.Home()), id))
}

func (m *Manager) installedEntry(id string) (Installed, error) {
	for _, entry := range m.List() {
		if entry.ID == id {
			return entry, nil
		}
	}
	return Installed{}, fmt.Errorf("extension %s is not installed", id)
}

func bestCatalogEntry(entries []CatalogEntry, id string) (CatalogEntry, error) {
	var best *CatalogEntry
	for i := range entries {
		entry := &entries[i]
		if entry.ID != id || !slices.Contains(entry.Protocol, ProtocolVersion) {
			continue
		}
		if best == nil || compareVersions(entry.Version, best.Version) > 0 {
			best = entry
		}
	}
	if best == nil {
		return CatalogEntry{}, fmt.Errorf("extension %s is not available for protocol %d", id, ProtocolVersion)
	}
	return *best, nil
}

func artifactFor(entry CatalogEntry) (Artifact, error) {
	target := runtime.GOOS + "-" + runtime.GOARCH
	for _, artifact := range entry.Artifacts {
		if artifact.Target == target {
			if artifact.URL == "" || len(artifact.SHA256) != sha256.Size*2 || artifact.Size <= 0 {
				return Artifact{}, fmt.Errorf("extension %s artifact %s is incomplete", entry.ID, target)
			}
			return artifact, nil
		}
	}
	return Artifact{}, fmt.Errorf("extension %s has no artifact for %s", entry.ID, target)
}

func (m *Manager) download(artifact Artifact) (string, error) {
	base, err := url.Parse(m.cfg.CatalogURL)
	if err != nil {
		return "", err
	}
	if !strings.HasSuffix(base.Path, "/") {
		base.Path += "/"
	}
	reference, err := url.Parse(artifact.URL)
	if err != nil {
		return "", err
	}
	address := base.ResolveReference(reference).String()
	response, err := m.cfg.HTTPClient.Get(address)
	if err != nil {
		return "", err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return "", fmt.Errorf("download %s: HTTP %d", artifact.Target, response.StatusCode)
	}
	file, err := os.CreateTemp(extensionsRoot(m.cfg.Home()), ".download-*")
	if err != nil {
		return "", err
	}
	path := file.Name()
	success := false
	defer func() {
		if !success {
			_ = file.Close()
			_ = os.Remove(path)
		}
	}()
	if err := file.Chmod(0o600); err != nil {
		return "", err
	}
	hash := sha256.New()
	written, err := io.Copy(io.MultiWriter(file, hash), io.LimitReader(response.Body, maxExtensionArtifact+1))
	if err != nil {
		return "", err
	}
	if written != artifact.Size || written > maxExtensionArtifact {
		return "", fmt.Errorf("extension %s artifact size %d, expected %d", artifact.Target, written, artifact.Size)
	}
	if err := file.Close(); err != nil {
		return "", err
	}
	if !strings.EqualFold(hex.EncodeToString(hash.Sum(nil)), artifact.SHA256) {
		return "", errors.New("extension artifact hash does not match the catalog")
	}
	success = true
	return path, nil
}

func ensureExtensionsRoot(home string) error {
	root := extensionsRoot(home)
	info, err := os.Lstat(root)
	if errors.Is(err, os.ErrNotExist) {
		return os.MkdirAll(root, 0o700)
	}
	if err != nil {
		return err
	}
	if !info.IsDir() || info.Mode()&os.ModeSymlink != 0 {
		return fmt.Errorf("%s is not a directory", root)
	}
	return nil
}

func validateStaged(dir string, entry CatalogEntry) (Manifest, error) {
	manifest, err := readManifest(dir)
	if err != nil {
		return Manifest{}, err
	}
	if entry.ID != "" && manifest.ID != entry.ID {
		return Manifest{}, fmt.Errorf("manifest id %q does not match catalog id %q", manifest.ID, entry.ID)
	}
	if entry.Version != "" && manifest.Version != entry.Version {
		return Manifest{}, fmt.Errorf("manifest version %q does not match catalog version %q", manifest.Version, entry.Version)
	}
	if !validVersion.MatchString(manifest.Version) {
		return Manifest{}, fmt.Errorf("invalid extension version %q", manifest.Version)
	}
	if !slices.Contains(manifest.Protocol, ProtocolVersion) {
		return Manifest{}, fmt.Errorf("manifest protocol %v does not include %d", manifest.Protocol, ProtocolVersion)
	}
	inst := installation{Manifest: manifest, dir: dir}
	if err := verifyExecutable(inst); err != nil {
		return Manifest{}, err
	}
	return manifest, nil
}

func installStaged(home, staging string, manifest Manifest, verified bool) (installation, error) {
	parent := filepath.Join(extensionsRoot(home), manifest.ID)
	if err := os.MkdirAll(parent, 0o700); err != nil {
		return installation{}, err
	}
	target := filepath.Join(parent, manifest.Version)
	if _, err := os.Lstat(target); err == nil {
		existing, readErr := readManifest(target)
		if readErr != nil || existing.ID != manifest.ID || existing.Version != manifest.Version {
			return installation{}, fmt.Errorf("extension %s %s already exists", manifest.ID, manifest.Version)
		}
		inst := installation{Manifest: existing, dir: target, verified: isVerified(target)}
		if err := verifyExecutable(inst); err != nil {
			return installation{}, err
		}
		if verified && !inst.verified {
			return installation{}, fmt.Errorf("extension %s %s is already installed unverified; remove it first", manifest.ID, manifest.Version)
		}
		_ = os.RemoveAll(staging)
		return inst, nil
	}
	marker := unverifiedMarker
	if verified {
		marker = verifiedMarker
	}
	if err := writeFileAtomic(filepath.Join(staging, marker), nil); err != nil {
		return installation{}, err
	}
	if err := os.Chmod(staging, 0o700); err != nil {
		return installation{}, err
	}
	if err := os.Chmod(filepath.Join(staging, manifest.Executable), 0o700); err != nil {
		return installation{}, err
	}
	if err := os.Rename(staging, target); err != nil {
		return installation{}, err
	}
	return installation{Manifest: manifest, dir: target, verified: verified}, nil
}

func (m *Manager) verifyInstalled(inst installation) error {
	if filepath.Base(filepath.Dir(inst.dir)) != inst.ID {
		return errors.New("extension installed outside its id directory")
	}
	return verifyExecutable(inst)
}

func isVerified(dir string) bool {
	info, err := os.Lstat(filepath.Join(dir, verifiedMarker))
	return err == nil && info.Mode().IsRegular()
}
