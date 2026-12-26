// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import android.content.Context;
import android.system.ErrnoException;
import android.system.Os;
import org.json.*;
import java.io.*;
import java.nio.charset.StandardCharsets;
import java.nio.file.*;
import java.util.Iterator;
import java.util.ArrayList;
import java.util.Collections;
import java.util.zip.GZIPInputStream;

/** Releases the files owned by the APK while retaining guest application Data. */
final class RuntimeAssets {
    private static String assetPath(String path) {
        StringBuilder result = new StringBuilder("runtime-files/");
        for (String part : path.split("/")) result.append("f-").append(part).append('/');
        result.setLength(result.length() - 1);
        return result.append(".rtd").toString();
    }
    private static void checkInterrupted() throws InterruptedIOException {
        if (Thread.currentThread().isInterrupted()) throw new InterruptedIOException("运行环境准备已停止");
    }
    static void install(Context context, File base, java.util.function.Consumer<String> progress)
            throws IOException, JSONException, ErrnoException {
        install(context, base, progress, false);
    }
    static void repair(Context context, File base, java.util.function.Consumer<String> progress)
            throws IOException, JSONException, ErrnoException {
        install(context, base, progress, true);
    }
    private static void install(Context context, File base, java.util.function.Consumer<String> progress, boolean repair)
            throws IOException, JSONException, ErrnoException {
        checkInterrupted();
        String apk;
        try {
            android.content.pm.PackageInfo info = context.getPackageManager().getPackageInfo(context.getPackageName(), 0);
            apk = info.lastUpdateTime + ":" + info.getLongVersionCode();
        } catch (android.content.pm.PackageManager.NameNotFoundException error) {
            throw new IOException("无法读取运行环境版本", error);
        }
        File completed = new File(base, "runtime-assets-installed");
        File installedFile = new File(base, "runtime-manifest.json");
        File root = new File(base, "root");
        if (!repair && root.isDirectory() && installedFile.isFile() && completed.isFile()
                && apk.equals(new String(Files.readAllBytes(completed.toPath()), StandardCharsets.UTF_8))) {
            progress.accept("运行资源已就绪");
            return;
        }
        Files.deleteIfExists(completed.toPath());
        progress.accept("正在读取运行资源");
        base.mkdirs();
        root.mkdirs();
        String bundled;
        try (InputStream input = context.getAssets().open("runtime-manifest.json")) {
            bundled = new String(input.readAllBytes(), StandardCharsets.UTF_8);
        }
        JSONObject current = new JSONObject(bundled);
        JSONObject previous = installedFile.isFile()
                ? new JSONObject(new String(Files.readAllBytes(installedFile.toPath()), StandardCharsets.UTF_8)) : new JSONObject();
        boolean handOverFirmware = previous.has("System/Library/xpc/launchd.plist")
                && !current.has("System/Library/xpc/launchd.plist")
                && !new File(base, "apple-firmware-pending").exists() && RuntimeFirmware.complete(root);
        ArrayList<String> retired = new ArrayList<>();
        Iterator<String> previousPaths = previous.keys();
        while (previousPaths.hasNext()) {
            String path = previousPaths.next();
            JSONObject old = previous.getJSONObject(path);
            if (!handOverFirmware && !old.optBoolean("seed", false) && (!current.has(path)
                    || !old.getString("kind").equals(current.getJSONObject(path).getString("kind"))))
                retired.add(path);
        }
        retired.sort((left, right) -> Integer.compare(Paths.get(right).getNameCount(), Paths.get(left).getNameCount()));
        for (String path : retired) {
            checkInterrupted();
            try {
                Files.deleteIfExists(new File(root, path).toPath());
            } catch (DirectoryNotEmptyException retained) {
                // Unmanaged files and seeded data keep their containing directory.
            }
        }
        ArrayList<String> directories = new ArrayList<>();
        Iterator<String> directoryPaths = current.keys();
        while (directoryPaths.hasNext()) {
            String path = directoryPaths.next();
            if ("directory".equals(current.getJSONObject(path).getString("kind"))) directories.add(path);
        }
        Collections.sort(directories);
        for (String path : directories) {
            checkInterrupted();
            JSONObject entry = current.getJSONObject(path);
            Path destination = new File(root, path).toPath();
            if (entry.optBoolean("seed", false) && Files.exists(destination, LinkOption.NOFOLLOW_LINKS)) continue;
            if (Files.exists(destination, LinkOption.NOFOLLOW_LINKS)
                    && !Files.isDirectory(destination, LinkOption.NOFOLLOW_LINKS)) Files.delete(destination);
            Files.createDirectories(destination);
        }
        int copied = 0;
        byte[] buffer = new byte[256 * 1024];
        Iterator<String> paths = current.keys();
        int processed = 0;
        long nextProgress = 0;
        while (paths.hasNext()) {
            checkInterrupted();
            String path = paths.next();
            processed++;
            long now = System.nanoTime();
            if (now >= nextProgress || processed == current.length()) {
                progress.accept("正在准备运行资源 " + processed + "/" + current.length());
                nextProgress = now + 150_000_000L;
            }
            JSONObject entry = current.getJSONObject(path);
            File target = new File(root, path);
            Path destination = target.toPath();
            boolean exists = Files.exists(destination, LinkOption.NOFOLLOW_LINKS);
            if (exists && entry.optBoolean("seed", false)) continue;
            if (exists && entry.toString().equals(String.valueOf(previous.opt(path)))
                    && (!"file".equals(entry.getString("kind")) || target.length() == entry.getLong("size")
                        && target.lastModified() == entry.getLong("mtime") / 1000000)) continue;
            String kind = entry.getString("kind");
            if ("directory".equals(kind)) {
                if (exists && !Files.isDirectory(destination, LinkOption.NOFOLLOW_LINKS)) Files.delete(destination);
                target.mkdirs();
            } else if ("link".equals(kind)) {
                target.getParentFile().mkdirs();
                Files.deleteIfExists(destination);
                Os.symlink(entry.getString("target"), target.getPath());
            } else {
                target.getParentFile().mkdirs();
                File temporary = new File(target.getPath() + ".apk-new");
                try (InputStream input = new GZIPInputStream(context.getAssets().open(assetPath(path)), 64 * 1024);
                     OutputStream output = new FileOutputStream(temporary)) {
                    int count;
                    while ((count = input.read(buffer)) != -1) {
                        checkInterrupted();
                        output.write(buffer, 0, count);
                    }
                    checkInterrupted();
                } catch (IOException error) {
                    Files.deleteIfExists(temporary.toPath());
                    throw error;
                }
                Files.move(temporary.toPath(), destination, StandardCopyOption.REPLACE_EXISTING);
                copied++;
            }
            if (!"link".equals(kind)) {
                Os.chmod(target.getPath(), entry.getInt("mode"));
                Files.setLastModifiedTime(destination, java.nio.file.attribute.FileTime.fromMillis(entry.getLong("mtime") / 1000000));
            }
        }
        Path keychains = new File(root, "private/var/Keychains").toPath();
        Path library = new File(root, "Library/Keychains").toPath();
        if (Files.isDirectory(library, LinkOption.NOFOLLOW_LINKS)) {
            Files.move(library, keychains);
        }
        Files.createDirectories(keychains);
        Os.chmod(keychains.toString(), 0700);
        Files.createDirectories(library.getParent());
        if (!Files.isSymbolicLink(library)) Os.symlink("../private/var/Keychains", library.toString());
        checkInterrupted();
        File temporary = new File(base, "runtime-manifest.json.new");
        Files.write(temporary.toPath(), bundled.getBytes(StandardCharsets.UTF_8));
        Files.move(temporary.toPath(), installedFile.toPath(), StandardCopyOption.REPLACE_EXISTING);
        checkInterrupted();
        Path completedTemporary = new File(base, "runtime-assets-installed.new").toPath();
        Files.write(completedTemporary, apk.getBytes(StandardCharsets.UTF_8));
        Files.move(completedTemporary, completed.toPath(), StandardCopyOption.REPLACE_EXISTING);
        android.util.Log.i("AndroidRuntime", "Runtime assets: updated " + copied + " files");
    }
}
