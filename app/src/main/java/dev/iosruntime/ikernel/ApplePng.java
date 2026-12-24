// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.DataInputStream;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.util.zip.Inflater;
import java.util.zip.InflaterInputStream;

/** iOS CgBI icons contain raw deflate streams and premultiplied BGRA rows. */
final class ApplePng {
    final int width, height;
    final ByteBuffer rgba;

    ApplePng(byte[] png) throws IOException {
        ByteBuffer input = ByteBuffer.wrap(png);
        input.position(8);
        ByteArrayOutputStream compressed = new ByteArrayOutputStream();
        int w = 0, h = 0;
        while (input.remaining() >= 12) {
            int length = input.getInt(), type = input.getInt();
            if (length < 0 || length > input.remaining() - 4) throw new IOException("Invalid PNG chunk");
            int end = input.position() + length + 4;
            if (type == 0x49484452 && length == 13) { // IHDR
                w = input.getInt();
                h = input.getInt();
                if (input.getShort() != 0x0806 || input.get(end - 5) != 0)
                    throw new IOException("Expected 8-bit RGBA icon");
            } else if (type == 0x49444154) { // IDAT
                compressed.write(png, input.position(), length);
            }
            input.position(end);
        }
        width = w;
        height = h;
        if (width <= 0 || width > 1024 || height <= 0 || height > 1024)
            throw new IOException("Invalid icon dimensions");
        rgba = ByteBuffer.allocate(width * height * 4);
        Inflater inflater = new Inflater(true);
        try (DataInputStream rows = new DataInputStream(new InflaterInputStream(
                new ByteArrayInputStream(compressed.toByteArray()), inflater))) {
            byte[] previous = new byte[width * 4], row = new byte[width * 4];
            for (int y = 0; y < height; y++) {
                int filter = rows.readUnsignedByte();
                rows.readFully(row);
                for (int i = 0; i < row.length; i++) {
                    int left = i < 4 ? 0 : row[i - 4] & 255;
                    int above = previous[i] & 255;
                    int diagonal = i < 4 ? 0 : previous[i - 4] & 255;
                    switch (filter) {
                        case 0: break;
                        case 1: row[i] += left; break;
                        case 2: row[i] += above; break;
                        case 3: row[i] += (left + above) / 2; break;
                        case 4: row[i] += paeth(left, above, diagonal); break;
                        default: throw new IOException("Invalid PNG filter");
                    }
                }
                for (int i = 0; i < row.length; i += 4)
                    rgba.put(row[i + 2]).put(row[i + 1]).put(row[i]).put(row[i + 3]);
                byte[] swap = row;
                row = previous;
                previous = swap;
            }
            rgba.flip();
        } finally {
            inflater.end();
        }
    }

    private static int paeth(int a, int b, int c) {
        int p = a + b - c;
        int da = Math.abs(p - a), db = Math.abs(p - b), dc = Math.abs(p - c);
        return da <= db && da <= dc ? a : db <= dc ? b : c;
    }
}
