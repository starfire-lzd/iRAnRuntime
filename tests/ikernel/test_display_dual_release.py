# SPDX-License-Identifier: GPL-3.0-or-later
"""双显示共享缓冲区的释放与裁剪回归。"""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


def function(source, signature):
    start = source.index(signature)
    brace = source.index('{', start)
    end, depth = brace + 1, 1
    while depth:
        depth += (source[end] == '{') - (source[end] == '}')
        end += 1
    return source[start:end]


class DualDisplayReleaseTest(unittest.TestCase):
    def test_two_consumers_acknowledge_once_after_merged_release(self):
        source = (ROOT / 'app/src/main/cpp/display/display.c').read_text()
        shared = source[source.index('struct FrameRelease {'):source.index('// The generation check')]
        callback = function(source, 'static void on_buffer_release(')
        harness = r'''
#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
typedef int AHardwareBuffer;
static int buffer_drops;
static void AHardwareBuffer_release(AHardwareBuffer* buffer) { (void)buffer; ++buffer_drops; }
SHARED
static pthread_mutex_t g_client_lock = PTHREAD_MUTEX_INITIALIZER;
static int g_client = 42;
static uint32_t g_generation = 7;
static int acknowledgements, deferred, shutdowns, merges, closes, fail_merge, defer;
struct sync_merge_data { char name[32]; int fd2, fence; };
#define SYNC_IOC_MERGE 1
static int merge_fences(int fd, unsigned long operation, struct sync_merge_data* value) {
    assert(operation == SYNC_IOC_MERGE && fcntl(fd, F_GETFD) >= 0 && fcntl(value->fd2, F_GETFD) >= 0);
    ++merges;
    if (fail_merge) { errno = EINVAL; return -1; }
    value->fence = dup(fd);
    assert(value->fence >= 0);
    return 0;
}
static int close_fence(int fd) { ++closes; return close(fd); }
static int stop_client(int fd, int how) { assert(fd == 42 && how == 2); ++shutdowns; return 0; }
static int release_now(const struct FrameRelease* frame) {
    assert(frame->generation == 7 && frame->seq == 9);
    if (defer) return 0;
    ++acknowledgements;
    return 1;
}
static void defer_release(const struct FrameRelease* frame) {
    ++deferred;
    if (frame->fence >= 0) close_fence(frame->fence);
}
#define ioctl merge_fences
#define close close_fence
#define shutdown stop_client
#define SHUT_RDWR 2
CALLBACK
#undef close
static int fence(void) { int fd = open("/dev/null", O_RDONLY); assert(fd >= 0); return fd; }
static struct FrameRelease* group(int pending, int retained) {
    struct FrameRelease* frame = calloc(1, sizeof *frame);
    *frame = (struct FrameRelease){.generation=7,.seq=9,.fence=-1,.pending=pending,.retained=retained};
    return frame;
}
int main(void) {
    on_buffer_release(NULL, fence()); assert(closes == 1);
    closes = 0;
    on_buffer_release(group(1,0), fence());
    assert(acknowledgements == 1 && closes == 1);
    struct FrameRelease* frame = group(2,1);
    g_current_release = frame;
    int a = fence(), b = fence();
    on_buffer_release(frame, a);
    assert(acknowledgements == 1 && frame->pending == 1 && fcntl(a,F_GETFD) >= 0);
    on_buffer_release(frame, b);
    assert(acknowledgements == 2 && merges == 1 && frame->pending == 0);
    assert(fcntl(a,F_GETFD) < 0 && fcntl(b,F_GETFD) < 0);
    g_current_acquire = fence();
    int acquired = g_current_acquire;
    g_current_buffer = &(int){1};
    drop_current_frame();
    assert(!g_current_release && !g_current_buffer && buffer_drops == 1 && fcntl(acquired,F_GETFD) < 0);
    frame = group(2,1);
    g_current_release = frame;
    drop_current_frame();
    on_buffer_release(frame, -1); assert(acknowledgements == 2);
    on_buffer_release(frame, fence()); assert(acknowledgements == 3);
    fail_merge = 1;
    frame = group(2,0);
    on_buffer_release(frame, fence()); on_buffer_release(frame, fence());
    assert(acknowledgements == 3 && shutdowns == 1);
    fail_merge = 0;
    g_current_release = frame = group(2,1);
    g_current_ready = 1;
    g_current_acquire = fence();
    int preview = -1;
    assert(retain_current_frame(&preview) == frame && frame->pending == 3);
    assert(preview >= 0 && preview != g_current_acquire);
    drop_current_frame();
    assert(fcntl(preview,F_GETFD) >= 0);
    close(preview);
    on_buffer_release(frame, fence()); on_buffer_release(frame, fence());
    assert(acknowledgements == 3);
    on_buffer_release(frame, fence());
    assert(acknowledgements == 4);
    assert(!retain_current_frame(&preview));
    defer = 1; closes = 0;
    on_buffer_release(group(1,0), fence());
    assert(deferred == 1 && closes == 1);
    return 0;
}
'''.replace('SHARED', shared).replace('CALLBACK', callback)
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            path = work / 'release.c'
            path.write_text(harness)
            compiler = shutil.which('clang') or shutil.which('cc')
            subprocess.run([compiler, '-std=c11', '-Wall', '-Wextra', '-Werror', '-pthread',
                            '-fsanitize=address', str(path), '-o', str(work / 'release')], check=True)
            subprocess.run([str(work / 'release')], check=True, timeout=10)


if __name__ == '__main__':
    unittest.main()
