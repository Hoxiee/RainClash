package extensions

import (
	"crypto/ed25519"
	"encoding/base64"
)

// pinnedCatalogKeyBase64 is filled from the release signing key. An empty value keeps signed installs disabled.
const pinnedCatalogKeyBase64 = ""

func PinnedCatalogKey() ed25519.PublicKey {
	if pinnedCatalogKeyBase64 == "" {
		return nil
	}
	key, err := base64.StdEncoding.DecodeString(pinnedCatalogKeyBase64)
	if err != nil || len(key) != ed25519.PublicKeySize {
		return nil
	}
	return ed25519.PublicKey(key)
}
