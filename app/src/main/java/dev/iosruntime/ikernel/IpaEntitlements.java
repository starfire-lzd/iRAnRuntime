// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import java.io.EOFException;
import java.io.IOException;
import java.io.InputStream;
import java.math.BigInteger;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.time.Instant;
import java.time.format.DateTimeFormatter;
import java.time.format.DateTimeFormatterBuilder;
import java.time.temporal.ChronoField;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Date;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/** Extracts requested developer capabilities from a thin ARM64 executable. */
final class IpaEntitlements {
    static byte[] read(InputStream input, long length) throws Exception {
        if (length < 32) throw new IOException("expected an arm64 Mach-O for iOS");
        ByteBuffer header = ByteBuffer.wrap(bytes(input, 32)).order(ByteOrder.LITTLE_ENDIAN);
        if (header.getInt(0) != 0xfeedfacf || header.getInt(4) != 0x0100000c)
            throw new IOException("expected an arm64 Mach-O for iOS");
        if ((header.getInt(8) & 0xffffff) == 2) throw new IOException("arm64e-only images are not supported");
        long count = Integer.toUnsignedLong(header.getInt(16));
        long commandsSize = Integer.toUnsignedLong(header.getInt(20));
        if (commandsSize > length - 32) throw new IOException("truncated Mach-O commands");
        long position = 32, signatureOffset = -1, signatureLength = 0;
        for (long i = 0; i < count; i++) {
            if (position > 32 + commandsSize - 8) throw new IOException("truncated Mach-O command");
            byte[] prefix = bytes(input, 8);
            ByteBuffer commandHeader = ByteBuffer.wrap(prefix).order(ByteOrder.LITTLE_ENDIAN);
            int command = commandHeader.getInt(0);
            long size = Integer.toUnsignedLong(commandHeader.getInt(4));
            if (size < 8 || size > 32 + commandsSize - position) throw new IOException("invalid Mach-O command size");
            int needed = command == 0x1d ? 16 : command == 0x21 || command == 0x2c ? 20 : command == 0x32 ? 24 : 8;
            if (size < needed) throw new IOException(command == 0x1d ? "truncated code signature command"
                    : command == 0x32 ? "truncated build version command" : "truncated encryption command");
            ByteBuffer fields = ByteBuffer.wrap(bytes(input, needed - 8)).order(ByteOrder.LITTLE_ENDIAN);
            if (command == 0x1d && signatureOffset < 0) {
                signatureOffset = Integer.toUnsignedLong(fields.getInt(0));
                signatureLength = Integer.toUnsignedLong(fields.getInt(4));
                if (signatureOffset > length || signatureLength > length - signatureOffset)
                    throw new IOException("invalid code signature bounds");
            }
            if ((command == 0x21 || command == 0x2c) && fields.getInt(8) != 0)
                throw new IOException("encrypted Mach-O, supply an unencrypted iOS build");
            if (command == 0x32 && fields.getInt(0) != 2) throw new IOException("expected an iOS device build");
            skip(input, size - needed);
            position += size;
        }
        if (signatureOffset < 0) return null;
        if (signatureOffset < position || signatureLength > Integer.MAX_VALUE)
            throw new IOException("invalid code signature bounds");
        skip(input, signatureOffset - position);
        Map<String, Object> declared = signature(bytes(input, (int) signatureLength));
        Map<String, Object> capabilities = new LinkedHashMap<>();
        for (Map.Entry<String, Object> entry : declared.entrySet())
            if (entry.getKey().startsWith("com.apple.developer.")) capabilities.put(entry.getKey(), entry.getValue());
        return capabilities.isEmpty() ? null : IpaPlist.write(capabilities);
    }

    static byte[] bytes(InputStream input, int length) throws IOException {
        byte[] result = new byte[length];
        int position = 0;
        while (position < length) {
            int count = input.read(result, position, length - position);
            if (count < 0) throw new EOFException("truncated Mach-O");
            position += count;
        }
        return result;
    }

    static void skip(InputStream input, long length) throws IOException {
        while (length > 0) {
            long count = input.skip(length);
            if (count == 0) {
                if (input.read() < 0) throw new EOFException("truncated Mach-O");
                count = 1;
            }
            length -= count;
        }
    }

    private static Map<String, Object> signature(byte[] data) throws Exception {
        ByteBuffer buffer = ByteBuffer.wrap(data).order(ByteOrder.BIG_ENDIAN);
        if (data.length < 12 || buffer.getInt(0) != 0xfade0cc0)
            throw new IllegalArgumentException("invalid embedded code signature");
        long length = Integer.toUnsignedLong(buffer.getInt(4));
        long count = Integer.toUnsignedLong(buffer.getInt(8));
        if (length < 12 || length > data.length || count > (length - 12) / 8)
            throw new IllegalArgumentException("invalid embedded signature index");
        byte[] xml = null, der = null;
        for (int i = 0; i < count; i++) {
            int slot = buffer.getInt(12 + i * 8);
            if (slot != 5 && slot != 7) continue;
            long offset = Integer.toUnsignedLong(buffer.getInt(16 + i * 8));
            if (offset > length - 8) throw new IllegalArgumentException("invalid entitlement blob offset");
            int magic = buffer.getInt((int) offset);
            long size = Integer.toUnsignedLong(buffer.getInt((int) offset + 4));
            if (size < 8 || size > length - offset) throw new IllegalArgumentException("invalid entitlement blob length");
            if (slot == 5 && magic == 0xfade7171) xml = Arrays.copyOfRange(data, (int) offset + 8, (int) (offset + size));
            if (slot == 7 && magic == 0xfade7172) der = Arrays.copyOfRange(data, (int) offset + 8, (int) (offset + size));
        }
        if (xml != null) return IpaPlist.read(xml);
        if (der == null) return new LinkedHashMap<>();
        Der reader = new Der(der);
        Object value = decode(reader.next());
        if (reader.remaining() || !(value instanceof Map)) throw new IllegalArgumentException("expected DER entitlement dictionary");
        @SuppressWarnings("unchecked") Map<String, Object> result = (Map<String, Object>) value;
        return result;
    }

    private static final class Value {
        final int kind, tag;
        final byte[] bytes;
        Value(int kind, int tag, byte[] bytes) { this.kind = kind; this.tag = tag; this.bytes = bytes; }
    }
    private static final class Der {
        final byte[] bytes;
        int position;
        Der(byte[] bytes) { this.bytes = bytes; }
        boolean remaining() { return position < bytes.length; }
        int octet() {
            if (!remaining()) throw new IllegalArgumentException("truncated DER entitlement");
            return bytes[position++] & 255;
        }
        Value next() {
            int header = octet(), tag = header & 31;
            if (tag == 31) {
                tag = 0;
                int b;
                do {
                    b = octet();
                    if (tag > Integer.MAX_VALUE >>> 7) throw new IllegalArgumentException("invalid DER tag");
                    tag = (tag << 7) | (b & 127);
                } while ((b & 128) != 0);
            }
            int length = octet();
            if ((length & 128) != 0) {
                int count = length & 127;
                if (count == 0 || count > 4) throw new IllegalArgumentException("invalid DER length");
                long n = 0;
                for (int i = 0; i < count; i++) n = (n << 8) | octet();
                if (n > Integer.MAX_VALUE) throw new IllegalArgumentException("invalid DER length");
                length = (int) n;
            }
            if (length > bytes.length - position) throw new IllegalArgumentException("truncated DER value");
            byte[] data = Arrays.copyOfRange(bytes, position, position + length);
            position += length;
            return new Value(header >>> 6, tag, data);
        }
    }

    private static Map<String, Object> dictionary(byte[] bytes) throws Exception {
        Map<String, Object> result = new LinkedHashMap<>();
        Der reader = new Der(bytes);
        while (reader.remaining()) {
            Value pair = reader.next();
            if (pair.kind != 0 || pair.tag != 16) throw new IllegalArgumentException("invalid DER entitlement pair");
            Der fields = new Der(pair.bytes);
            Value key = fields.next();
            if (key.kind != 0 || key.tag != 12) throw new IllegalArgumentException("invalid DER entitlement key");
            Object value = decode(fields.next());
            if (fields.remaining()) throw new IllegalArgumentException("invalid DER entitlement value");
            result.put(new String(key.bytes, StandardCharsets.UTF_8), value);
        }
        return result;
    }

    private static Object decode(Value value) throws Exception {
        if (value.kind == 1 && value.tag == 16) {
            Der reader = new Der(value.bytes);
            Value version = reader.next();
            if (version.kind != 0 || version.tag != 2 || !BigInteger.ONE.equals(new BigInteger(version.bytes)))
                throw new IllegalArgumentException("unsupported DER entitlement version");
            Value root = reader.next();
            if (reader.remaining() || root.kind != 2 || root.tag != 16) throw new IllegalArgumentException("invalid DER entitlement root");
            return dictionary(root.bytes);
        }
        if ((value.kind == 2 && value.tag == 16) || (value.kind == 0 && value.tag == 17)) return dictionary(value.bytes);
        if ((value.kind == 0 && value.tag == 16) || (value.kind == 3 && value.tag == 17)) {
            List<Object> result = new ArrayList<>();
            Der reader = new Der(value.bytes);
            while (reader.remaining()) result.add(decode(reader.next()));
            return result;
        }
        if (value.kind != 0) throw new IllegalArgumentException("unsupported DER entitlement type");
        switch (value.tag) {
            case 5:
                if (value.bytes.length != 0) throw new IllegalArgumentException("invalid DER null");
                return null;
            case 1:
                if (value.bytes.length != 1) throw new IllegalArgumentException("invalid DER boolean");
                return value.bytes[0] != 0;
            case 2: return new BigInteger(value.bytes).longValueExact();
            case 12: return new String(value.bytes, StandardCharsets.UTF_8);
            case 4: return value.bytes;
            case 24: {
                String text = new String(value.bytes, StandardCharsets.US_ASCII);
                DateTimeFormatter format = new DateTimeFormatterBuilder()
                        .appendValue(ChronoField.YEAR, 4)
                        .appendValue(ChronoField.MONTH_OF_YEAR, 2)
                        .appendValue(ChronoField.DAY_OF_MONTH, 2)
                        .appendValue(ChronoField.HOUR_OF_DAY, 2)
                        .appendValue(ChronoField.MINUTE_OF_HOUR, 2)
                        .optionalStart().appendPattern("ss").optionalEnd()
                        .appendFraction(ChronoField.NANO_OF_SECOND, 0, 9, true)
                        .appendOffset("+HHMM", "Z")
                        .parseDefaulting(ChronoField.SECOND_OF_MINUTE, 0).toFormatter();
                return Date.from(Instant.from(format.parse(text)));
            }
            default: throw new IllegalArgumentException("unsupported DER entitlement value");
        }
    }
}
