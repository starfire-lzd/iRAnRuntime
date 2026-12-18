# SPDX-License-Identifier: GPL-3.0-or-later
"""Exercise gpu-host's present handlers with controlled backend completions."""
import shutil
import subprocess
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "tools/gpu/gpu/host/gpu-host.cpp"


def member(source, signature):
    start = source.index(signature)
    body = source.index("{", start)
    depth = 1
    end = body + 1
    while depth:
        depth += (source[end] == "{") - (source[end] == "}")
        end += 1
    return source[start:end]


class PresentCompletion(unittest.TestCase):
    def test_flip_and_copy_completion_control_source_reuse(self):
        compiler = shutil.which("clang++") or shutil.which("c++")
        self.assertIsNotNone(compiler, "a C++17 compiler is required")
        source = SOURCE.read_text()
        handlers = member(source, "int32_t present(int fd,") + "\n" + member(source, "bool present_answered(")
        harness = r'''
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstdio>
#include <ctime>
#include <future>
#include <map>
#include <mutex>
#include <thread>
#include <unistd.h>
using namespace std::chrono_literals;
constexpr int kIOReturnSuccess = 0, kIOReturnUnsupported = 1, kIOReturnAborted = 2;
constexpr uint32_t RGFX_STATUS_OK = 0;
constexpr int kHiddenPresentWaitMs = 500;
bool g_frame_hint = false;
std::atomic<bool> gone{false};
bool peer_gone(int) { return gone.load(); }
void say(const char*, ...) {}
int64_t display_clamp_period_ns(int64_t period, int64_t) { return period; }
uint64_t record_now_ns() { return 0; }
struct Display {
  bool showing() { return true; }
  bool wait_until_showing(std::chrono::milliseconds) { return true; }
  int64_t display_period_ns() { return 0; }
  void hide() {}
  void note_presented(uint32_t, uint64_t) {}
  void note_drawn(uint32_t) {}
  void forget_presented(uint32_t) {}
};
struct Hint { void report(int64_t, int64_t, bool, bool) {} };
struct Perf { bool refresh_due(int64_t) { return false; } };
struct FrameTrace {
  enum Mark { Notified };
  void mark(Mark) {}
  const char* state = nullptr;
};
struct PresentStage {
  explicit PresentStage(FrameTrace*) {}
  void locked() {}
  uint64_t posted(uint64_t seqno) { return seqno; }
};
class Host {
 public:
  enum class CopyState : uint8_t { kPending, kShown, kDrawn, kRefused };
  Display display;
  Display* display_out_ = &display;
  Hint frame_hint_;
  Perf perf_;
  const int placement_fd_ = -1;
  static constexpr int kPresentDrawnMs = 50;
  int present_drawn_ms_ = kPresentDrawnMs;
  std::atomic<uint64_t> presents_not_drawn_{0};
  std::atomic<uint64_t> hide_epoch_{0};
  std::atomic<bool> posted{false};
  std::mutex present_lock_;
  std::condition_variable copy_changed_;
  std::map<uint64_t, CopyState> copies_;
  std::map<uint64_t, uint32_t> presents_;
  uint32_t refused_surface_ = 0, shown_surface_ = 0, presents_refused_ = 0;
  uint64_t shown_seqno_ = 0, shown_block_ = 0;
  void apply_placement() {}
  uint64_t post_present(uint32_t surface) {
    presents_[42] = surface;
    shown_seqno_ = 42;
    posted = true;
    return 42;
  }
  bool present_none(const char*, uint64_t, FrameTrace*) { return true; }
  void until_posted() { while (!posted.load()) std::this_thread::yield(); }
  void copy_notice() {
    std::lock_guard<std::mutex> lock(present_lock_);
    copies_.at(42) = CopyState::kDrawn;
    copy_changed_.notify_all();
  }
  HANDLERS
};
#define CHECK(condition) do { if (!(condition)) { std::fprintf(stderr, "failed: %s\n", #condition); return 1; } } while (0)
int main() {
  // A slow copy cannot release either source just because 50 ms elapsed.
  {
    Host host; uint64_t copied = 99;
    auto result = std::async(std::launch::async, [&] { return host.present(1, 7, &copied, 0, 0, 0, 42, 0); });
    host.until_posted();
    CHECK(result.wait_for(80ms) == std::future_status::timeout);
    host.copy_notice();
    CHECK(result.wait_for(2s) == std::future_status::ready);
    CHECK(result.get() == kIOReturnSuccess && copied == 1);
  }
  // A flip completion releases only the previous source; it need not wait for its own copy.
  {
    Host host; uint64_t copied = 99;
    auto result = std::async(std::launch::async, [&] { return host.present(1, 7, &copied, 0, 0, 0, 42, 0); });
    host.until_posted();
    CHECK(host.present_answered(42, RGFX_STATUS_OK));
    CHECK(result.wait_for(2s) == std::future_status::ready);
    CHECK(result.get() == kIOReturnSuccess && copied == 0);
  }
  // Rejection grants no reuse permission for this source.
  {
    Host host; uint64_t copied = 99;
    auto result = std::async(std::launch::async, [&] { return host.present(1, 7, &copied, 0, 0, 0, 42, 0); });
    host.until_posted();
    CHECK(host.present_answered(42, 5));
    CHECK(result.get() == kIOReturnUnsupported && copied == 0);
  }
  // A disconnected guest does not leave a pending completion entry or a blocked caller.
  {
    Host host; uint64_t copied = 99;
    auto result = std::async(std::launch::async, [&] { return host.present(1, 7, &copied, 0, 0, 0, 42, 0); });
    host.until_posted(); gone = true;
    CHECK(result.wait_for(2s) == std::future_status::ready);
    CHECK(result.get() == kIOReturnAborted && copied == 0 && host.copies_.empty());
  }
}
'''.replace("HANDLERS", handlers)
        with TemporaryDirectory() as fixture:
            directory = Path(fixture)
            cpp, binary = directory / "present.cpp", directory / "present"
            cpp.write_text(harness)
            subprocess.run([compiler, "-std=c++17", "-pthread", str(cpp), "-o", str(binary)], check=True)
            subprocess.run([str(binary)], check=True, timeout=10)


if __name__ == "__main__":
    unittest.main()
