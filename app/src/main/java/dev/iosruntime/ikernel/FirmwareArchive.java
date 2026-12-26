// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import java.io.*;
import java.net.*;
import java.nio.*;
import java.nio.charset.StandardCharsets;
import java.nio.file.*;
import java.util.*;
import java.util.function.Consumer;
import java.util.zip.*;

/** Reads only the firmware members used by fwprep from an HTTP ZIP archive. */
final class FirmwareArchive {
    private final String url;
    private final long archiveSize;
    private final String[] members;
    private final long[] sizes;
    private volatile HttpURLConnection connection;
    private volatile boolean stopped;
    FirmwareArchive(String url, long archiveSize, String[] members, long[] sizes) {
        this.url = url; this.archiveSize = archiveSize; this.members = members; this.sizes = sizes;
    }
    void stop() { stopped = true; HttpURLConnection c = connection; if (c != null) c.disconnect(); }
    private void check() throws InterruptedIOException {
        if (stopped || Thread.currentThread().isInterrupted()) throw new InterruptedIOException("固件下载已停止");
    }
    private HttpURLConnection open(long from, long to) throws IOException {
        check();
        HttpURLConnection c = (HttpURLConnection) new URL(url).openConnection();
        connection = c;
        c.setConnectTimeout(15000); c.setReadTimeout(15000);
        c.setRequestProperty("Accept-Encoding", "identity");
        long start = from < 0 ? Math.max(0, archiveSize + from) : from;
        long end = from < 0 ? archiveSize - 1 : to;
        c.setRequestProperty("Range", "bytes=" + start + "-" + end);
        try {
            check();
            if (c.getResponseCode() != 206) throw new IOException("固件服务器不支持所需范围：HTTP " + c.getResponseCode());
            String range = c.getHeaderField("Content-Range");
            String expected = "bytes " + start + "-" + end + "/" + archiveSize;
            if (!expected.equals(range)) throw new IOException("固件响应范围错误：" + range);
            long length = c.getContentLengthLong();
            if (length >= 0 && length != end - start + 1) throw new IOException("固件响应长度错误");
            return c;
        } catch (IOException e) { c.disconnect(); connection = null; throw e; }
    }
    private byte[] get(long from, int count) throws IOException {
        HttpURLConnection c = open(from < 0 ? -Math.min(count, archiveSize) : from, from + count - 1);
        try (InputStream in = c.getInputStream(); ByteArrayOutputStream out = new ByteArrayOutputStream()) {
            int expected = (int) Math.min(count, archiveSize);
            byte[] buf = new byte[65536];
            while (out.size() < expected) {
                check(); int n = in.read(buf, 0, Math.min(buf.length, expected - out.size()));
                if (n < 0) throw new EOFException("固件目录响应提前结束");
                out.write(buf, 0, n);
            }
            return out.toByteArray();
        } finally { c.disconnect(); connection = null; }
    }
    void download(File directory, Consumer<String> report) throws IOException {
        Files.createDirectories(directory.toPath());
        List<Member> planned;
        try { planned = plan(); } catch (IndexOutOfBoundsException | IllegalArgumentException e) { throw new IOException("固件 ZIP 目录无效", e); }
        for (Member m : planned) {
            check();
            File target = new File(directory, new File(m.name).getName());
            if (target.isFile() && target.length() == m.size) continue;
            File part = new File(target + ".part");
            if (part.length() > m.compressedSize) Files.delete(part.toPath());
            long done = part.length();
            if (done < m.compressedSize) {
                HttpURLConnection c = open(m.data + done, m.data + m.compressedSize - 1);
                try (InputStream in = c.getInputStream(); OutputStream out = new FileOutputStream(part, true)) {
                    byte[] buf = new byte[1 << 20]; long next = 0;
                    while (done < m.compressedSize) {
                        check(); int n = in.read(buf, 0, (int) Math.min(buf.length, m.compressedSize - done));
                        if (n < 0) throw new EOFException("固件下载提前结束，请重试继续下载");
                        out.write(buf, 0, n); done += n;
                        if (System.nanoTime() >= next) {
                            report.accept("正在下载 " + target.getName() + " " + done / (1 << 20) + "/" + m.compressedSize / (1 << 20) + " MiB");
                            next = System.nanoTime() + 300_000_000L;
                        }
                    }
                } finally { c.disconnect(); connection = null; }
            }
            check();
            if (m.method == 8) {
                File inflated = new File(target + ".inflated"); Inflater inflater = new Inflater(true);
                try (InputStream in = new InflaterInputStream(new FileInputStream(part), inflater);
                     OutputStream out = new FileOutputStream(inflated)) {
                    byte[] buf = new byte[65536]; long size = 0;
                    for (int n; (n = in.read(buf)) != -1;) { check(); size += n;
                        if (size > m.size) throw new IOException("固件成员解压长度错误"); out.write(buf, 0, n); }
                    if (size != m.size) throw new EOFException("固件成员不完整");
                } finally { inflater.end(); }
                Files.move(inflated.toPath(), target.toPath(), StandardCopyOption.REPLACE_EXISTING);
                Files.delete(part.toPath());
            } else Files.move(part.toPath(), target.toPath(), StandardCopyOption.REPLACE_EXISTING);
        }
    }
    private static final class Member {
        String name;
        int method;       // 0 stored, 8 deflated
        long size, compressedSize, header;  // header: the local header's offset
        long data;        // the data's offset, from the local header
    }

    /** The members to fetch, where they are in the archive, from its end (the central directory). */
    private List<Member> plan() throws IOException {
        byte[] tail = get(-1, 65536);
        ByteBuffer b = ByteBuffer.wrap(tail).order(ByteOrder.LITTLE_ENDIAN);
        int eocd = -1;
        for (int i = tail.length - 22; i >= 0; i--)
            if (b.getInt(i) == 0x06054b50) {
                eocd = i;
                break;
            }
        if (eocd < 0) throw new IOException("not a zip archive");
        long cdSize = b.getInt(eocd + 12) & 0xffffffffL, cdOffset = b.getInt(eocd + 16) & 0xffffffffL;
        if (cdOffset == 0xffffffffL || cdSize == 0xffffffffL) {
            // ZIP64: its locator just before the end record gives its own end record.
            int loc = eocd - 20;
            if (loc < 0 || b.getInt(loc) != 0x07064b50) throw new IOException("no ZIP64 end record");
            long z = b.getLong(loc + 8);
            byte[] rec = get(z, 56);
            ByteBuffer r = ByteBuffer.wrap(rec).order(ByteOrder.LITTLE_ENDIAN);
            if (r.getInt(0) != 0x06064b50) throw new IOException("bad ZIP64 end record");
            cdSize = r.getLong(40);
            cdOffset = r.getLong(48);
        }
        if (cdSize <= 0 || cdSize > (16 << 20) || cdOffset < 0 || cdOffset > archiveSize - cdSize) throw new IOException("central directory of " + cdSize + " bytes");
        ByteBuffer cd = ByteBuffer.wrap(get(cdOffset, (int) cdSize)).order(ByteOrder.LITTLE_ENDIAN);
        List<Member> plan = new ArrayList<>();
        for (int p = 0; p + 46 <= cd.limit() && cd.getInt(p) == 0x02014b50; ) {
            Member m = new Member();
            m.method = cd.getShort(p + 10) & 0xffff;
            m.compressedSize = cd.getInt(p + 20) & 0xffffffffL;
            m.size = cd.getInt(p + 24) & 0xffffffffL;
            int nameLen = cd.getShort(p + 28) & 0xffff, extraLen = cd.getShort(p + 30) & 0xffff,
                    commentLen = cd.getShort(p + 32) & 0xffff;
            m.header = cd.getInt(p + 42) & 0xffffffffL;
            m.name = new String(cd.array(), p + 46, nameLen, StandardCharsets.UTF_8);
            // The ZIP64 extra field holds, in this order, those of the three that did not fit.
            for (int e = p + 46 + nameLen; e + 4 <= p + 46 + nameLen + extraLen; ) {
                int id = cd.getShort(e) & 0xffff, len = cd.getShort(e + 2) & 0xffff;
                if (id == 1) {
                    int f = e + 4;
                    if (m.size == 0xffffffffL) { m.size = cd.getLong(f); f += 8; }
                    if (m.compressedSize == 0xffffffffL) { m.compressedSize = cd.getLong(f); f += 8; }
                    if (m.header == 0xffffffffL) m.header = cd.getLong(f);
                }
                e += 4 + len;
            }
            for (int i = 0; i < members.length; i++)
                if (members[i].equals(m.name)) {
                    if (m.size != sizes[i] || (m.method != 0 && m.method != 8) || (m.method != 0 && m.size > (1 << 20)) || (m.method == 0 && m.compressedSize != m.size))
                        throw new IOException(m.name + " is not as expected");
                    plan.add(m);
                }
            p += 46 + nameLen + extraLen + commentLen;
        }
        if (plan.size() != members.length) throw new IOException("the archive lacks required firmware members");
        // The smallest first: what goes wrong with the archive shows in seconds, not after gigabytes.
        java.util.Collections.sort(plan, (x, y) -> Long.compare(x.compressedSize, y.compressedSize));
        for (Member m : plan) {
            ByteBuffer h = ByteBuffer.wrap(get(m.header, 30)).order(ByteOrder.LITTLE_ENDIAN);
            if (h.getInt(0) != 0x04034b50) throw new IOException("bad local header of " + m.name);
            m.data = m.header + 30 + (h.getShort(26) & 0xffff) + (h.getShort(28) & 0xffff);
            if (m.data < 0 || m.compressedSize < 0 || m.data > archiveSize - m.compressedSize) throw new IOException("固件成员范围无效");
        }
        return plan;
    }

}
