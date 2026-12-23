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
import java.util.zip.GZIPInputStream;

/** Releases the files owned by the APK while retaining guest application Data. */
final class RuntimeAssets {
    private static String assetPath(String path) {
        StringBuilder result = new StringBuilder("runtime-files/");
        for (String part : path.split("/")) result.append("f-").append(part).append('/');
        result.setLength(result.length() - 1);
        return result.append(".rtd").toString();
    }
    static void install(Context context, File base) throws IOException, JSONException, ErrnoException {
        base.mkdirs();
        File root = new File(base, "root");
        root.mkdirs();
        String bundled;
        try (InputStream input = context.getAssets().open("runtime-manifest.json")) {
            bundled = new String(input.readAllBytes(), StandardCharsets.UTF_8);
        }
        File installedFile = new File(base, "runtime-manifest.json");
        JSONObject current = new JSONObject(bundled);
        JSONObject previous = installedFile.isFile()
                ? new JSONObject(new String(Files.readAllBytes(installedFile.toPath()), StandardCharsets.UTF_8)) : new JSONObject();
        int copied = 0;
        byte[] buffer = new byte[256 * 1024];
        Iterator<String> paths = current.keys();
        while (paths.hasNext()) {
            String path = paths.next();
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
                    while ((count = input.read(buffer)) != -1) output.write(buffer, 0, count);
                }
                Files.move(temporary.toPath(), destination, StandardCopyOption.REPLACE_EXISTING);
                copied++;
            }
            if (!"link".equals(kind)) {
                Os.chmod(target.getPath(), entry.getInt("mode"));
                Files.setLastModifiedTime(destination, java.nio.file.attribute.FileTime.fromMillis(entry.getLong("mtime") / 1000000));
            }
        }
        paths = previous.keys();
        while (paths.hasNext()) {
            String path = paths.next();
            if (!current.has(path) && !previous.getJSONObject(path).optBoolean("seed", false) && !"directory".equals(previous.getJSONObject(path).getString("kind")))
                Files.deleteIfExists(new File(root, path).toPath());
        }
        Path keychains = new File(root, "private/var/Keychains").toPath();
        Path library = new File(root, "Library/Keychains").toPath();
        if (Files.isDirectory(library, LinkOption.NOFOLLOW_LINKS)) {
            Files.move(library, keychains);
        }
        Files.createDirectories(keychains);
        Os.chmod(keychains.toString(), 0700);
        if (!Files.isSymbolicLink(library)) Os.symlink("../private/var/Keychains", library.toString());
        File temporary = new File(base, "runtime-manifest.json.new");
        Files.write(temporary.toPath(), bundled.getBytes(StandardCharsets.UTF_8));
        Files.move(temporary.toPath(), installedFile.toPath(), StandardCopyOption.REPLACE_EXISTING);
        android.util.Log.i("AmapRuntime", "Runtime assets: updated " + copied + " files");
    }
}
