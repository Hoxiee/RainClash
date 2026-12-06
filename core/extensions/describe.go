package extensions

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

type Description struct {
	Link      string `json:"link"`
	Extension string `json:"extension,omitempty"`
	Name      string `json:"name,omitempty"`
	Server    string `json:"server,omitempty"`
	UDP       bool   `json:"udp,omitempty"`
	Error     string `json:"error,omitempty"`
}

type DescribeArgs struct {
	Links []string `json:"links"`
}

func (m *Manager) Describe(links []string) []Description {
	result := make([]Description, len(links))
	home := m.cfg.Home()
	if home == "" {
		for i, link := range links {
			result[i] = Description{Link: link, Error: "Core home is not set"}
		}
		return result
	}
	schemes := schemeIndex(home)
	groups := map[string][]int{}
	for i, link := range links {
		result[i].Link = link
		scheme := linkScheme(link)
		if scheme == "" {
			result[i].Error = "link has no scheme"
			continue
		}
		id := schemes[scheme]
		if id == "" {
			result[i].Error = fmt.Sprintf("no extension serves scheme %q", scheme)
			continue
		}
		result[i].Extension = id
		groups[id] = append(groups[id], i)
	}
	for id, indexes := range groups {
		m.describeGroup(id, indexes, links, result)
	}
	return result
}

func linkScheme(link string) string {
	scheme, _, ok := strings.Cut(link, "://")
	if !ok || scheme == "" {
		return ""
	}
	return strings.ToLower(scheme)
}

func schemeIndex(home string) map[string]string {
	result := map[string]string{}
	if entries, err := readCatalog(home); err == nil {
		for _, entry := range entries {
			for _, scheme := range entry.Schemes {
				result[strings.ToLower(scheme)] = entry.ID
			}
		}
	}
	for _, id := range installedIDs(home) {
		entries, err := os.ReadDir(filepath.Join(extensionsRoot(home), id))
		if err != nil {
			continue
		}
		for _, entry := range entries {
			if !entry.IsDir() || entry.Name() == dataDirName {
				continue
			}
			manifest, err := readManifest(filepath.Join(extensionsRoot(home), id, entry.Name()))
			if err != nil || manifest.ID != id {
				continue
			}
			for _, scheme := range manifest.Schemes {
				result[strings.ToLower(scheme)] = id
			}
		}
	}
	return result
}

func (m *Manager) describeGroup(id string, indexes []int, links []string, result []Description) {
	inst, err := findInstallation(m.cfg.Home(), id)
	if err != nil {
		for _, index := range indexes {
			result[index].Error = err.Error()
		}
		return
	}
	requested := make([]string, len(indexes))
	for i, index := range indexes {
		requested[i] = links[index]
	}
	data, err := runOneShot(inst, CommandDescribe, DescribeRequest{Links: requested})
	if err != nil {
		for _, index := range indexes {
			result[index].Error = err.Error()
		}
		return
	}
	var response DescribeResponse
	if err := json.Unmarshal(data, &response); err != nil {
		for _, index := range indexes {
			result[index].Error = fmt.Sprintf("invalid describe response: %v", err)
		}
		return
	}
	if len(response.Nodes) != len(indexes) {
		for _, index := range indexes {
			result[index].Error = fmt.Sprintf("describe returned %d nodes for %d links", len(response.Nodes), len(indexes))
		}
		return
	}
	for i, index := range indexes {
		node := response.Nodes[i]
		result[index].Name = node.Name
		result[index].Server = node.Server
		result[index].UDP = node.UDP
		result[index].Error = node.Error
	}
}
