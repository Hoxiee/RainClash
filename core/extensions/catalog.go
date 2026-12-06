package extensions

import (
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
)

const (
	catalogName          = "catalog.json"
	catalogSignatureName = "catalog.json.sig"
	maxCatalogSize       = 1 << 20
	maxCatalogSignature  = 4 << 10
)

type catalogFile struct {
	Entries []CatalogEntry `json:"entries"`
}

type Catalog struct {
	Available []CatalogEntry `json:"available"`
	Installed []Installed    `json:"installed"`
	Verified  bool           `json:"verified"`
	Error     string         `json:"error,omitempty"`
}

func readCatalogData(home string) ([]byte, error) {
	file, err := os.Open(filepath.Join(extensionsRoot(home), catalogName))
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	defer file.Close()
	data, err := io.ReadAll(io.LimitReader(file, maxCatalogSize+1))
	if err != nil {
		return nil, err
	}
	if len(data) > maxCatalogSize {
		return nil, fmt.Errorf("%s exceeds %d bytes", catalogName, maxCatalogSize)
	}
	return data, nil
}

func decodeCatalog(data []byte) ([]CatalogEntry, error) {
	if data == nil {
		return nil, nil
	}
	var catalog catalogFile
	if err := json.Unmarshal(data, &catalog); err != nil {
		return nil, fmt.Errorf("decode %s: %w", catalogName, err)
	}
	entries := make([]CatalogEntry, 0, len(catalog.Entries))
	for _, entry := range catalog.Entries {
		if !validID.MatchString(entry.ID) {
			return nil, fmt.Errorf("invalid extension id %q", entry.ID)
		}
		if !validVersion.MatchString(entry.Version) {
			return nil, fmt.Errorf("invalid extension version %q", entry.Version)
		}
		entries = append(entries, entry)
	}
	return entries, nil
}

func readCatalog(home string) ([]CatalogEntry, error) {
	data, err := readCatalogData(home)
	if err != nil {
		return nil, err
	}
	return decodeCatalog(data)
}

func readCatalogSignature(home string) ([]byte, error) {
	data, err := os.ReadFile(filepath.Join(extensionsRoot(home), catalogSignatureName))
	if err != nil {
		return nil, err
	}
	if len(data) > maxCatalogSignature {
		return nil, fmt.Errorf("%s exceeds %d bytes", catalogSignatureName, maxCatalogSignature)
	}
	signature, err := decodeSignatureText(strings.TrimSpace(string(data)))
	if err != nil {
		return nil, fmt.Errorf("decode %s: %w", catalogSignatureName, err)
	}
	return signature, nil
}

func decodeSignatureText(text string) ([]byte, error) {
	signature, err := base64.StdEncoding.DecodeString(text)
	if err != nil {
		return nil, err
	}
	if len(signature) != ed25519.SignatureSize {
		return nil, errors.New("not an Ed25519 signature")
	}
	return signature, nil
}

func encodeSignature(signature []byte) string {
	return base64.StdEncoding.EncodeToString(signature)
}

func verifyCatalog(data, signature []byte, key ed25519.PublicKey) error {
	if len(key) != ed25519.PublicKeySize {
		return errors.New("extension catalog key is not configured")
	}
	if !ed25519.Verify(key, data, signature) {
		return errors.New("extension catalog signature is invalid")
	}
	return nil
}

func readSignedCatalog(home string, key ed25519.PublicKey) ([]CatalogEntry, error) {
	data, err := readCatalogData(home)
	if err != nil {
		return nil, err
	}
	if data == nil {
		return nil, errors.New("extension catalog is not cached")
	}
	signature, err := readCatalogSignature(home)
	if err != nil {
		return nil, err
	}
	if err := verifyCatalog(data, signature, key); err != nil {
		return nil, err
	}
	return decodeCatalog(data)
}

func (m *Manager) Catalog() Catalog {
	home := m.cfg.Home()
	if home == "" {
		return Catalog{Available: []CatalogEntry{}, Installed: []Installed{}}
	}
	data, err := readCatalogData(home)
	if err != nil {
		m.logf(LevelWarning, "extension catalog: %v", err)
	}
	available, decodeErr := decodeCatalog(data)
	if decodeErr != nil {
		err = decodeErr
	}
	if available == nil {
		available = []CatalogEntry{}
	}
	result := Catalog{Available: available, Installed: m.List()}
	if err != nil {
		result.Error = err.Error()
		return result
	}
	if len(m.cfg.CatalogKey) != ed25519.PublicKeySize {
		result.Error = "extension catalog key is not configured"
		return result
	}
	signature, err := readCatalogSignature(home)
	if err == nil {
		err = verifyCatalog(data, signature, m.cfg.CatalogKey)
	}
	if err != nil {
		result.Error = err.Error()
		return result
	}
	result.Verified = true
	return result
}
