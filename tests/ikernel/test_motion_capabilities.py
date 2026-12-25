# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class MotionCapabilities(unittest.TestCase):
    def test_pressure_masks(self):
        output = ROOT / "build/motion"
        output.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=output) as directory:
            binary = Path(directory) / "check"
            subprocess.run(["c++", "-std=c++17", "-I", str(ROOT / "app/src/main/cpp/kernel"),
                            "-x", "c++", "-", "-o", str(binary)], input=CHECK, text=True, check=True)
            subprocess.run([binary], check=True)


CHECK = r"""
#include "motion_capabilities.h"
#include <cassert>
#include <sys/wait.h>
#include <unistd.h>

int main() {
    uint32_t image[0x9000 / 4] = {};
    const uint64_t base = reinterpret_cast<uint64_t>(image);
    const unsigned offsets[] = {0x8430, 0x845c, 0x8464, 0x8488, 0x8494};
    const unsigned masks[] = {23, 54, 31, 22, 63};
    for (int i = 0; i < 5; ++i)
        image[offsets[i]/4] = 0x52800000 | (masks[i] << 5) | ((i == 1 || i == 3) ? 8 : 0);
    std::vector<std::pair<uint64_t, uint32_t>> words;
    auto load = [&](bool pressure, const char* build = "24B156", unsigned end = sizeof image) {
        return idroid::loader::motion_capabilities(base, base + 0x2000, end - 0x2000, build, pressure, words);
    };
    assert(load(true) && words.empty());
    assert(!load(false, "other") && words.empty());
    assert(!load(false, "24B156", offsets[4]) && words.empty());
    for (auto offset : offsets) {
        image[offset/4] ^= 1;
        assert(!load(false) && words.empty());
        image[offset/4] ^= 1;
    }
    assert(load(false) && words.size() == 5);
    for (int i = 0; i < 5; ++i) {
        auto [address, word] = words[i];
        assert(address == base + offsets[i]);
        assert((word ^ image[offsets[i]/4]) == (0x10u << 5));
        image[offsets[i]/4] = word;
    }
    pid_t child = fork();
    assert(child >= 0);
    if (!child) {
        for (int i = 0; i < 5; ++i)
            assert(((image[offsets[i]/4] >> 5) & 0xffff) == (masks[i] & ~16u));
        _exit(0);
    }
    int status;
    assert(waitpid(child, &status, 0) == child && WIFEXITED(status) && !WEXITSTATUS(status));
}
"""

if __name__ == "__main__":
    unittest.main()
