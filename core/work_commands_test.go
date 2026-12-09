//go:build (linux && !android) || windows

package core

import (
	"crypto/ecdh"
	"encoding/base64"
	"encoding/json"
	"strings"
	"testing"

	"core/workpolicy"
)

func workRequestFixture(t *testing.T) workRequest {
	t.Helper()
	private := [32]byte{11}
	key, err := ecdh.X25519().NewPrivateKey(private[:])
	if err != nil {
		t.Fatal(err)
	}
	return workRequest{
		Network: &workNetworkSnapshot{ID: "network", Name: "Компания", Revision: 1, Config: workConfigSnapshot{
			Endpoint: "192.0.2.1:51820", Resolver: "10.80.0.53", PeerPublicKey: base64.StdEncoding.EncodeToString(key.PublicKey().Bytes()),
			LocalAddresses: []string{"10.80.0.2/32"}, AllowedIPs: []string{"10.80.0.0/24"},
			Coverage: workpolicy.PublicCoverage{Addresses: []string{"10.80.0.0/24"}, Suffixes: []string{"corp.test"}}, MTU: 1380, PersistentKeepalive: 25,
		}},
		Device:  &workDeviceSnapshot{ID: "device", NetworkID: "network", PublicKey: base64.StdEncoding.EncodeToString(key.PublicKey().Bytes()), SecretRef: "work.immutable-reference-1"},
		Secrets: workSecrets{PrivateKey: base64.StdEncoding.EncodeToString(private[:])},
	}
}

func TestWorkCommandsBindPublicRegistrationAndValidateNativeSnapshots(t *testing.T) {
	original := workRequestFixture(t)
	peer, err := requestPeer(original, original.Network.Config.Endpoint)
	if err != nil {
		t.Fatal(err)
	}
	binding, err := peer.PublicDigest()
	if err != nil {
		t.Fatal(err)
	}
	for _, change := range []func(*workRequest){
		func(r *workRequest) { r.Device.ID += "-new" },
		func(r *workRequest) { r.Device.SecretRef += "-new" },
		func(r *workRequest) { r.Network.Revision++ },
	} {
		request := workRequestFixture(t)
		change(&request)
		changed, err := requestPeer(request, request.Network.Config.Endpoint)
		if err != nil {
			t.Fatal(err)
		}
		got, err := changed.PublicDigest()
		if err != nil || got == binding {
			t.Fatal("registration substitution retained the recovered binding")
		}
	}
	for name, change := range map[string]func(*workRequest){
		"device association": func(r *workRequest) { r.Device.NetworkID = "other" },
		"key identity":       func(r *workRequest) { r.Device.PublicKey = r.Secrets.PrivateKey },
		"missing MTU":        func(r *workRequest) { r.Network.Config.MTU = 0 },
		"invalid MTU":        func(r *workRequest) { r.Network.Config.MTU = 9001 },
		"invalid keepalive":  func(r *workRequest) { r.Network.Config.PersistentKeepalive = -1 },
		"resolver family":    func(r *workRequest) { r.Network.Config.Resolver = "fd80::53" },
		"coverage family":    func(r *workRequest) { r.Network.Config.Coverage.Addresses = []string{"fd80::/64"} },
		"multicast local":    func(r *workRequest) { r.Network.Config.LocalAddresses = []string{"224.0.0.1/32"} },
		"noncanonical key":   func(r *workRequest) { r.Secrets.PrivateKey += "\n" },
	} {
		t.Run(name, func(t *testing.T) {
			request := workRequestFixture(t)
			change(&request)
			if _, err := requestPeer(request, request.Network.Config.Endpoint); err == nil {
				t.Fatal("invalid native snapshot admitted")
			}
		})
	}
}

func TestWorkCommandDecoderRedactsAndErasesSecretArguments(t *testing.T) {
	for _, suffix := range []string{"", " {}", `,"unknown":true}`} {
		request := workRequestFixture(t)
		data, _ := json.Marshal(request)
		if strings.HasPrefix(suffix, ",") {
			data = append(data[:len(data)-1], []byte(suffix)...)
		} else {
			data = append(data, suffix...)
		}
		call := &MethodCall{Arguments: data}
		_, err := decodeWorkRequest(call)
		if (err == nil) != (suffix == "") {
			t.Fatalf("decoder accepted trailing or unknown data: %v", err)
		}
		if err != nil && strings.Contains(err.Error(), request.Secrets.PrivateKey) {
			t.Fatal("decoder exposed a key")
		}
		if call.Arguments != nil || strings.Contains(string(data), request.Secrets.PrivateKey) {
			t.Fatal("raw secret frame retained")
		}
	}
}

func TestPreparedWorkSubmissionDoesNotCommitSecretFingerprints(t *testing.T) {
	request := workRequestFixture(t)
	prepared := workPrepared{Endpoint: request.Network.Config.Endpoint}
	before := publicWorkSubmission(request, prepared)
	request.Secrets.PresharedKey = "a different secret"
	if publicWorkSubmission(request, prepared) != before {
		t.Fatal("public preparation commits secrets")
	}
	prepared.Endpoint = "192.0.2.2:51820"
	if publicWorkSubmission(request, prepared) == before {
		t.Fatal("resolved endpoint is not pinned")
	}
}
