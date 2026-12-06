package extensions

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
)

const (
	catalogName    = "catalog.json"
	maxCatalogSize = 1 << 20
)

type catalogFile struct {
	Entries []CatalogEntry `json:"entries"`
}

type Catalog struct {
	Available []CatalogEntry `json:"available"`
	Installed []Installed    `json:"installed"`
}

func readCatalog(home string) ([]CatalogEntry, error) {
	file, err := os.Open(filepath.Join(extensionsRoot(home), catalogName))
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	defer file.Close()
	var catalog catalogFile
	if err := json.NewDecoder(io.LimitReader(file, maxCatalogSize)).Decode(&catalog); err != nil {
		return nil, fmt.Errorf("decode %s: %w", catalogName, err)
	}
	entries := make([]CatalogEntry, 0, len(catalog.Entries))
	for _, entry := range catalog.Entries {
		if !validID.MatchString(entry.ID) {
			return nil, fmt.Errorf("invalid extension id %q", entry.ID)
		}
		entries = append(entries, entry)
	}
	return entries, nil
}

func (m *Manager) Catalog() Catalog {
	home := m.cfg.Home()
	if home == "" {
		return Catalog{Available: []CatalogEntry{}, Installed: []Installed{}}
	}
	available, err := readCatalog(home)
	if err != nil {
		m.logf(LevelWarning, "extension catalog: %v", err)
	}
	if available == nil {
		available = []CatalogEntry{}
	}
	return Catalog{Available: available, Installed: m.List()}
}
