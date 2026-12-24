// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.nio.charset.StandardCharsets;
import java.time.Instant;
import java.util.ArrayList;
import java.util.Base64;
import java.util.Date;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import javax.xml.parsers.DocumentBuilderFactory;
import org.w3c.dom.Element;
import org.w3c.dom.Node;

/** Property lists used by IPA metadata and code signing declarations. */
final class IpaPlist {
    private static final long APPLE_EPOCH = 978307200000L;

    static Map<String, Object> read(byte[] bytes) throws Exception {
        Object value;
        if (bytes.length >= 8 && new String(bytes, 0, 8, StandardCharsets.US_ASCII).equals("bplist00")) {
            value = new Binary(bytes).root();
        } else {
            DocumentBuilderFactory factory = DocumentBuilderFactory.newInstance();
            javax.xml.parsers.DocumentBuilder builder = factory.newDocumentBuilder();
            builder.setEntityResolver((publicId, systemId) ->
                    new org.xml.sax.InputSource(new java.io.StringReader("")));
            Element root = builder.parse(new ByteArrayInputStream(bytes)).getDocumentElement();
            value = xml(root.getTagName().equals("plist") ? children(root).get(0) : root);
        }
        if (!(value instanceof Map)) throw new IllegalArgumentException("expected plist dictionary");
        @SuppressWarnings("unchecked") Map<String, Object> result = (Map<String, Object>) value;
        return result;
    }

    private static List<Element> children(Element element) {
        List<Element> result = new ArrayList<>();
        for (Node node = element.getFirstChild(); node != null; node = node.getNextSibling())
            if (node instanceof Element) result.add((Element) node);
        return result;
    }

    private static Object xml(Element element) throws Exception {
        String text = element.getTextContent();
        switch (element.getTagName()) {
            case "dict": {
                List<Element> nodes = children(element);
                if ((nodes.size() & 1) != 0) throw new IllegalArgumentException("invalid plist dictionary");
                Map<String, Object> result = new LinkedHashMap<>();
                for (int i = 0; i < nodes.size(); i += 2) {
                    if (!nodes.get(i).getTagName().equals("key")) throw new IllegalArgumentException("invalid plist key");
                    result.put(nodes.get(i).getTextContent(), xml(nodes.get(i + 1)));
                }
                return result;
            }
            case "array": {
                List<Object> result = new ArrayList<>();
                for (Element child : children(element)) result.add(xml(child));
                return result;
            }
            case "string": case "key": return text;
            case "integer": return Long.parseLong(text.trim());
            case "real": return Double.parseDouble(text.trim());
            case "true": return true;
            case "false": return false;
            case "data": return Base64.getDecoder().decode(text.replaceAll("\\s", ""));
            case "date": return Date.from(Instant.parse(text.trim()));
            default: throw new IllegalArgumentException("unsupported plist type: " + element.getTagName());
        }
    }

    private static final class Binary {
        final byte[] data;
        final int refSize;
        final long[] offsets;
        final int root;
        Binary(byte[] data) {
            this.data = data;
            if (data.length < 40) throw new IllegalArgumentException("truncated binary plist");
            int trailer = data.length - 32;
            int offsetSize = data[trailer + 6] & 255;
            refSize = data[trailer + 7] & 255;
            int count = index(number(trailer + 8, 8));
            root = index(number(trailer + 16, 8));
            int table = index(number(trailer + 24, 8));
            offsets = new long[count];
            for (int i = 0; i < count; i++) offsets[i] = number(table + i * offsetSize, offsetSize);
        }
        int index(long value) {
            if (value < 0 || value > Integer.MAX_VALUE) throw new IllegalArgumentException("plist index out of bounds");
            return (int) value;
        }
        long number(int position, int size) {
            if (size < 1 || size > 8 || position < 0 || position > data.length - size)
                throw new IllegalArgumentException("invalid binary plist bounds");
            long value = 0;
            for (int i = 0; i < size; i++) value = (value << 8) | (data[position + i] & 255L);
            return value;
        }
        Object root() { return object(root, 0); }
        Object object(int id, int depth) {
            if (depth > 128 || id < 0 || id >= offsets.length) throw new IllegalArgumentException("invalid plist reference");
            int position = index(offsets[id]);
            int marker = (int) number(position++, 1), kind = marker >> 4, info = marker & 15;
            if (kind == 0) {
                if (info == 0) return null;
                if (info == 8 || info == 9) return info == 9;
                throw new IllegalArgumentException("unsupported plist primitive");
            }
            if (kind == 1) {
                int size = 1 << info;
                long value = number(position, size);
                if (size == 8) return value;
                return value;
            }
            if (kind == 2) {
                int size = 1 << info;
                if (size == 4) return (double) Float.intBitsToFloat((int) number(position, 4));
                if (size == 8) return Double.longBitsToDouble(number(position, 8));
                throw new IllegalArgumentException("invalid plist real");
            }
            if (kind == 3 && info == 3) return new Date(APPLE_EPOCH + (long) (Double.longBitsToDouble(number(position, 8)) * 1000));
            if (kind == 8) return number(position, info + 1);
            int count = info;
            if (info == 15) {
                int lengthMarker = (int) number(position++, 1);
                if ((lengthMarker >> 4) != 1) throw new IllegalArgumentException("invalid plist length");
                int size = 1 << (lengthMarker & 15);
                count = index(number(position, size));
                position += size;
            }
            if (kind == 4 || kind == 5 || kind == 6) {
                int length = Math.multiplyExact(count, kind == 6 ? 2 : 1);
                if (position < 0 || position > data.length - length) throw new IllegalArgumentException("truncated plist value");
                if (kind == 4) return java.util.Arrays.copyOfRange(data, position, position + length);
                return new String(data, position, length, kind == 6 ? StandardCharsets.UTF_16BE : StandardCharsets.US_ASCII);
            }
            if (kind == 10 || kind == 13) {
                List<Object> values = new ArrayList<>();
                for (int i = 0; i < count; i++) values.add(object(index(number(position + i * refSize, refSize)), depth + 1));
                if (kind == 10) return values;
                Map<String, Object> result = new LinkedHashMap<>();
                for (int i = 0; i < count; i++) {
                    if (!(values.get(i) instanceof String)) throw new IllegalArgumentException("invalid plist dictionary key");
                    result.put((String) values.get(i), object(index(number(position + (count + i) * refSize, refSize)), depth + 1));
                }
                return result;
            }
            throw new IllegalArgumentException("unsupported binary plist type");
        }
    }

    static byte[] write(Map<String, Object> values) throws Exception {
        Writer writer = new Writer();
        writer.add(values);
        return writer.finish();
    }

    private static final class Writer {
        final List<Object> objects = new ArrayList<>();
        final List<int[]> references = new ArrayList<>();
        int add(Object value) {
            int id = objects.size();
            objects.add(value);
            references.add(null);
            if (value instanceof Map) {
                Map<?, ?> map = (Map<?, ?>) value;
                int[] refs = new int[map.size() * 2];
                int i = 0;
                for (Object key : map.keySet()) refs[i++] = add((String) key);
                for (Object item : map.values()) refs[i++] = add(item);
                references.set(id, refs);
            } else if (value instanceof List) {
                List<?> list = (List<?>) value;
                int[] refs = new int[list.size()];
                for (int i = 0; i < refs.length; i++) refs[i] = add(list.get(i));
                references.set(id, refs);
            }
            return id;
        }
        static int width(long n) { return n <= 255 ? 1 : n <= 65535 ? 2 : n <= 0xffffffffL ? 4 : 8; }
        static void number(ByteArrayOutputStream out, long value, int size) {
            for (int i = size - 1; i >= 0; i--) out.write((int) (value >>> (i * 8)) & 255);
        }
        static void length(ByteArrayOutputStream out, int kind, int size) {
            out.write(kind | Math.min(size, 15));
            if (size >= 15) {
                int width = width(size);
                out.write(0x10 | Integer.numberOfTrailingZeros(width));
                number(out, size, width);
            }
        }
        byte[] finish() throws Exception {
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            out.write("bplist00".getBytes(StandardCharsets.US_ASCII));
            int refs = width(objects.size() - 1);
            long[] offsets = new long[objects.size()];
            for (int i = 0; i < objects.size(); i++) {
                offsets[i] = out.size();
                Object value = objects.get(i);
                if (value == null) out.write(0);
                else if (value instanceof Boolean) out.write((Boolean) value ? 9 : 8);
                else if (value instanceof Date) {
                    out.write(0x33);
                    number(out, Double.doubleToLongBits((((Date) value).getTime() - APPLE_EPOCH) / 1000.0), 8);
                } else if (value instanceof Float || value instanceof Double) {
                    out.write(0x23); number(out, Double.doubleToLongBits(((Number) value).doubleValue()), 8);
                } else if (value instanceof Number) {
                    long n = ((Number) value).longValue();
                    int size = n < 0 ? 8 : width(n);
                    out.write(0x10 | Integer.numberOfTrailingZeros(size)); number(out, n, size);
                } else if (value instanceof byte[]) {
                    byte[] data = (byte[]) value; length(out, 0x40, data.length); out.write(data);
                } else if (value instanceof String) {
                    String text = (String) value;
                    boolean ascii = true;
                    for (int j = 0; j < text.length(); j++) if (text.charAt(j) > 127) ascii = false;
                    byte[] data = text.getBytes(ascii ? StandardCharsets.US_ASCII : StandardCharsets.UTF_16BE);
                    length(out, ascii ? 0x50 : 0x60, ascii ? data.length : data.length / 2); out.write(data);
                } else if (value instanceof Map || value instanceof List) {
                    int[] ids = references.get(i);
                    length(out, value instanceof Map ? 0xd0 : 0xa0, value instanceof Map ? ids.length / 2 : ids.length);
                    for (int id : ids) number(out, id, refs);
                } else throw new IllegalArgumentException("unsupported plist value: " + value.getClass());
            }
            long table = out.size();
            int offsetSize = width(table);
            for (long offset : offsets) number(out, offset, offsetSize);
            number(out, 0, 6); out.write(offsetSize); out.write(refs);
            number(out, objects.size(), 8); number(out, 0, 8); number(out, table, 8);
            return out.toByteArray();
        }
    }
}
