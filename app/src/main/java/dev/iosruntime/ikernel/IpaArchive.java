// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import org.json.JSONObject;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.io.RandomAccessFile;
import java.io.SequenceInputStream;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.nio.file.attribute.PosixFilePermissions;
import java.util.ArrayList;
import java.util.Base64;
import java.util.Enumeration;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.zip.ZipEntry;
import java.util.zip.ZipFile;

/** IPA bundle inspection, extraction and MobileContainerManager metadata. */
final class IpaArchive {
    private IpaArchive() {}

    static JSONObject inspect(File ipa) throws Exception {
        try (ZipFile archive = new ZipFile(ipa)) {
            Enumeration<? extends ZipEntry> entries = archive.entries();
            while (entries.hasMoreElements()) {
                ZipEntry entry = entries.nextElement();
                String[] parts = entry.getName().split("/", -1);
                if (parts.length != 3 || !parts[0].equals("Payload")
                        || !parts[1].endsWith(".app") || !parts[2].equals("Info.plist")) continue;
                Map<String, Object> plist = IpaPlist.read(read(archive, entry));
                String identifier = text(plist, "CFBundleIdentifier");
                String executable = text(plist, "CFBundleExecutable");
                if (!identifier.matches("[A-Za-z0-9.-]+")) throw new IOException("missing or invalid CFBundleIdentifier");
                if (executable.isEmpty() || executable.equals(".") || executable.equals("..") || executable.contains("/")) {
                    throw new IOException("invalid CFBundleExecutable");
                }
                String name = text(plist, "CFBundleDisplayName");
                if (name.isEmpty()) name = text(plist, "CFBundleName");
                if (name.isEmpty()) name = executable;
                String version = text(plist, "CFBundleShortVersionString");
                if (version.isEmpty()) version = text(plist, "CFBundleVersion");
                JSONObject result = new JSONObject();
                result.put("id", identifier).put("name", name).put("version", version)
                        .put("executable", executable).put("bundle", parts[1]);
                capability(result, plist, "location", "NSLocationWhenInUseUsageDescription", "NSLocationAlwaysAndWhenInUseUsageDescription", "NSLocationAlwaysUsageDescription", "NSLocationUsageDescription");
                capability(result, plist, "motion", "NSMotionUsageDescription");
                capability(result, plist, "microphone", "NSMicrophoneUsageDescription");
                capability(result, plist, "bluetooth", "NSBluetoothAlwaysUsageDescription", "NSBluetoothPeripheralUsageDescription");
                ZipEntry binary = archive.getEntry("Payload/" + parts[1] + "/" + executable);
                if (binary == null) throw new IOException("missing application executable");
                byte[] entitlements;
                try (InputStream input = archive.getInputStream(binary)) {
                    entitlements = executableEntitlements(input, binary.getSize());
                }
                if (entitlements != null && entitlements.length != 0) {
                    result.put("entitlements", Base64.getEncoder().encodeToString(entitlements));
                }
                return result;
            }
        }
        throw new IOException("expected Payload/<application>.app/Info.plist in the IPA");
    }

    static void extract(File ipa, JSONObject info, File directory) throws Exception {
        String[] existing = directory.list();
        if (existing == null) throw new IOException("cannot read staging directory " + directory);
        if (existing.length != 0) throw new IOException("staging directory must be empty");
        String bundleName = info.getString("bundle");
        String prefix = "Payload/" + bundleName + "/";
        Path bundle = directory.toPath().resolve(bundleName);
        Files.createDirectory(bundle);
        chmod(bundle, true);
        Map<String, Integer> modes = zipModes(ipa);
        List<Path[]> links = new ArrayList<>();
        try (ZipFile archive = new ZipFile(ipa)) {
            Enumeration<? extends ZipEntry> entries = archive.entries();
            while (entries.hasMoreElements()) {
                ZipEntry entry = entries.nextElement();
                if (!entry.getName().startsWith(prefix)) continue;
                String relative = entry.getName().substring(prefix.length());
                if (relative.isEmpty()) continue;
                if (relative.startsWith("/") || ("/" + relative + "/").contains("/../")) {
                    throw new IOException("invalid IPA member " + entry.getName());
                }
                Path target = bundle.resolve(relative);
                int mode = modes.getOrDefault(entry.getName(), 0);
                if (entry.isDirectory() || (mode & 0170000) == 0040000) {
                    directories(target);
                    continue;
                }
                directories(target.getParent());
                if ((mode & 0170000) == 0120000) {
                    String value = new String(read(archive, entry), StandardCharsets.UTF_8);
                    Path link = Paths.get(value);
                    Path resolved = Paths.get(relative).getParent();
                    resolved = (resolved == null ? link : resolved.resolve(link)).normalize();
                    if (link.isAbsolute() || resolved.toString().equals("..") || resolved.startsWith("..")) {
                        throw new IOException("IPA link leaves bundle: " + entry.getName());
                    }
                    links.add(new Path[] {target, link});
                } else {
                    try (InputStream input = archive.getInputStream(entry)) {
                        Files.copy(input, target, java.nio.file.StandardCopyOption.REPLACE_EXISTING);
                    }
                    chmod(target, (mode & 0111) != 0 || relative.equals(info.getString("executable")));
                }
            }
        }
        for (Path[] link : links) Files.createSymbolicLink(link[0], link[1]);
    }

    static void metadata(File directory, String identifier, String uuid, int kind) throws Exception {
        if (kind != 1 && kind != 2) throw new IOException("container class must be 1 or 2");
        Map<String, Object> data = new LinkedHashMap<>();
        data.put("MCMMetadataIdentifier", identifier);
        data.put("MCMMetadataUUID", uuid);
        data.put("MCMMetadataContentClass", kind);
        data.put("MCMMetadataSchemaVersion", 1);
        if (kind == 1) {
            data.put("MCMMetadataActiveDPClass", -1);
            data.put("MCMMetadataCreator", "com.apple.mobile.installd");
            Map<String, Object> info = new LinkedHashMap<>();
            info.put("com.apple.MobileInstallation.ContentProtectionClass", -1);
            data.put("MCMMetadataInfo", info);
            Map<String, Object> ownership = new LinkedHashMap<>();
            ownership.put("gid", 33);
            ownership.put("mode", "u+rwx,g+rx,o+rx");
            ownership.put("uid", 33);
            ownership.put("version", 1);
            data.put("MCMMetadataOwnership", ownership);
            data.put("MCMMetadataVersion", 11);
        }
        directories(directory.toPath());
        Path output = directory.toPath().resolve(".com.apple.mobile_container_manager.metadata.plist");
        Files.write(output, IpaPlist.write(data));
        chmod(output, false);
    }

    private static byte[] executableEntitlements(InputStream input, long length) throws Exception {
        if (length < 8) throw new IOException("expected an arm64 Mach-O for iOS");
        byte[] prefix = IpaEntitlements.bytes(input, 8);
        ByteBuffer header = ByteBuffer.wrap(prefix).order(ByteOrder.BIG_ENDIAN);
        int magic = header.getInt(0);
        if (magic != 0xcafebabe && magic != 0xcafebabf) {
            return IpaEntitlements.read(new SequenceInputStream(new ByteArrayInputStream(prefix), input), length);
        }
        boolean wide = magic == 0xcafebabf;
        int width = wide ? 32 : 20;
        long count = unsigned(header.getInt(4));
        if (count > (length - 8) / width) throw new IOException("invalid fat Mach-O table");
        long offset = -1, size = 0;
        for (long i = 0; i < count; i++) {
            ByteBuffer arch = ByteBuffer.wrap(IpaEntitlements.bytes(input, width)).order(ByteOrder.BIG_ENDIAN);
            if (offset >= 0 || arch.getInt(0) != 0x100000c || (arch.getInt(4) & 0xffffff) == 2) continue;
            offset = wide ? arch.getLong(8) : unsigned(arch.getInt(8));
            size = wide ? arch.getLong(16) : unsigned(arch.getInt(12));
            if (offset < 0 || size < 0 || offset > length || size > length - offset)
                throw new IOException("invalid fat Mach-O slice");
        }
        if (offset < 0) throw new IOException("expected an ordinary arm64 Mach-O slice");
        long position = 8 + count * width;
        if (offset < position) throw new IOException("invalid fat Mach-O slice");
        IpaEntitlements.skip(input, offset - position);
        return IpaEntitlements.read(input, size);
    }

    private static String text(Map<String, Object> info, String key) {
        Object value = info.get(key);
        return value instanceof String ? (String) value : "";
    }

    private static void capability(JSONObject result, Map<String, Object> info, String name, String... keys) throws Exception {
        for (String key : keys) if (!text(info, key).trim().isEmpty()) {
            result.put(name, true);
            return;
        }
    }

    private static byte[] read(ZipFile archive, ZipEntry entry) throws IOException {
        try (InputStream input = archive.getInputStream(entry); ByteArrayOutputStream output = new ByteArrayOutputStream()) {
            byte[] buffer = new byte[65536];
            int count;
            while ((count = input.read(buffer)) != -1) output.write(buffer, 0, count);
            return output.toByteArray();
        }
    }

    private static void directories(Path path) throws IOException {
        if (Files.isDirectory(path)) return;
        Path parent = path.getParent();
        if (parent != null) directories(parent);
        Files.createDirectory(path);
        chmod(path, true);
    }

    private static void chmod(Path path, boolean executable) throws IOException {
        Files.setPosixFilePermissions(path, PosixFilePermissions.fromString(executable ? "rwxr-xr-x" : "rw-r--r--"));
    }

    private static long unsigned(int value) { return value & 0xffffffffL; }

    // ZipEntry does not expose Unix permission bits; read them from the central directory.
    private static Map<String, Integer> zipModes(File ipa) throws IOException {
        Map<String, Integer> result = new HashMap<>();
        try (RandomAccessFile input = new RandomAccessFile(ipa, "r")) {
            int length = (int) Math.min(input.length(), 65557);
            byte[] tail = new byte[length];
            input.seek(input.length() - length);
            input.readFully(tail);
            ByteBuffer end = ByteBuffer.wrap(tail).order(ByteOrder.LITTLE_ENDIAN);
            int eocd = length - 22;
            while (eocd >= 0 && (end.getInt(eocd) != 0x06054b50 || eocd + 22 + (end.getShort(eocd + 20) & 0xffff) != length)) eocd--;
            if (eocd < 0) throw new IOException("missing ZIP central directory");
            long count = end.getShort(eocd + 10) & 0xffff;
            long offset = unsigned(end.getInt(eocd + 16));
            if (count == 0xffff || offset == 0xffffffffL) {
                long locator = input.length() - length + eocd - 20;
                if (locator < 0) throw new IOException("missing ZIP64 locator");
                input.seek(locator);
                byte[] bytes = new byte[20];
                input.readFully(bytes);
                ByteBuffer zip64 = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN);
                if (zip64.getInt(0) != 0x07064b50) throw new IOException("missing ZIP64 locator");
                input.seek(zip64.getLong(8));
                bytes = new byte[56];
                input.readFully(bytes);
                zip64 = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN);
                if (zip64.getInt(0) != 0x06064b50) throw new IOException("invalid ZIP64 directory");
                count = zip64.getLong(32);
                offset = zip64.getLong(48);
            }
            input.seek(offset);
            for (long i = 0; i < count; i++) {
                byte[] header = new byte[46];
                input.readFully(header);
                ByteBuffer central = ByteBuffer.wrap(header).order(ByteOrder.LITTLE_ENDIAN);
                if (central.getInt(0) != 0x02014b50) throw new IOException("invalid ZIP central directory entry");
                int nameLength = central.getShort(28) & 0xffff;
                byte[] name = new byte[nameLength];
                input.readFully(name);
                int platform = (central.getShort(4) & 0xffff) >>> 8;
                int mode = platform == 3 || platform == 19 ? central.getInt(38) >>> 16 : 0;
                result.put(new String(name, StandardCharsets.UTF_8), mode);
                input.seek(input.getFilePointer() + (central.getShort(30) & 0xffff) + (central.getShort(32) & 0xffff));
            }
        }
        return result;
    }
}
