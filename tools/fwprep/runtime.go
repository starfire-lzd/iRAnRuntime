// SPDX-License-Identifier: GPL-3.0-or-later

package main

import (
	"flag"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	goruntime "runtime"
	"strings"

	"github.com/blacktop/go-plist"
)

var runtimeCryptexLinks = []string{
	"System/Library/Frameworks/WebKit.framework",
	"System/Library/PrivateFrameworks/WebKitLegacy.framework",
	"System/Library/ExtensionKit/Extensions/GPUExtension.appex",
	"System/Library/ExtensionKit/Extensions/NetworkingExtension.appex",
	"System/Library/ExtensionKit/Extensions/WebContentExtension.appex",
	"System/Library/ExtensionKit/Extensions/WebContentEnhancedSecurityExtension.appex",
	"System/Library/ExtensionKit/Extensions/WebContentCaptivePortalExtension.appex",
}

var runtimeRequiredFiles = []string{
	"System/Library/xpc/launchd.plist", "Applications/CarPlay.app/CarPlay",
	"System/Library/Frameworks/CFNetwork.framework/Info.plist",
	"System/Library/Frameworks/CFNetwork.framework/DafsaData.bin",
	"System/Library/Extensions/IOHIDFamily.kext/PlugIns/IOHIDLib.plugin/Info.plist",
	"Library/Audio/Plug-Ins/HAL/VirtualAudio.plugin/Info.plist",
	"Library/Audio/Plug-Ins/HAL/VirtualAudio.plugin/VirtualAudio",
	"Library/Audio/Tunings/AID8008/VAD/graph_configurations.plist",
	"usr/libexec/configd", "usr/libexec/audiomxd", "usr/libexec/airplayd",
	"usr/sbin/wifid", "usr/libexec/carkitd",
}

// runtimeCmd prepares a new root; project components are installed by the APK afterwards.
func runtimeCmd(args []string) error {
	fl := flag.NewFlagSet("runtime", flag.ContinueOnError)
	firmware := fl.String("firmware", "", "directory of downloaded firmware members")
	root := fl.String("root", "", "new staging root")
	resources := fl.String("resources", "", "directory of extraction lists and prepare-data.sh")
	if err := fl.Parse(args); err != nil {
		return err
	}
	if *firmware == "" || *root == "" || *resources == "" || fl.NArg() != 0 {
		return fmt.Errorf("usage: fwprep runtime -firmware DIR -root DIR -resources DIR")
	}
	for _, name := range []string{systemImage, cryptexImage, deviceTree} {
		if info, err := os.Stat(filepath.Join(*firmware, name)); err != nil {
			return err
		} else if !info.Mode().IsRegular() {
			return fmt.Errorf("firmware member is not a file: %s", name)
		}
	}
	for _, name := range []string{"os-paths.txt", "cryptex-paths.txt", "prepare-data.sh"} {
		if info, err := os.Stat(filepath.Join(*resources, name)); err != nil {
			return err
		} else if !info.Mode().IsRegular() {
			return fmt.Errorf("runtime resource is not a file: %s", name)
		}
	}
	if entries, err := os.ReadDir(*root); err == nil {
		if len(entries) != 0 {
			return fmt.Errorf("runtime root must be empty: %s", *root)
		}
	} else if !os.IsNotExist(err) {
		return err
	}
	if err := os.MkdirAll(*root, 0755); err != nil {
		return err
	}
	cryptex := filepath.Join(*root, "private/preboot/Cryptexes/OS")
	fmt.Println("step system")
	if err := extractCmd([]string{"-paths", filepath.Join(*resources, "os-paths.txt"), filepath.Join(*firmware, systemImage), *root}); err != nil {
		return err
	}
	fmt.Println("step cryptex")
	if err := extractCmd([]string{"-paths", filepath.Join(*resources, "cryptex-paths.txt"), filepath.Join(*firmware, cryptexImage), cryptex}); err != nil {
		return err
	}
	if err := runtimeLayout(*root); err != nil {
		return err
	}
	fmt.Println("step cache")
	if err := cacheCmd([]string{filepath.Join(cryptex, iosCacheDir)}); err != nil {
		return err
	}
	fmt.Println("step registry")
	if err := registryCmd([]string{"-root", *root, filepath.Join(*firmware, deviceTree)}); err != nil {
		return err
	}
	fmt.Println("step data")
	shell := "/system/bin/sh"
	if goruntime.GOOS != "android" {
		var err error
		shell, err = exec.LookPath("sh")
		if err != nil {
			return err
		}
	}
	command := exec.Command(shell, filepath.Join(*resources, "prepare-data.sh"), *root, "0")
	command.Stdout, command.Stderr = os.Stdout, os.Stderr
	if err := command.Run(); err != nil {
		return err
	}
	if err := wifiCmd([]string{"-root", *root}); err != nil {
		return err
	}
	if err := localeCmd([]string{"-root", *root, "-languages", "zh-Hans-CN,en", "-locale", "zh_CN"}); err != nil {
		return err
	}
	if err := runtimeMetadata(*root); err != nil {
		return err
	}
	if err := runtimeCheckFiles(*root, runtimeRequiredFiles); err != nil {
		return err
	}
	fmt.Println("step done")
	return nil
}

func runtimeCheckFiles(root string, paths []string) error {
	for _, name := range paths {
		if _, err := os.Stat(filepath.Join(root, name)); err != nil {
			return fmt.Errorf("missing runtime firmware component %s: %w", name, err)
		}
	}
	return nil
}

func runtimeLink(root, relative, target string) error {
	path := filepath.Join(root, relative)
	if err := os.MkdirAll(filepath.Dir(path), 0755); err != nil {
		return err
	}
	return os.Symlink(target, path)
}

func runtimeLayout(root string) error {
	if err := runtimeLink(root, "System/Cryptexes/OS", "../../private/preboot/Cryptexes/OS"); err != nil {
		return err
	}
	for _, name := range runtimeCryptexLinks {
		target := filepath.Join(root, "private/preboot/Cryptexes/OS", name)
		if _, err := os.Stat(target); err != nil {
			return fmt.Errorf("missing Cryptex component %s: %w", name, err)
		}
		relative, err := filepath.Rel(filepath.Dir(filepath.Join(root, name)), target)
		if err != nil {
			return err
		}
		if err := runtimeLink(root, name, relative); err != nil {
			return err
		}
	}
	for name, target := range map[string]string{"etc": "private/etc", "var": "private/var", "tmp": "private/var/tmp"} {
		if err := runtimeLink(root, name, target); err != nil {
			return err
		}
	}
	return nil
}

func runtimeWritePlist(root, relative string, content any) error {
	path := filepath.Join(root, relative)
	if err := os.MkdirAll(filepath.Dir(path), 0755); err != nil {
		return err
	}
	return writePlist(path, content)
}

func runtimeMetadata(root string) error {
	for _, directory := range []string{
		"System/Library/PrivateFrameworks/HDRProcessing.framework",
		"System/Library/PrivateFrameworks/WebCore.framework",
		"private/var/db/iconservices/Library/Caches", "private/var/db/iconservices/Library/Preferences",
		"private/var/installd/Library/Caches", "private/var/run", "private/var/Managed Preferences/mobile",
	} {
		if err := os.MkdirAll(filepath.Join(root, directory), 0755); err != nil {
			return err
		}
	}
	if err := runtimeWritePlist(root, "System/Library/PrivateFrameworks/WebCore.framework/Info.plist", map[string]any{
		"CFBundleIdentifier": "com.apple.WebCore", "CFBundleName": "WebCore",
		"CFBundlePackageType": "FMWK", "CFBundleDevelopmentRegion": "en",
	}); err != nil {
		return err
	}
	if err := copyFile(filepath.Join(root, "private/var/mobile/Library/Preferences/.GlobalPreferences.plist"),
		filepath.Join(root, "private/var/db/iconservices/Library/Preferences/.GlobalPreferences.plist")); err != nil {
		return err
	}
	if err := runtimeLink(root, "Library/Preferences/SystemConfiguration", "../../private/var/preferences/SystemConfiguration"); err != nil {
		return err
	}
	if err := runtimeWritePlist(root, "private/var/Managed Preferences/mobile/com.apple.assistant.support.plist",
		map[string]any{"Offline Dictation Status": map[string]any{}}); err != nil {
		return err
	}
	for _, folder := range []string{"mobile/Library/Preferences", "preferences"} {
		if err := runtimeWritePlist(root, "private/var/"+folder+"/com.apple.audiomxd.plist",
			map[string]any{"Audio/Video": "SystemSoundsAndHaptics~Default"}); err != nil {
			return err
		}
	}
	autofill := "System/Library/PrivateFrameworks/AutoFillUI.framework"
	for name, content := range map[string]any{
		"Info.plist":                   map[string]any{"CFBundleIdentifier": "com.apple.AutoFillUI", "CFBundleExecutable": "AutoFillUI", "CFBundlePackageType": "FMWK"},
		"ABAutoCompleteMappings.plist": map[string]any{"Mappings": []any{}},
	} {
		path := autofill + "/" + name
		if _, err := os.Stat(filepath.Join(root, path)); os.IsNotExist(err) {
			if err := runtimeWritePlist(root, path, content); err != nil {
				return err
			}
		} else if err != nil {
			return err
		}
	}
	if err := runtimeBrowserMetadata(root); err != nil {
		return err
	}
	if err := os.RemoveAll(filepath.Join(root, "System/Library/Audio/Plug-Ins/HAL/BTAudioHALPlugin.driver")); err != nil {
		return err
	}
	icons := filepath.Join(root, "System/Library/PrivateFrameworks/CarPlayUIServices.framework/Icons")
	if entries, err := os.ReadDir(icons); err == nil {
		for _, entry := range entries {
			if !strings.HasPrefix(entry.Name(), "com.apple.") {
				if err := os.RemoveAll(filepath.Join(icons, entry.Name())); err != nil {
					return err
				}
			}
		}
	} else if !os.IsNotExist(err) {
		return err
	}
	return nil
}

func runtimeBrowserMetadata(root string) error {
	metadata := "System/Library/Frameworks/BrowserEngineKit.framework/Info.plist"
	if _, err := os.Stat(filepath.Join(root, metadata)); err == nil {
		return nil
	} else if !os.IsNotExist(err) {
		return err
	}
	extensions := filepath.Join(root, "System/Library/ExtensionKit/Extensions")
	entries, err := os.ReadDir(extensions)
	if err != nil {
		return err
	}
	points := map[string]any{}
	framework := map[string]any{"CFBundleIdentifier": "com.apple.BrowserEngineKit", "CFBundleExecutable": "BrowserEngineKit", "CFBundleName": "BrowserEngineKit", "CFBundlePackageType": "FMWK"}
	for _, entry := range entries {
		if !strings.HasSuffix(entry.Name(), ".appex") {
			continue
		}
		raw, err := os.ReadFile(filepath.Join(extensions, entry.Name(), "Info.plist"))
		if err != nil {
			return err
		}
		var info map[string]any
		if _, err := plist.Unmarshal(raw, &info); err != nil {
			return err
		}
		attributes, _ := info["EXAppExtensionAttributes"].(map[string]any)
		point, _ := attributes["EXExtensionPointIdentifier"].(string)
		if !strings.HasPrefix(point, "com.apple.web-browser-engine.") {
			continue
		}
		for _, key := range []string{"CFBundleSupportedPlatforms", "DTPlatformName"} {
			if _, exists := framework[key]; !exists {
				if value, exists := info[key]; exists {
					framework[key] = value
				}
			}
		}
		points[point] = map[string]any{"EXExtensionPointIsPublic": true, "NSExtension": map[string]any{
			"NSExtensionPointIdentifier": point, "NSExtensionAttributes": map[string]any{"NSExtensionPointName": point, "NSExtensionPointVersion": "1.0"}}}
	}
	if len(points) == 0 {
		return nil
	}
	framework["NSExtensionSDK"] = points
	return runtimeWritePlist(root, metadata, framework)
}
