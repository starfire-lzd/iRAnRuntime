// SPDX-License-Identifier: GPL-3.0-or-later
package main

import (
	"archive/zip"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"

	"github.com/blacktop/go-plist"
)

type application struct {
	ID           string `json:"id"`
	Name         string `json:"name"`
	Version      string `json:"version"`
	Executable   string `json:"executable"`
	Bundle       string `json:"bundle"`
	Location     bool   `json:"location,omitempty"`
	Motion       bool   `json:"motion,omitempty"`
	Bluetooth    bool   `json:"bluetooth,omitempty"`
	Entitlements []byte `json:"entitlements,omitempty"`
}

var identifierPattern = regexp.MustCompile(`^[A-Za-z0-9.-]+$`)

func readEntry(file *zip.File) ([]byte, error) {
	reader, err := file.Open()
	if err != nil {
		return nil, err
	}
	defer reader.Close()
	return io.ReadAll(reader)
}

func machSlice(data []byte) ([]byte, error) {
	if len(data) >= 8 && (binary.BigEndian.Uint32(data) == 0xcafebabe || binary.BigEndian.Uint32(data) == 0xcafebabf) {
		wide := binary.BigEndian.Uint32(data) == 0xcafebabf
		width := 20
		if wide {
			width = 32
		}
		count := uint64(binary.BigEndian.Uint32(data[4:]))
		if count > uint64((len(data)-8)/width) {
			return nil, errors.New("invalid fat Mach-O table")
		}
		found := false
		for i := uint64(0); i < count; i++ {
			arch := data[8+int(i)*width : 8+int(i+1)*width]
			if binary.BigEndian.Uint32(arch) != 0x100000c || binary.BigEndian.Uint32(arch[4:])&0xffffff == 2 {
				continue
			}
			offset, size := uint64(binary.BigEndian.Uint32(arch[8:])), uint64(binary.BigEndian.Uint32(arch[12:]))
			if wide {
				offset, size = binary.BigEndian.Uint64(arch[8:]), binary.BigEndian.Uint64(arch[16:])
			}
			if offset > uint64(len(data)) || size > uint64(len(data))-offset {
				return nil, errors.New("invalid fat Mach-O slice")
			}
			data = data[offset : offset+size]
			found = true
			break
		}
		if !found {
			return nil, errors.New("expected an ordinary arm64 Mach-O slice")
		}
	}
	return data, nil
}

func checkMach(data []byte) error {
	data, err := machSlice(data)
	if err != nil {
		return err
	}
	if len(data) < 32 || binary.LittleEndian.Uint32(data) != 0xfeedfacf || binary.LittleEndian.Uint32(data[4:]) != 0x100000c {
		return errors.New("expected an arm64 Mach-O for iOS")
	}
	if binary.LittleEndian.Uint32(data[8:])&0xffffff == 2 {
		return errors.New("arm64e-only images are not supported")
	}
	pos := 32
	for i := uint32(0); i < binary.LittleEndian.Uint32(data[16:]); i++ {
		if pos > len(data)-8 {
			return errors.New("truncated Mach-O command")
		}
		cmd, size := binary.LittleEndian.Uint32(data[pos:]), binary.LittleEndian.Uint32(data[pos+4:])
		if size < 8 || uint64(size) > uint64(len(data)-pos) {
			return errors.New("invalid Mach-O command size")
		}
		if cmd == 0x21 || cmd == 0x2c {
			if size < 20 {
				return errors.New("truncated encryption command")
			}
			if binary.LittleEndian.Uint32(data[pos+16:]) != 0 {
				return errors.New("encrypted Mach-O, supply an unencrypted iOS build")
			}
		}
		if cmd == 0x32 {
			if size < 24 {
				return errors.New("truncated build version command")
			}
			if binary.LittleEndian.Uint32(data[pos+8:]) != 2 {
				return errors.New("expected an iOS device build")
			}
		}
		pos += int(size)
	}
	return nil
}

func bundleInfo(raw []byte, bundle string) (application, error) {
	var app application
	var info map[string]interface{}
	if _, err := plist.Unmarshal(raw, &info); err != nil {
		return app, err
	}
	text := func(key string) string { value, _ := info[key].(string); return value }
	app = application{ID: text("CFBundleIdentifier"), Name: text("CFBundleDisplayName"), Version: text("CFBundleShortVersionString"), Executable: text("CFBundleExecutable"), Bundle: bundle}
	declared := func(keys ...string) bool {
		for _, key := range keys {
			if strings.TrimSpace(text(key)) != "" {
				return true
			}
		}
		return false
	}
	app.Location = declared("NSLocationWhenInUseUsageDescription", "NSLocationAlwaysAndWhenInUseUsageDescription", "NSLocationAlwaysUsageDescription", "NSLocationUsageDescription")
	app.Motion = declared("NSMotionUsageDescription")
	app.Bluetooth = declared("NSBluetoothAlwaysUsageDescription", "NSBluetoothPeripheralUsageDescription")
	if !identifierPattern.MatchString(app.ID) {
		return app, errors.New("missing or invalid CFBundleIdentifier")
	}
	if app.Executable == "" || app.Executable == "." || app.Executable == ".." || strings.Contains(app.Executable, "/") {
		return app, errors.New("invalid CFBundleExecutable")
	}
	if app.Name == "" {
		app.Name = text("CFBundleName")
	}
	if app.Name == "" {
		app.Name = app.Executable
	}
	if app.Version == "" {
		app.Version = text("CFBundleVersion")
	}
	return app, nil
}

func inspect(archive *zip.ReadCloser) (application, error) {
	var app application
	for _, file := range archive.File {
		parts := strings.Split(file.Name, "/")
		if len(parts) != 3 || parts[0] != "Payload" || !strings.HasSuffix(parts[1], ".app") || parts[2] != "Info.plist" {
			continue
		}
		raw, err := readEntry(file)
		if err != nil {
			return app, err
		}
		app, err = bundleInfo(raw, parts[1])
		if err != nil {
			return app, err
		}
		for _, executable := range archive.File {
			if executable.Name == "Payload/"+app.Bundle+"/"+app.Executable {
				raw, err = readEntry(executable)
				if err != nil {
					return app, err
				}
				app.Entitlements, err = developerEntitlements(raw)
				return app, err
			}
		}
		return app, errors.New("missing application executable")
	}
	return app, errors.New("expected Payload/<application>.app/Info.plist in the IPA")
}

func extract(archive *zip.ReadCloser, app application, directory string) error {
	entries, err := os.ReadDir(directory)
	if err != nil {
		return err
	}
	if len(entries) != 0 {
		return errors.New("staging directory must be empty")
	}
	prefix := "Payload/" + app.Bundle + "/"
	bundle := filepath.Join(directory, app.Bundle)
	if err = os.Mkdir(bundle, 0755); err != nil {
		return err
	}
	type link struct{ target, value string }
	var links []link
	for _, file := range archive.File {
		if !strings.HasPrefix(file.Name, prefix) {
			continue
		}
		relative := strings.TrimPrefix(file.Name, prefix)
		if relative == "" {
			continue
		}
		if path.IsAbs(relative) || strings.Contains("/"+relative+"/", "/../") {
			return fmt.Errorf("invalid IPA member %s", file.Name)
		}
		target := filepath.Join(bundle, filepath.FromSlash(relative))
		if file.FileInfo().IsDir() {
			if err = os.MkdirAll(target, 0755); err != nil {
				return err
			}
			continue
		}
		if err = os.MkdirAll(filepath.Dir(target), 0755); err != nil {
			return err
		}
		if file.Mode()&os.ModeSymlink != 0 {
			raw, err := readEntry(file)
			if err != nil {
				return err
			}
			value := string(raw)
			resolved := path.Clean(path.Join(path.Dir(relative), value))
			if path.IsAbs(value) || resolved == ".." || strings.HasPrefix(resolved, "../") {
				return fmt.Errorf("IPA link leaves bundle: %s", file.Name)
			}
			links = append(links, link{target, value})
			continue
		}
		mode := os.FileMode(0644)
		if file.Mode().Perm()&0111 != 0 || relative == app.Executable {
			mode = 0755
		}
		if err = copyEntry(file, target, mode); err != nil {
			return err
		}
	}
	for _, entry := range links {
		if err = os.Symlink(entry.value, entry.target); err != nil {
			return err
		}
	}
	return filepath.WalkDir(bundle, func(p string, d os.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() {
			return os.Chmod(p, 0755)
		}
		return nil
	})
}
func copyEntry(file *zip.File, target string, mode os.FileMode) error {
	source, err := file.Open()
	if err != nil {
		return err
	}
	defer source.Close()
	output, err := os.OpenFile(target, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, mode)
	if err != nil {
		return err
	}
	_, err = io.Copy(output, source)
	closeErr := output.Close()
	if err != nil {
		return err
	}
	return closeErr
}
func metadata(directory, identifier, uuid string, class int) error {
	if class != 1 && class != 2 {
		return errors.New("container class must be 1 or 2")
	}
	data := map[string]interface{}{"MCMMetadataIdentifier": identifier, "MCMMetadataUUID": uuid, "MCMMetadataContentClass": class, "MCMMetadataSchemaVersion": 1}
	if class == 1 {
		data["MCMMetadataActiveDPClass"] = -1
		data["MCMMetadataCreator"] = "com.apple.mobile.installd"
		data["MCMMetadataInfo"] = map[string]interface{}{"com.apple.MobileInstallation.ContentProtectionClass": -1}
		data["MCMMetadataOwnership"] = map[string]interface{}{"gid": 33, "mode": "u+rwx,g+rx,o+rx", "uid": 33, "version": 1}
		data["MCMMetadataVersion"] = 11
	}
	raw, err := plist.Marshal(data, plist.BinaryFormat)
	if err != nil {
		return err
	}
	if err = os.MkdirAll(directory, 0755); err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(directory, ".com.apple.mobile_container_manager.metadata.plist"), raw, 0644)
}
func run(args []string) error {
	if len(args) == 5 && args[0] == "metadata" {
		class, err := strconv.Atoi(args[4])
		if err != nil {
			return err
		}
		return metadata(args[1], args[2], args[3], class)
	}
	if len(args) < 2 || (args[0] != "inspect" && args[0] != "extract") || (args[0] == "inspect" && len(args) != 2) || (args[0] == "extract" && len(args) != 3) {
		return errors.New("usage: runtime-ipa inspect <ipa> | extract <ipa> <empty staging dir> | metadata <directory> <identifier> <uuid> <class>")
	}
	archive, err := zip.OpenReader(args[1])
	if err != nil {
		return err
	}
	defer archive.Close()
	app, err := inspect(archive)
	if err != nil {
		return err
	}
	if args[0] == "extract" {
		return extract(archive, app, args[2])
	}
	return json.NewEncoder(os.Stdout).Encode(app)
}
func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
