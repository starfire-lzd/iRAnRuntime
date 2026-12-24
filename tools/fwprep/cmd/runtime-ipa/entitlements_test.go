// SPDX-License-Identifier: GPL-3.0-or-later
package main

import (
	"archive/zip"
	"bytes"
	"encoding/asn1"
	"encoding/binary"
	"encoding/json"
	"reflect"
	"testing"

	"github.com/blacktop/go-plist"
)

func embeddedEntitlements(payload []byte, der bool) []byte {
	slot, magic := uint32(5), uint32(0xfade7171)
	if der {
		slot, magic = 7, 0xfade7172
	}
	signature := make([]byte, 28)
	binary.BigEndian.PutUint32(signature, 0xfade0cc0)
	binary.BigEndian.PutUint32(signature[4:], uint32(28+len(payload)))
	binary.BigEndian.PutUint32(signature[8:], 1)
	binary.BigEndian.PutUint32(signature[12:], slot)
	binary.BigEndian.PutUint32(signature[16:], 20)
	binary.BigEndian.PutUint32(signature[20:], magic)
	binary.BigEndian.PutUint32(signature[24:], uint32(8+len(payload)))
	signature = append(signature, payload...)
	executable := append(mach(), make([]byte, 16)...)
	binary.LittleEndian.PutUint32(executable[16:], 1)
	binary.LittleEndian.PutUint32(executable[20:], 16)
	binary.LittleEndian.PutUint32(executable[32:], 0x1d)
	binary.LittleEndian.PutUint32(executable[36:], 16)
	binary.LittleEndian.PutUint32(executable[40:], 48)
	binary.LittleEndian.PutUint32(executable[44:], uint32(len(signature)))
	return append(executable, signature...)
}

func inspectExecutable(t *testing.T, executable []byte) application {
	t.Helper()
	archive, err := zip.OpenReader(createIPAExecutable(t, "", executable))
	if err != nil {
		t.Fatal(err)
	}
	defer archive.Close()
	app, err := inspect(archive)
	if err != nil {
		t.Fatal(err)
	}
	return app
}

func TestInstalledDeveloperEntitlements(t *testing.T) {
	declared := map[string]interface{}{
		"com.apple.developer.carplay-audio":      true,
		"com.apple.developer.associated-domains": []interface{}{"applinks:example.org"},
		"get-task-allow":                         true,
		"application-identifier":                 "TEAM.org.example.map",
	}
	raw, err := plist.Marshal(declared, plist.XMLFormat)
	if err != nil {
		t.Fatal(err)
	}
	app := inspectExecutable(t, embeddedEntitlements(raw, false))
	encoded, err := json.Marshal(app)
	if err != nil {
		t.Fatal(err)
	}
	// RuntimeCatalog copies inspect's JSON into the committed application entry.
	var installed application
	if err = json.Unmarshal(encoded, &installed); err != nil {
		t.Fatal(err)
	}
	var capabilities map[string]interface{}
	if _, err = plist.Unmarshal(installed.Entitlements, &capabilities); err != nil {
		t.Fatal(err)
	}
	delete(declared, "get-task-allow")
	delete(declared, "application-identifier")
	if !reflect.DeepEqual(capabilities, declared) {
		t.Fatalf("developer declarations: %#v", capabilities)
	}
	plain := inspectExecutable(t, mach())
	encoded, err = json.Marshal(plain)
	if err != nil {
		t.Fatal(err)
	}
	if bytes.Contains(encoded, []byte(`"entitlements"`)) {
		t.Fatalf("plain application acquired entitlements: %s", encoded)
	}
}

func TestDeveloperEntitlementsUseArm64Slice(t *testing.T) {
	raw, err := plist.Marshal(map[string]interface{}{"com.apple.developer.carplay-audio": true}, plist.XMLFormat)
	if err != nil {
		t.Fatal(err)
	}
	executable := embeddedEntitlements(raw, false)
	fat := make([]byte, 28)
	binary.BigEndian.PutUint32(fat, 0xcafebabe)
	binary.BigEndian.PutUint32(fat[4:], 1)
	binary.BigEndian.PutUint32(fat[8:], 0x100000c)
	binary.BigEndian.PutUint32(fat[16:], 28)
	binary.BigEndian.PutUint32(fat[20:], uint32(len(executable)))
	app := inspectExecutable(t, append(fat, executable...))
	if len(app.Entitlements) == 0 {
		t.Fatal("fat slice lost developer capabilities")
	}
}

func TestDERDeveloperEntitlements(t *testing.T) {
	marshal := func(value interface{}) []byte {
		data, err := asn1.Marshal(value)
		if err != nil {
			t.Fatal(err)
		}
		return data
	}
	pair := marshal(struct {
		Key   string `asn1:"utf8"`
		Value bool
	}{"com.apple.developer.carplay-audio", true})
	array := marshal(asn1.RawValue{Class: asn1.ClassUniversal, Tag: asn1.TagSequence, IsCompound: true,
		Bytes: append(marshal(asn1.RawValue{Tag: asn1.TagUTF8String, Bytes: []byte("applinks:example.org")}),
			marshal(asn1.RawValue{Tag: asn1.TagUTF8String, Bytes: []byte("webcredentials:example.org")})...)})
	key := marshal(asn1.RawValue{Tag: asn1.TagUTF8String, Bytes: []byte("com.apple.developer.associated-domains")})
	pair = append(pair, marshal(asn1.RawValue{Tag: asn1.TagSequence, IsCompound: true, Bytes: append(key, array...)})...)
	for _, version := range []int{0, 1} {
		var data []byte
		if version == 0 {
			data = marshal(asn1.RawValue{Tag: asn1.TagSet, IsCompound: true, Bytes: pair})
		} else {
			dictionary := marshal(asn1.RawValue{Class: asn1.ClassContextSpecific, Tag: 16, IsCompound: true, Bytes: pair})
			data = marshal(asn1.RawValue{Class: asn1.ClassApplication, Tag: 16, IsCompound: true,
				Bytes: append(marshal(1), dictionary...)})
		}
		app := inspectExecutable(t, embeddedEntitlements(data, true))
		var capabilities map[string]interface{}
		if _, err := plist.Unmarshal(app.Entitlements, &capabilities); err != nil {
			t.Fatal(err)
		}
		if capabilities["com.apple.developer.carplay-audio"] != true {
			t.Fatalf("DER version %d: %#v", version, capabilities)
		}
		domains := capabilities["com.apple.developer.associated-domains"].([]interface{})
		if len(domains) != 2 {
			t.Fatalf("DER array: %#v", domains)
		}
	}
}

func TestMalformedEntitlementsRejectInspection(t *testing.T) {
	executable := embeddedEntitlements([]byte("not a plist"), false)
	if _, err := developerEntitlements(executable); err == nil {
		t.Fatal("accepted malformed entitlement declaration")
	}
	binary.LittleEndian.PutUint32(executable[40:], uint32(len(executable)))
	if _, err := developerEntitlements(executable); err == nil {
		t.Fatal("accepted invalid signature bounds")
	}
}
