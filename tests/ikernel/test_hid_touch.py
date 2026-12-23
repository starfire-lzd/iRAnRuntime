# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import subprocess
import tempfile
import unittest


class TouchDescriptor(unittest.TestCase):
    def test_parallel_contacts(self):
        kernel = Path(__file__).resolve().parents[2] / "app/src/main/cpp/kernel"
        finger = bytes.fromhex(
            "050d0922a102093875089501810215002501093375019501810295078103"
            "0501260005093075109501810226d00209318102c0")
        descriptor = bytes.fromhex("050d0904a101") + finger * 2 + b"\xc0"
        src = r"""
#include <cassert>
#include "hid_touch.h"
int main() {
  const unsigned char data[] = {DESCRIPTOR};
  std::string_view bytes(reinterpret_cast<const char*>(data), sizeof data);
  hid::TouchReport report;
  assert(!report.parse(bytes.substr(0, bytes.size() - 1)));
  assert(report.parse(bytes));
  assert(report.count == 2 && report.bytes == 12);
  const unsigned char packet[] = {0, 1, 128, 2, 104, 1, 1, 0, 0, 5, 208, 2};
  const auto& a = report.fingers[0];
  const auto& b = report.fingers[1];
  assert(a.touch.read(packet) && !b.touch.read(packet));
  assert(a.x.read(packet) == 640 && a.y.read(packet) == 360);
  assert(b.x.read(packet) == b.x.maximum && b.x.maximum == 1280);
  assert(b.y.read(packet) == b.y.maximum && b.y.maximum == 720);
}
"""
        with tempfile.TemporaryDirectory() as temp:
            binary = Path(temp) / "hid-touch"
            subprocess.run(["c++", "-std=c++17", "-I", str(kernel), "-x", "c++", "-", "-o", str(binary)],
                           input=src.replace("DESCRIPTOR", ",".join(map(str, descriptor))), text=True, check=True)
            subprocess.run([binary], check=True)
