// SPDX-License-Identifier: GPL-3.0-or-later

package main

import (
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"github.com/blacktop/go-plist"
)

func runtimeTestFile(t *testing.T, root, name string, content []byte) {
	t.Helper()
	path := filepath.Join(root, name)
	if err := os.MkdirAll(filepath.Dir(path), 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, content, 0644); err != nil {
		t.Fatal(err)
	}
}

func runtimeTestPlist(t *testing.T, root, name string) map[string]any {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join(root, name))
	if err != nil {
		t.Fatal(err)
	}
	var doc map[string]any
	if _, err := plist.Unmarshal(raw, &doc); err != nil {
		t.Fatal(err)
	}
	return doc
}

func TestRuntimeLayoutUsesRelativeCryptexLinks(t *testing.T) {
	root := t.TempDir()
	for _, name := range runtimeCryptexLinks {
		runtimeTestFile(t, root, "private/preboot/Cryptexes/OS/"+name+"/payload", []byte(name))
	}
	if err := runtimeLayout(root); err != nil {
		t.Fatal(err)
	}
	target, err := os.Readlink(filepath.Join(root, "System/Cryptexes/OS"))
	if err != nil || target != "../../private/preboot/Cryptexes/OS" {
		t.Fatalf("Cryptex link: %q, %v", target, err)
	}
	for _, name := range runtimeCryptexLinks {
		target, err := os.Readlink(filepath.Join(root, name))
		if err != nil || filepath.IsAbs(target) {
			t.Fatalf("%s: %q, %v", name, target, err)
		}
		raw, err := os.ReadFile(filepath.Join(root, name, "payload"))
		if err != nil || string(raw) != name {
			t.Fatalf("extension/framework target %s: %q, %v", name, raw, err)
		}
		raw, err = os.ReadFile(filepath.Join(root, "System/Cryptexes/OS", name, "payload"))
		if err != nil || string(raw) != name {
			t.Fatalf("Cryptex target %s: %q, %v", name, raw, err)
		}
	}
}

func TestRuntimeMetadataPreparesFirmwareDefaults(t *testing.T) {
	root := t.TempDir()
	if err := runtimeWritePlist(root, "private/var/mobile/Library/Preferences/.GlobalPreferences.plist", map[string]any{"AppleLocale": "zh_CN"}); err != nil {
		t.Fatal(err)
	}
	extension := "System/Library/ExtensionKit/Extensions/WebContent.appex/Info.plist"
	if err := runtimeWritePlist(root, extension, map[string]any{
		"CFBundleSupportedPlatforms": []string{"iPhoneOS"}, "DTPlatformName": "iphoneos",
		"EXAppExtensionAttributes": map[string]any{"EXExtensionPointIdentifier": "com.apple.web-browser-engine.webcontent"},
	}); err != nil {
		t.Fatal(err)
	}
	icons := "System/Library/PrivateFrameworks/CarPlayUIServices.framework/Icons/"
	runtimeTestFile(t, root, icons+"com.apple.Maps.png", []byte("system icon"))
	runtimeTestFile(t, root, icons+"third.party.png", []byte("app icon"))
	bluetooth := "System/Library/Audio/Plug-Ins/HAL/BTAudioHALPlugin.driver"
	runtimeTestFile(t, root, bluetooth+"/Info.plist", []byte("bluetooth"))
	if err := runtimeMetadata(root); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{bluetooth, icons + "third.party.png"} {
		if _, err := os.Stat(filepath.Join(root, name)); !os.IsNotExist(err) {
			t.Fatalf("retired resource %s: %v", name, err)
		}
	}
	if _, err := os.Stat(filepath.Join(root, icons+"com.apple.Maps.png")); err != nil {
		t.Fatal(err)
	}
	if target, err := os.Readlink(filepath.Join(root, "Library/Preferences/SystemConfiguration")); err != nil || target != "../../private/var/preferences/SystemConfiguration" {
		t.Fatalf("SystemConfiguration: %q, %v", target, err)
	}
	webcore := runtimeTestPlist(t, root, "System/Library/PrivateFrameworks/WebCore.framework/Info.plist")
	if webcore["CFBundleIdentifier"] != "com.apple.WebCore" {
		t.Fatal(webcore)
	}
	autofill := runtimeTestPlist(t, root, "System/Library/PrivateFrameworks/AutoFillUI.framework/ABAutoCompleteMappings.plist")
	if mappings, ok := autofill["Mappings"].([]any); !ok || len(mappings) != 0 {
		t.Fatal(autofill)
	}
	browser := runtimeTestPlist(t, root, "System/Library/Frameworks/BrowserEngineKit.framework/Info.plist")
	points := browser["NSExtensionSDK"].(map[string]any)
	expected := map[string]any{"EXExtensionPointIsPublic": true, "NSExtension": map[string]any{
		"NSExtensionPointIdentifier": "com.apple.web-browser-engine.webcontent", "NSExtensionAttributes": map[string]any{
			"NSExtensionPointName": "com.apple.web-browser-engine.webcontent", "NSExtensionPointVersion": "1.0"}}}
	if !reflect.DeepEqual(points["com.apple.web-browser-engine.webcontent"], expected) {
		t.Fatal(points)
	}
	if browser["DTPlatformName"] != "iphoneos" {
		t.Fatal(browser)
	}
	preferences := runtimeTestPlist(t, root, "private/var/db/iconservices/Library/Preferences/.GlobalPreferences.plist")
	if preferences["AppleLocale"] != "zh_CN" {
		t.Fatal(preferences)
	}
	dictation := runtimeTestPlist(t, root, "private/var/Managed Preferences/mobile/com.apple.assistant.support.plist")
	if status, ok := dictation["Offline Dictation Status"].(map[string]any); !ok || len(status) != 0 {
		t.Fatal(dictation)
	}
	for _, folder := range []string{"mobile/Library/Preferences", "preferences"} {
		audio := runtimeTestPlist(t, root, "private/var/"+folder+"/com.apple.audiomxd.plist")
		if audio["Audio/Video"] != "SystemSoundsAndHaptics~Default" {
			t.Fatal(audio)
		}
	}
}

func TestRuntimeBrowserMetadataPreservesFirmwareDeclaration(t *testing.T) {
	root := t.TempDir()
	name := "System/Library/Frameworks/BrowserEngineKit.framework/Info.plist"
	runtimeTestFile(t, root, name, []byte("existing declaration"))
	if err := runtimeBrowserMetadata(root); err != nil {
		t.Fatal(err)
	}
	raw, err := os.ReadFile(filepath.Join(root, name))
	if err != nil || string(raw) != "existing declaration" {
		t.Fatalf("%q, %v", raw, err)
	}
}

func TestRuntimeMissingRequiredComponents(t *testing.T) {
	root := t.TempDir()
	if err := runtimeLayout(root); err == nil || !strings.Contains(err.Error(), "missing Cryptex component") {
		t.Fatalf("%v", err)
	}
	if err := runtimeCheckFiles(root, runtimeRequiredFiles); err == nil || !strings.Contains(err.Error(), "launchd.plist") {
		t.Fatalf("%v", err)
	}
}

func TestRuntimeRefusesExistingRootWithoutDeletingIt(t *testing.T) {
	firmware, resources, root := t.TempDir(), t.TempDir(), t.TempDir()
	for _, name := range []string{systemImage, cryptexImage, deviceTree} {
		runtimeTestFile(t, firmware, name, []byte("fixture"))
	}
	for _, name := range []string{"os-paths.txt", "cryptex-paths.txt", "prepare-data.sh"} {
		runtimeTestFile(t, resources, name, []byte("fixture"))
	}
	runtimeTestFile(t, root, "kept", []byte("existing root"))
	err := runtimeCmd([]string{"-firmware", firmware, "-resources", resources, "-root", root})
	if err == nil || !strings.Contains(err.Error(), "root must be empty") {
		t.Fatalf("%v", err)
	}
	raw, err := os.ReadFile(filepath.Join(root, "kept"))
	if err != nil || string(raw) != "existing root" {
		t.Fatalf("%q, %v", raw, err)
	}
}
