// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import android.content.Context;
import android.system.Os;
import org.json.JSONArray;
import org.json.JSONObject;
import java.io.File;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.List;
import java.util.UUID;
import java.util.stream.Stream;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.TimeUnit;

/** Owns user-installed bundles and their persistent data containers. */
final class AppManager {
    private static final Object LOCK = new Object();
    private static final String BUNDLES = "/private/var/containers/Bundle/Application/";
    private static final String DATA = "/private/var/mobile/Containers/Data/Application/";
    private final File root, records;
    AppManager(Context context) {
        root = new File(RuntimeStorage.base(context), "root");
        records = new File(root, "private/var/tmp");
    }

    JSONObject inspect(File ipa) throws Exception {
        return IpaArchive.inspect(ipa);
    }

    List<JSONObject> list() throws Exception {
        JSONArray users = published;
        if (users == null) users = read("runtime-users.json");
        List<JSONObject> result = new ArrayList<>();
        for (int i = 0; i < users.length(); i++) result.add(users.getJSONObject(i));
        return result;
    }

    JSONObject install(File ipa, JSONObject info) throws Exception {
        synchronized (LOCK) {
            String id = info.getString("id");
            JSONArray users = read("runtime-users.json");
            JSONArray removed = read("runtime-removed.json");
            JSONObject previous = find(users, id);
            String bundleUuid = uuid();
            String dataUuid = previous == null ? uuid() : new File(previous.getString("container")).getName();
            String bundle = info.getString("bundle");
            if (!bundle.endsWith(".app") || !new File(bundle).getName().equals(bundle))
                throw new IOException("无效的应用目录：" + bundle);
            File installed = host(BUNDLES + bundleUuid);
            File data = host(DATA + dataUuid);
            Files.createDirectories(installed.toPath().getParent());
            Files.createDirectory(installed.toPath());
            boolean committed = false;
            JSONObject entry;
            try {
                IpaArchive.extract(ipa, info, installed);
                if (!new File(installed, bundle).isDirectory()) throw new IOException("IPA 未包含应用目录：" + bundle);
                IpaArchive.metadata(installed, id, bundleUuid, 1);
                Os.chmod(installed.getPath(), 0755);
                if (previous == null) {
                    for (String name : new String[]{"Documents", "Library/Caches", "Library/Preferences", "tmp"})
                        Files.createDirectories(new File(data, name).toPath());
                    IpaArchive.metadata(data, id, dataUuid, 2);
                    Os.chmod(data.getPath(), 0755);
                }
                entry = new JSONObject(info.toString());
                entry.put("path", BUNDLES + bundleUuid + "/" + bundle);
                entry.put("container", DATA + dataUuid);
                JSONArray next = without(users, id, true);
                next.put(entry);
                persist(id, next, without(removed, id, false), users, removed);
                committed = true;
            } finally {
                if (!committed) {
                    delete(installed);
                    if (previous == null) delete(data);
                }
            }
            if (previous != null) clean(host(previous.getString("path")).getParentFile());
            return entry;
        }
    }

    void uninstall(String id) throws Exception {
        synchronized (LOCK) {
            JSONArray users = read("runtime-users.json");
            JSONObject entry = find(users, id);
            if (entry == null) throw new IOException("未安装的用户应用：" + id);
            JSONArray removed = read("runtime-removed.json");
            JSONArray nextRemoved = without(removed, id, false);
            nextRemoved.put(id);
            persist(id, without(users, id, true), nextRemoved, users, removed);
            clean(host(entry.getString("path")).getParentFile());
            clean(host(entry.getString("container")));
        }
    }

    private void persist(String id, JSONArray users, JSONArray removed, JSONArray oldUsers, JSONArray oldRemoved) throws Exception {
        RuntimeControl control = RuntimeService.catalogControl(id);
        published = oldUsers;
        try {
            write("runtime-removed.json", removed);
            write("runtime-users.json", users);
            if (control != null) synchronize(control, id);
        } catch (Exception error) {
            try {
                write("runtime-users.json", oldUsers);
                if (control != null && find(oldUsers, id) == null && find(users, id) != null) {
                    oldRemoved = without(oldRemoved, id, false);
                    oldRemoved.put(id);
                }
                write("runtime-removed.json", oldRemoved);
                if (control != null) synchronize(control, "");
            } catch (Exception rollback) {
                android.util.Log.w("AppManager", "应用目录恢复待重试", rollback);
                error.addSuppressed(rollback);
            }
            throw error;
        } finally {
            published = null;
        }
    }

    // Readers on the UI thread must never wait for a RuntimeControl callback.
    private static volatile JSONArray published;

    void restore(RuntimeControl control, String initialBundle, java.util.function.Consumer<String> done) {
        new Thread(() -> {
            synchronized (LOCK) {
                try {
                    synchronize(control, initialBundle == null ? "" : initialBundle);
                } catch (Exception error) {
                    done.accept("应用目录同步失败：" + error);
                    return;
                }
                done.accept(null);
                if (initialBundle != null) {
                    try {
                        synchronize(control, "");
                    } catch (Exception error) {
                        android.util.Log.w("AppManager", "其余应用目录同步失败", error);
                    }
                }
            }
        }, "Restore application catalog").start();
    }

    private void synchronize(RuntimeControl control, String id) throws Exception {
        CompletableFuture<String> result = new CompletableFuture<>();
        long start = android.os.SystemClock.elapsedRealtime();
        control.syncCatalog(id, result::complete);
        String error = result.get(17, TimeUnit.SECONDS);
        if (error != null) throw new IOException(error);
        android.util.Log.i("AndroidRuntime", "Catalog synchronized " + (id.isEmpty() ? "all" : id)
                + " in " + (android.os.SystemClock.elapsedRealtime() - start) + " ms");
        File pending = new File(records, "runtime-removed.json");
        if (pending.exists() && !pending.delete())
            android.util.Log.w("AppManager", "待注销记录将在下次同步时清理");
    }

    private JSONObject find(JSONArray users, String id) throws Exception {
        for (int i = 0; i < users.length(); i++) {
            JSONObject entry = users.getJSONObject(i);
            if (id.equals(entry.getString("id"))) return entry;
        }
        return null;
    }

    private JSONArray without(JSONArray source, String id, boolean objects) throws Exception {
        JSONArray result = new JSONArray();
        for (int i = 0; i < source.length(); i++) {
            Object entry = source.get(i);
            if (!id.equals(objects ? ((JSONObject) entry).getString("id") : entry.toString())) result.put(entry);
        }
        return result;
    }

    private JSONArray read(String name) throws Exception {
        File file = new File(records, name);
        return file.isFile() ? new JSONArray(new String(Files.readAllBytes(file.toPath()), StandardCharsets.UTF_8)) : new JSONArray();
    }

    private void write(String name, JSONArray value) throws Exception {
        Files.createDirectories(records.toPath());
        Path temporary = new File(records, name + ".new").toPath();
        Files.write(temporary, value.toString().getBytes(StandardCharsets.UTF_8));
        Files.move(temporary, new File(records, name).toPath(), StandardCopyOption.REPLACE_EXISTING);
    }

    private File host(String guest) { return new File(root, guest.substring(1)); }
    private static String uuid() { return UUID.randomUUID().toString().toUpperCase(java.util.Locale.ROOT); }

    private static void delete(File directory) throws IOException {
        if (!Files.exists(directory.toPath(), java.nio.file.LinkOption.NOFOLLOW_LINKS)) return;
        try (Stream<Path> paths = Files.walk(directory.toPath())) {
            for (Path path : (Iterable<Path>) paths.sorted(Comparator.reverseOrder())::iterator) Files.delete(path);
        }
    }

    private static void clean(File directory) {
        try { delete(directory); }
        catch (IOException error) { android.util.Log.w("AppManager", "无法清理应用目录 " + directory, error); }
    }
}
