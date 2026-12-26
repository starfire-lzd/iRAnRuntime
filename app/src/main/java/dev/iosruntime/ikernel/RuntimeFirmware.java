// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import android.content.Context;
import java.io.*;
import java.nio.charset.StandardCharsets;
import java.nio.file.*;
import java.nio.file.attribute.BasicFileAttributes;
import java.util.function.Consumer;

/** Prepares Apple's firmware on the device after the user's consent. */
final class RuntimeFirmware {
    static final String CONSENT = "apple-firmware-consent";
    private static final String BUILD = "24B156";
    private static final String URL = "https://updates.cdn-apple.com/2026FallFCS/c88fcdd7-5c0b-4f57-81f3-42fc081327fc/iPhone14,7_27.2.1_24B156_Restore.ipsw";
    private static final String[] MEMBERS = {"141-10327-223.dmg.aea", "141-09773-235.dmg.aea", "Firmware/all_flash/DeviceTree.d27ap.im4p"};
    private static final long[] SIZES = {8388608000L, 2415919104L, 51568L};
    private static volatile FirmwareArchive download;
    private static volatile Process process;

    static void stop() {
        FirmwareArchive d = download; if (d != null) d.stop();
        Process p = process; if (p != null) p.destroyForcibly();
    }
    private static void check() throws InterruptedIOException {
        if (Thread.currentThread().isInterrupted()) throw new InterruptedIOException("固件准备已停止");
    }
    static boolean complete(File root) {
        return new File(root, "System/Library/xpc/launchd.plist").isFile()
                && new File(root, "System/Library/Caches/idroid/registry.bin").length() > 0
                && (new File(root, "private/preboot/Cryptexes/OS/System/Library/Caches/com.apple.dyld/dyld_shared_cache_arm64e").length() > 0
                    || new File(root, "System/Library/Caches/com.apple.dyld/dyld_shared_cache_arm64e").length() > 0);
    }
    static boolean isReady(Context context) {
        File base = RuntimeStorage.base(context);
        return !new File(base, "apple-firmware-pending").exists() && complete(new File(base, "root"));
    }
    static boolean ensure(Context context, File base, Consumer<String> report) throws IOException, InterruptedException {
        check();
        if (isReady(context)) return false;
        if (!RuntimeStorage.settings(context).getBoolean(CONSENT, false))
            throw new IOException("请先确认 Apple 固件下载与使用提示");
        Files.createDirectories(base.toPath());
        File pending = new File(base, "apple-firmware-pending");
        Files.write(pending.toPath(), BUILD.getBytes(StandardCharsets.UTF_8));
        File firmware = new File(base, "firmware"), staging = new File(base, "firmware-root-staging");
        long have = 0;
        for (String name : MEMBERS) {
            File target = new File(firmware, new File(name).getName());
            have += target.exists() ? target.length() : new File(target + ".part").length();
        }
        // The images and prepared root coexist; completed image bytes already occupy storage.
        if (base.getUsableSpace() + have < 25L * 1024 * 1024 * 1024)
            throw new IOException("准备固件需要至少 25 GiB 可用空间（已下载部分计入）");
        try {
            report.accept("正在连接 Apple 固件服务器");
            download = new FirmwareArchive(URL, 11435790353L, MEMBERS, SIZES);
            download.download(firmware, report);
            check();
            File resources = new File(base, "setup");
            Files.createDirectories(resources.toPath());
            for (String name : new String[]{"os-paths.txt", "cryptex-paths.txt", "prepare-data.sh"}) {
                try (InputStream in = context.getAssets().open("runtime-setup/" + name)) {
                    Files.copy(in, new File(resources, name).toPath(), StandardCopyOption.REPLACE_EXISTING);
                }
            }
            remove(staging.toPath());
            report.accept("正在准备 iOS 系统文件");
            ProcessBuilder builder = new ProcessBuilder(context.getApplicationInfo().nativeLibraryDir + "/libfwprep.so", "runtime",
                    "-firmware", firmware.getPath(), "-root", staging.getPath(), "-resources", resources.getPath());
            builder.directory(base).redirectError(new File(base, "fwprep.log"));
            process = builder.start();
            check();
            boolean finished = false;
            try (BufferedReader reader = new BufferedReader(new InputStreamReader(process.getInputStream(), StandardCharsets.UTF_8))) {
                String step = "系统";
                for (String line; (line = reader.readLine()) != null;) {
                    check();
                    if (line.startsWith("step ")) {
                        step = line.substring(5); finished |= step.equals("done");
                        report.accept("正在准备固件：" + step);
                    } else if (line.startsWith("progress ")) report.accept("正在准备固件：" + step + " " + line.substring(9));
                    else if (line.startsWith("error ")) report.accept("固件准备：" + line.substring(6));
                }
            }
            int exit = process.waitFor(); check();
            if (exit != 0 || !finished || !complete(staging))
                throw new IOException("固件准备失败（退出码 " + exit + "），详情见 " + new File(base, "fwprep.log"));
            report.accept("正在安装固件并保留应用数据");
            Files.deleteIfExists(new File(base, "runtime-assets-installed").toPath());
            merge(staging.toPath(), new File(base, "root").toPath());
            check();
            Files.delete(pending.toPath());
            for (String member : MEMBERS) {
                File target = new File(firmware, new File(member).getName());
                Files.deleteIfExists(target.toPath());
                Files.deleteIfExists(new File(target + ".key").toPath());
            }
            return true;
        } finally {
            download = null;
            Process p = process; process = null;
            if (p != null && p.isAlive()) p.destroyForcibly();
            remove(staging.toPath());
        }
    }
    private static void merge(Path source, Path root) throws IOException {
        Files.walkFileTree(source, new SimpleFileVisitor<Path>() {
            @Override public FileVisitResult preVisitDirectory(Path path, BasicFileAttributes attrs) throws IOException {
                check(); Path target = root.resolve(source.relativize(path));
                if (Files.exists(target, LinkOption.NOFOLLOW_LINKS) && !Files.isDirectory(target, LinkOption.NOFOLLOW_LINKS)) Files.delete(target);
                if (!Files.exists(target, LinkOption.NOFOLLOW_LINKS)) Files.copy(path, target, StandardCopyOption.COPY_ATTRIBUTES);
                return FileVisitResult.CONTINUE;
            }
            @Override public FileVisitResult visitFile(Path path, BasicFileAttributes attrs) throws IOException {
                check(); Path relative = source.relativize(path), target = root.resolve(relative);
                // Runtime app containers and mutable Data seeds belong to their existing users.
                if (relative.startsWith("private/var") && Files.exists(target, LinkOption.NOFOLLOW_LINKS)) return FileVisitResult.CONTINUE;
                Files.move(path, target, StandardCopyOption.REPLACE_EXISTING); return FileVisitResult.CONTINUE;
            }
        });
    }
    private static void remove(Path path) throws IOException {
        if (!Files.exists(path, LinkOption.NOFOLLOW_LINKS)) return;
        Files.walkFileTree(path, new SimpleFileVisitor<Path>() {
            @Override public FileVisitResult visitFile(Path file, BasicFileAttributes attrs) throws IOException { Files.delete(file); return FileVisitResult.CONTINUE; }
            @Override public FileVisitResult postVisitDirectory(Path dir, IOException error) throws IOException {
                if (error != null) throw error; Files.delete(dir); return FileVisitResult.CONTINUE;
            }
        });
    }
}
