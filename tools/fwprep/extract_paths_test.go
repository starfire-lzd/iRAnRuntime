// SPDX-License-Identifier: GPL-3.0-or-later

package main

import (
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	apfs "github.com/blacktop/go-apfs"
	"github.com/blacktop/go-apfs/types"
)

func TestExtractPathSelection(t *testing.T) {
	filter := selectedEntries([]string{"System/Library/Fonts", "usr/lib/dyld"})
	for _, test := range []struct {
		dir         string
		names, want []string
	}{
		{"", []string{"System", "usr", "private"}, []string{"System", "usr"}},
		{"System", []string{"Library", "LibraryExtra"}, []string{"Library"}},
		{"System/Library", []string{"Fonts", "FontsExtra", "Frameworks"}, []string{"Fonts"}},
		{"System/Library/Fonts", []string{"Core", "font.ttf"}, []string{"Core", "font.ttf"}},
		{"usr/lib", []string{"dyld", "dyldExtra", "libc.dylib"}, []string{"dyld"}},
	} {
		entries := make([]apfs.Entry, len(test.names))
		for i, name := range test.names {
			entries[i].Name = name
		}
		got := filter(test.dir, entries)
		names := make([]string, len(got))
		for i, entry := range got {
			names[i] = entry.Name
		}
		if !reflect.DeepEqual(names, test.want) {
			t.Errorf("%s: got %v, want %v", test.dir, names, test.want)
		}
	}
}

func TestExtractArguments(t *testing.T) {
	for _, test := range []struct {
		args []string
		want extractArgs
	}{
		{[]string{"image", "dest"}, extractArgs{image: "image", dest: "dest"}},
		{[]string{"image", "dest", "System"}, extractArgs{image: "image", dest: "dest", from: "System"}},
		{[]string{"-paths", "paths.txt", "image", "dest"}, extractArgs{image: "image", dest: "dest", paths: "paths.txt"}},
	} {
		got, err := parseExtractArgs(test.args)
		if err != nil || got != test.want {
			t.Errorf("%v: got %v, %v", test.args, got, err)
		}
	}
	for _, args := range [][]string{{}, {"image"}, {"-paths", "paths.txt", "image", "dest", "System"}} {
		if _, err := parseExtractArgs(args); err == nil {
			t.Errorf("accepted %v", args)
		}
	}
}

func TestExtractPathList(t *testing.T) {
	file := filepath.Join(t.TempDir(), "paths")
	if err := os.WriteFile(file, []byte("\nSystem/Library/Fonts\nusr/lib/dyld\n\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	got, err := readExtractPaths(file)
	if err != nil || !reflect.DeepEqual(got, []string{"System/Library/Fonts", "usr/lib/dyld"}) {
		t.Fatalf("got %v, %v", got, err)
	}
	for _, content := range []string{"\n", "/System", "../System"} {
		if err := os.WriteFile(file, []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
		if _, err := readExtractPaths(file); err == nil {
			t.Errorf("accepted %q", content)
		}
	}
}

func TestExtractSelectedFile(t *testing.T) {
	root := t.TempDir()
	v := testVolume{
		dirs: map[uint64][]apfs.Entry{
			1: {{ID: 2, Name: "usr", Type: uint16(types.DT_DIR)}},
			2: {{ID: 3, Name: "dyld", Type: uint16(types.DT_REG)}, {ID: 4, Name: "other", Type: uint16(types.DT_REG)}},
		},
		files: map[uint64]*apfs.File{
			2: {Mode: os.ModeDir | 0o755},
			3: {Mode: 0o755, ReaderAt: strings.NewReader("loader"), Size: 6},
		},
	}
	e := &extractor{extractOptions: extractOptions{filter: selectedEntries([]string{"usr/dyld"})}, jobs: make(chan fileJob, 4), first: map[uint64]*fileTarget{}}
	if err := e.dir(v, 1, root, "", nil); err != nil {
		t.Fatal(err)
	}
	close(e.jobs)
	for job := range e.jobs {
		if err := e.unpack(v, make([]byte, 16), job); err != nil {
			t.Fatal(err)
		}
	}
	if err := e.finish(); err != nil {
		t.Fatal(err)
	}
	file := filepath.Join(root, "usr/dyld")
	b, err := os.ReadFile(file)
	if err != nil || string(b) != "loader" {
		t.Fatalf("got %q, %v", b, err)
	}
	info, err := os.Stat(file)
	if err != nil || info.Mode().Perm() != 0o755 {
		t.Fatalf("mode: %v, %v", info, err)
	}
	if _, err := os.Stat(filepath.Join(root, "usr/other")); !os.IsNotExist(err) {
		t.Fatalf("unselected file: %v", err)
	}
}
