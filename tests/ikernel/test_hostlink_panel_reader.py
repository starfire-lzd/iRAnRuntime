# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import subprocess
import tempfile
import unittest


class PanelInputStream(unittest.TestCase):
    def test_text_followed_by_touch(self):
        kernel = Path(__file__).resolve().parents[2] / "app/src/main/cpp/kernel"
        with tempfile.TemporaryDirectory() as directory:
            binary = Path(directory) / "reader"
            protocol = Path(directory) / "protocol.o"
            subprocess.run(["cc", "-std=c11", "-c", str(kernel / "hostlink/protocol.c"),
                            "-o", str(protocol)], check=True)
            subprocess.run(["c++", "-std=c++17", "-I", str(kernel), "-x", "c++", "-",
                            "-x", "none", str(protocol), "-o", str(binary)],
                           input=r"""
#include "panel_reader.h"
#include <algorithm>
#include <cassert>
#include <vector>
using namespace idroid::hostlink;
int main() {
    std::vector<uint8_t> text(731, 'a'), wire(1024), decoded(text.size());
    HL_PanelText message{HL_TEXT_MAGIC, (uint32_t)text.size(), 19, HL_EDIT_COMMIT, 0, text.data()};
    HL_PanelTouch tap{HL_TOUCH_MAGIC, 3, 1, .25f, .75f};
    uint8_t state[64];
    HL_EditorState editor{1, 0, 0, 2, 2, UINT32_MAX, UINT32_MAX, 4,
                          reinterpret_cast<const uint8_t*>("😀")};
    auto length = hl_write_EditorState(state, sizeof state, &editor);
    HL_PanelFocusInput focus{HL_FOCUS_MAGIC, 19, 1, (uint32_t)length, 0, state};
    size_t size = hl_write_PanelFocusInput(wire.data(), wire.size(), &focus);
    size += hl_write_PanelText(wire.data() + size, wire.size() - size, &message);
    size += hl_write_PanelTouch(wire.data() + size, wire.size() - size, &tap);
    for (size_t chunk : {7, 20, 128, 512}) {
        size_t offset = 0;
        auto read = [&](uint8_t *data, size_t count) -> int {
            count = std::min({size - offset, count, chunk});
            memcpy(data, wire.data() + offset, count);
            offset += count;
            return count;
        };
        PanelReader reader;
        HL_PanelInput header{};
        assert(hl_read_PanelInput(reader.next(read), HL_PANEL_INPUT_MIN_BYTES, &header));
        assert(header.magic == HL_FOCUS_MAGIC && header.a == 19 && header.b == 1 && header.c == length);
        uint8_t context[64];
        assert(reader.payload(read, context, length));
        HL_EditorState received{};
        assert(hl_read_EditorState(context, length, &received));
        assert(received.selectionStart == 2 && !memcmp(received.text, editor.text, 4));
        assert(hl_read_PanelInput(reader.next(read), HL_PANEL_INPUT_MIN_BYTES, &header));
        assert(header.b == 19 && header.c == HL_EDIT_COMMIT);
        assert(reader.payload(read, decoded.data(), decoded.size()) && decoded == text);
        HL_PanelTouch result{};
        assert(hl_read_PanelTouch(reader.next(read), HL_PANEL_TOUCH_MIN_BYTES, &result));
        assert(result.finger == 3 && result.y == .75f && !reader.next(read));
    }
}
""", text=True, check=True)
            subprocess.run([str(binary)], check=True)
