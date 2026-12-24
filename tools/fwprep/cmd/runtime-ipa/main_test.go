// SPDX-License-Identifier: GPL-3.0-or-later
package main

import (
	"archive/zip"
	"encoding/binary"
	"os"
	"path/filepath"
	"reflect"
	"testing"

	"github.com/blacktop/go-plist"
)

func mach() []byte {
	data := make([]byte, 32)
	binary.LittleEndian.PutUint32(data, 0xfeedfacf)
	binary.LittleEndian.PutUint32(data[4:], 0x100000c)
	return data
}
func TestMach(t *testing.T) {
	if err := checkMach(mach()); err != nil {
		t.Fatal(err)
	}
	t.Run("fat arm64", func(t *testing.T) {
		data := make([]byte, 28)
		binary.BigEndian.PutUint32(data, 0xcafebabe)
		binary.BigEndian.PutUint32(data[4:], 1)
		binary.BigEndian.PutUint32(data[8:], 0x100000c)
		binary.BigEndian.PutUint32(data[16:], 28)
		binary.BigEndian.PutUint32(data[20:], 32)
		if err := checkMach(append(data, mach()...)); err != nil {
			t.Fatal(err)
		}
	})
	for _, kind := range []string{"arm64e", "encrypted", "simulator", "truncated"} {
		t.Run(kind, func(t *testing.T) {
			data := mach()
			switch kind {
			case "arm64e":
				binary.LittleEndian.PutUint32(data[8:], 2)
			case "encrypted":
				data = append(data, make([]byte, 24)...)
				binary.LittleEndian.PutUint32(data[16:], 1)
				binary.LittleEndian.PutUint32(data[32:], 0x2c)
				binary.LittleEndian.PutUint32(data[36:], 24)
				binary.LittleEndian.PutUint32(data[48:], 1)
			case "simulator":
				data = append(data, make([]byte, 24)...)
				binary.LittleEndian.PutUint32(data[16:], 1)
				binary.LittleEndian.PutUint32(data[32:], 0x32)
				binary.LittleEndian.PutUint32(data[36:], 24)
				binary.LittleEndian.PutUint32(data[40:], 7)
			case "truncated":
				binary.LittleEndian.PutUint32(data[16:], 1)
			}
			if err := checkMach(data); err == nil {
				t.Fatal("accepted unsupported executable")
			}
		})
	}
}
func createIPA(t *testing.T, extra string) string {
	return createIPAExecutable(t, extra, mach())
}
func createIPAExecutable(t *testing.T, extra string, executable []byte) string {
	t.Helper()
	filename := filepath.Join(t.TempDir(), "test.ipa")
	out, err := os.Create(filename)
	if err != nil {
		t.Fatal(err)
	}
	writer := zip.NewWriter(out)
	info, err := plist.Marshal(map[string]interface{}{"CFBundleIdentifier": "org.example.map", "CFBundleDisplayName": "地图", "CFBundleVersion": "7", "CFBundleExecutable": "Map"}, plist.BinaryFormat)
	if err != nil {
		t.Fatal(err)
	}
	for name, data := range map[string][]byte{"Payload/Map.app/Info.plist": info, "Payload/Map.app/Map": executable, "Payload/Map.app/assets/map.txt": []byte("map")} {
		header := &zip.FileHeader{Name: name}
		header.SetMode(0644)
		entry, err := writer.CreateHeader(header)
		if err != nil {
			t.Fatal(err)
		}
		if _, err = entry.Write(data); err != nil {
			t.Fatal(err)
		}
	}
	if extra != "" {
		entry, err := writer.Create(extra)
		if err != nil {
			t.Fatal(err)
		}
		entry.Write([]byte("bad"))
	}
	if err = writer.Close(); err != nil {
		t.Fatal(err)
	}
	if err = out.Close(); err != nil {
		t.Fatal(err)
	}
	return filename
}
func TestBinaryPlistAndExtraction(t *testing.T) {
	archive, err := zip.OpenReader(createIPA(t, ""))
	if err != nil {
		t.Fatal(err)
	}
	defer archive.Close()
	app, err := inspect(archive)
	if err != nil {
		t.Fatal(err)
	}
	if app.ID != "org.example.map" || app.Name != "地图" || app.Version != "7" || app.Bundle != "Map.app" || app.Executable != "Map" {
		t.Fatalf("unexpected metadata: %+v", app)
	}
	directory := t.TempDir()
	if err = extract(archive, app, directory); err != nil {
		t.Fatal(err)
	}
	executable, err := os.Stat(filepath.Join(directory, "Map.app/Map"))
	if err != nil {
		t.Fatal(err)
	}
	if executable.Mode().Perm() != 0755 {
		t.Fatalf("executable permissions %o", executable.Mode().Perm())
	}
	if err = extract(archive, app, directory); err == nil {
		t.Fatal("accepted populated staging directory")
	}
}
func TestRejectTraversal(t *testing.T) {
	archive, err := zip.OpenReader(createIPA(t, "Payload/Map.app/../../outside"))
	if err != nil {
		t.Fatal(err)
	}
	defer archive.Close()
	app, err := inspect(archive)
	if err != nil {
		t.Fatal(err)
	}
	if err = extract(archive, app, t.TempDir()); err == nil {
		t.Fatal("accepted parent traversal")
	}
}
func TestContainerMetadata(t *testing.T) {
	for _, class := range []int{1, 2} {
		directory := t.TempDir()
		if err := metadata(directory, "org.example.map", "UUID", class); err != nil {
			t.Fatal(err)
		}
		raw, err := os.ReadFile(filepath.Join(directory, ".com.apple.mobile_container_manager.metadata.plist"))
		if err != nil {
			t.Fatal(err)
		}
		var info map[string]interface{}
		if _, err = plist.Unmarshal(raw, &info); err != nil {
			t.Fatal(err)
		}
		if string(raw[:8]) != "bplist00" || info["MCMMetadataIdentifier"] != "org.example.map" || info["MCMMetadataUUID"] != "UUID" {
			t.Fatalf("unexpected metadata: %v", info)
		}
		if _, ok := info["MCMMetadataOwnership"]; ok != (class == 1) {
			t.Fatalf("wrong ownership for class %d", class)
		}
	}
	if err := metadata(t.TempDir(), "id", "uuid", 3); err == nil {
		t.Fatal("accepted unsupported container class")
	}
}

func TestBundleInfo(t *testing.T) {
	raw, err := plist.Marshal(map[string]string{"CFBundleIdentifier": "test.installed", "CFBundleName": "Installed", "CFBundleVersion": "9", "CFBundleExecutable": "Program"}, plist.BinaryFormat)
	if err != nil {
		t.Fatal(err)
	}
	app, err := bundleInfo(raw, "Example.app")
	if err != nil || !reflect.DeepEqual(app, application{ID: "test.installed", Name: "Installed", Version: "9", Executable: "Program", Bundle: "Example.app"}) {
		t.Fatalf("%+v %v", app, err)
	}
}

func TestDeclaredPermissions(t *testing.T) {
	for _, tc := range []struct {
		keys                        []string
		location, bluetooth, motion bool
	}{
		{[]string{"NSLocationWhenInUseUsageDescription", "NSBluetoothAlwaysUsageDescription"}, true, true, false},
		{[]string{"NSLocationAlwaysAndWhenInUseUsageDescription", "NSLocationAlwaysUsageDescription"}, true, false, false},
		{[]string{"NSMotionUsageDescription"}, false, false, true},
		{[]string{"NSBluetoothPeripheralUsageDescription"}, false, true, false},
		{[]string{"NSLocalNetworkUsageDescription", "NSCameraUsageDescription"}, false, false, false},
	} {
		info := map[string]string{"CFBundleIdentifier": "dev.example.app", "CFBundleExecutable": "Example", "NSLocationUsageDescription": " "}
		for _, key := range tc.keys {
			info[key] = "test"
		}
		raw, err := plist.Marshal(info, plist.BinaryFormat)
		if err != nil {
			t.Fatal(err)
		}
		app, err := bundleInfo(raw, "Example.app")
		if err != nil || app.Location != tc.location || app.Bluetooth != tc.bluetooth || app.Motion != tc.motion {
			t.Fatalf("%v: %+v %v", tc.keys, app, err)
		}
	}
}
