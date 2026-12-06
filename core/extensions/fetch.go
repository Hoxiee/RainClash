package extensions

import (
	"crypto/ed25519"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
)

func (m *Manager) RefreshCatalog() error {
	m.operationMu.Lock()
	defer m.operationMu.Unlock()
	if len(m.cfg.CatalogKey) != ed25519.PublicKeySize {
		return errors.New("extension catalog key is not configured")
	}
	if m.cfg.CatalogURL == "" {
		return errors.New("extension catalog URL is not configured")
	}
	catalogURL, err := joinURL(m.cfg.CatalogURL, catalogName)
	if err != nil {
		return err
	}
	signatureURL, err := joinURL(m.cfg.CatalogURL, catalogSignatureName)
	if err != nil {
		return err
	}
	data, err := m.fetch(catalogURL, maxCatalogSize)
	if err != nil {
		return fmt.Errorf("fetch %s: %w", catalogName, err)
	}
	signatureData, err := m.fetch(signatureURL, maxCatalogSignature)
	if err != nil {
		return fmt.Errorf("fetch %s: %w", catalogSignatureName, err)
	}
	signature, err := decodeSignature(signatureData)
	if err != nil {
		return err
	}
	if err := verifyCatalog(data, signature, m.cfg.CatalogKey); err != nil {
		return err
	}
	if _, err := decodeCatalog(data); err != nil {
		return err
	}
	return m.writeCatalog(data, signature)
}

func joinURL(base, name string) (string, error) {
	parsed, err := url.Parse(base)
	if err != nil {
		return "", err
	}
	if !parsed.IsAbs() {
		return "", fmt.Errorf("catalog URL %q is not absolute", base)
	}
	parsed.Path = strings.TrimRight(parsed.Path, "/") + "/" + name
	return parsed.String(), nil
}

func decodeSignature(data []byte) ([]byte, error) {
	signature, err := decodeSignatureText(strings.TrimSpace(string(data)))
	if err != nil {
		return nil, fmt.Errorf("decode %s: %w", catalogSignatureName, err)
	}
	return signature, nil
}

func (m *Manager) fetch(address string, limit int64) ([]byte, error) {
	response, err := m.cfg.HTTPClient.Get(address)
	if err != nil {
		return nil, err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("HTTP %d", response.StatusCode)
	}
	data, err := io.ReadAll(io.LimitReader(response.Body, limit+1))
	if err != nil {
		return nil, err
	}
	if int64(len(data)) > limit {
		return nil, fmt.Errorf("response exceeds %d bytes", limit)
	}
	return data, nil
}

func (m *Manager) writeCatalog(data, signature []byte) error {
	root := extensionsRoot(m.cfg.Home())
	if err := ensureExtensionsRoot(m.cfg.Home()); err != nil {
		return err
	}
	if err := writeFileAtomic(filepath.Join(root, catalogName), data); err != nil {
		return err
	}
	return writeFileAtomic(filepath.Join(root, catalogSignatureName), []byte(encodeSignature(signature)+"\n"))
}

func writeFileAtomic(path string, data []byte) error {
	file, err := os.CreateTemp(filepath.Dir(path), ".tmp-*")
	if err != nil {
		return err
	}
	temp := file.Name()
	defer os.Remove(temp)
	if err := file.Chmod(0o600); err != nil {
		file.Close()
		return err
	}
	if _, err := file.Write(data); err != nil {
		file.Close()
		return err
	}
	if err := file.Sync(); err != nil {
		file.Close()
		return err
	}
	if err := file.Close(); err != nil {
		return err
	}
	return os.Rename(temp, path)
}
