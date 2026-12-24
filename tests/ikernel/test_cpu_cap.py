# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
KERNEL = ROOT / 'app/src/main/cpp/kernel'


class CpuCapTest(unittest.TestCase):
    def test_gate_allows_signals_termination_and_independent_thread_suspend(self):
        source = (KERNEL / 'proc.cpp').read_text()
        begin = source.index('void wait_cpu_budget(')
        end = source.index('namespace {', begin)
        harness = r'''
#include <atomic>
#include <cassert>
#include <cstdint>
struct ThreadHost { int terminating=0, suspend_count=0; bool pending=false; };
struct Proc { int cpu_throttled=0; std::atomic<uint32_t> suspend_seq{0}; } process;
int marker=0; int* g=&marker;
Proc& self() { return process; }
bool guest_signal_has_pending(ThreadHost* th) { return th->pending; }
int waits=0;
namespace shm { void wait_raw(std::atomic<uint32_t>*,uint32_t,int64_t timeout) {
  assert(timeout==5000000); ++waits; process.cpu_throttled=0;
} }
'''
        checks = r'''
int main() {
  ThreadHost thread;
  wait_cpu_budget(&thread); assert(waits==0);
  process.cpu_throttled=1; thread.pending=true;
  wait_cpu_budget(&thread); assert(waits==0);
  thread.pending=false; thread.terminating=1;
  wait_cpu_budget(&thread); assert(waits==0);
  thread.terminating=0; thread.suspend_count=1;
  wait_cpu_budget(&thread); assert(waits==0);
  thread.suspend_count=0;
  wait_cpu_budget(&thread); assert(waits==1 && !process.cpu_throttled);
}
'''
        with tempfile.TemporaryDirectory() as temp:
            cpp = Path(temp) / 'gate.cpp'
            binary = Path(temp) / 'gate'
            cpp.write_text(harness + source[begin:end] + checks)
            subprocess.run(['c++', '-std=c++20', str(cpp), '-o', str(binary)], check=True)
            subprocess.run([str(binary)], check=True)

    def test_clock_failure_releases_gate_and_stops_sampling(self):
        source = (KERNEL / 'proc.cpp').read_text()
        begin = source.index('static bool update_cpu_budgets() {')
        end = source.index('}  // namespace', begin)
        harness = r'''
#include "cpu_budget.h"
#include "../../../../../guest/runtime-manager/resource-policy.h"
#include <algorithm>
#include <atomic>
#include <cassert>
#include <chrono>
#include <ctime>
using namespace idroid::proc;
namespace shm { struct Hold { explicit Hold(int) {} }; template<class T> void wake_all(T*) {} }
struct Execution { int active() { return 0; } };
struct Proc {
  bool used=true, exited=false; int pid=2, host_pid=10;
  runtime_resource_policy resource{}; CpuUsageBudget cpu_budget;
  int32_t cpu_throttled=0; std::atomic<uint32_t> suspend_seq{0}; Execution execution;
};
struct Table { int lock=0; Proc procs[2]; std::atomic<uint32_t> cpu_limits{0}; } table;
Table* g=&table;
constexpr int kMaxProcs=2;
int notified=0; bool clock_failure=false;
void notify_process_suspend(int) { ++notified; }
int fake_clock(int,clockid_t* out) { *out=CLOCK_PROCESS_CPUTIME_ID; return clock_failure; }
#define clock_getcpuclockid fake_clock
'''
        checks = r'''
int main() {
  table.procs[1].pid=3;
  table.procs[0].resource.cpu_max_percent=20;
  assert(update_cpu_budgets() && table.cpu_limits==1);
  table.procs[0].cpu_throttled=1;
  clock_failure=true;
  assert(!update_cpu_budgets());
  assert(table.cpu_limits==0 && table.procs[0].cpu_throttled==0);
  assert(table.procs[0].resource.cpu_max_percent==0 && notified==0);
}
'''
        impl_begin = source.index('void CpuUsageBudget::reset()')
        impl_end = source.index('// A knote lives', impl_begin)
        implementation = 'namespace idroid::proc {\n' + source[impl_begin:impl_end] + '}\n'
        with tempfile.TemporaryDirectory() as temp:
            cpp = Path(temp) / 'clock.cpp'
            binary = Path(temp) / 'clock'
            cpp.write_text(harness + implementation + source[begin:end] + checks)
            subprocess.run(['c++', '-std=c++20', '-I', str(KERNEL), str(cpp), '-o', str(binary)], check=True)
            subprocess.run([str(binary)], check=True)

    def test_budget_debt_changes_unlimited_and_multithread_cpu(self):
        source = (KERNEL / 'proc.cpp').read_text()
        start = source.index('void CpuUsageBudget::reset()')
        implementation = source[start:source.index('// A knote lives', start)]
        harness = r'''
#include "cpu_budget.h"
#include <algorithm>
#include <atomic>
#include <cassert>
#include <chrono>
#include <csignal>
#include <cstdio>
#include <thread>
namespace idroid::proc {
'''
        checks = r'''
}
using idroid::proc::CpuUsageBudget;
uint64_t ns(clockid_t clock) { timespec t{}; assert(!clock_gettime(clock,&t)); return uint64_t(t.tv_sec)*1000000000+t.tv_nsec; }
struct Control { std::atomic<bool> throttle{false}, stop{false}; };
Control* control;
void gate(int) {
  while(control->throttle.load() && !control->stop.load()) {
    timespec t{0,1000000}; nanosleep(&t,nullptr);
  }
}
int main() {
  CpuUsageBudget b;
  assert(!b.sample(1000000000,0,20));
  assert(b.sample(1010000000,40000000,20));
  assert(b.sample(1020000000,40000000,20)); // debt survives the next sample
  assert(!b.sample(1210000000,40000000,20));
  assert(!b.sample(1220000000,100000000,0));
  assert(!b.sample(1230000000,100000000,50)); // new policy starts a fresh bucket
  assert(!b.sample(1240000000,101000000,50));
  Control local; control=&local;
  struct sigaction act{}; act.sa_handler=gate; sigemptyset(&act.sa_mask);
  assert(!sigaction(SIGUSR1,&act,nullptr));
  auto loop=[] { volatile uint64_t value=1; while(!control->stop.load(std::memory_order_relaxed)) value=value*6364136223846793005ULL+1; };
  std::thread first(loop), second(loop);
  auto notify=[&] { pthread_kill(first.native_handle(),SIGUSR1); pthread_kill(second.native_handle(),SIGUSR1); };
  clockid_t clock=CLOCK_PROCESS_CPUTIME_ID;
  CpuUsageBudget live;
  const uint64_t start=ns(CLOCK_MONOTONIC), cpu_start=ns(clock);
  bool saw_throttle=false;
  while(ns(CLOCK_MONOTONIC)-start<1200000000ULL) {
    bool throttled=live.sample(ns(CLOCK_MONOTONIC),ns(clock),20);
    control->throttle.store(throttled); saw_throttle|=throttled;
    if(throttled) notify();
    timespec t{0,5000000}; nanosleep(&t,nullptr);
  }
  const auto consumed=ns(clock)-cpu_start;
  assert(saw_throttle && consumed>100000000 && consumed<450000000);
  // A normal signal/exit condition can leave the quota wait while still throttled.
  control->throttle.store(true); notify(); control->stop.store(true);
  notify(); first.join(); second.join();
  printf("two threads: %.1f ms process CPU / 1200 ms wall at 20%% cap\n", consumed/1e6);
}
'''
        with tempfile.TemporaryDirectory() as temp:
            cpp = Path(temp) / 'check.cpp'
            binary = Path(temp) / 'check'
            cpp.write_text(harness + implementation + checks)
            subprocess.run(['c++', '-std=c++20', '-pthread', '-I', str(KERNEL), str(cpp), '-o', str(binary)], check=True)
            subprocess.run([str(binary)], check=True, timeout=10)
