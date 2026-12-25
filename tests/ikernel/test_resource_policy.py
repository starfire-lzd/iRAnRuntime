# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class ResourcePolicyTest(unittest.TestCase):
    def test_launchservices_system_store_scope(self):
        source = (ROOT / 'app/src/main/cpp/kernel/proc.cpp').read_text()
        begin = source.index('bool sandboxed(int32_t pid)')
        end = source.index('void set_sandbox_bypass(', begin)
        harness = r'''
#include <cassert>
#include <cstdint>
#include <cstring>
struct Proc { const char *path; bool sandboxed; int lock; };
Proc reader{"/usr/libexec/lsd", true}, target{"/usr/libexec/pkd", true}, *g=&reader;
namespace identity { bool mobile=true; bool phone() { return mobile; } }
namespace shm { struct Hold { explicit Hold(int) {} }; }
Proc& self() { return reader; }
Proc* by_pid(int pid) { return pid == 1 ? &target : nullptr; }
'''
        checks = r'''
int main() {
  assert(!sandboxed(1));
  identity::mobile=false;
  assert(sandboxed(1));
  identity::mobile=true;
  target.path="/usr/libexec/locationd";
  assert(!sandboxed(1));
  target.path="/private/var/containers/Bundle/Application/App.app/pkd";
  assert(sandboxed(1));
  target.path=reader.path="/usr/libexec/pkd";
  assert(sandboxed(1));
}
'''
        with tempfile.TemporaryDirectory() as temp:
            cpp = Path(temp) / 'store.cpp'
            binary = Path(temp) / 'store'
            cpp.write_text(harness + source[begin:end] + checks)
            subprocess.run(['c++', '-std=c++17', str(cpp), '-o', str(binary)], check=True)
            subprocess.run([str(binary)], check=True)

    def test_pressure_releases_expired_protection_and_keeps_system_services(self):
        source = (ROOT / 'app/src/main/cpp/kernel/proc.cpp').read_text()
        begin = source.index('int resource_shed_tier(')
        end = source.index('void shed_under_pressure()', begin)
        harness = r'''
#include "guest/runtime-manager/resource-policy.h"
#include <cassert>
#include <cstring>
struct ShedLevels { long ondemand_pct; };
int shed_tier(const char*,long,const ShedLevels&) { return 1; }
bool is_protected_daemon(const char* path) { return !strcmp(path,"system"); }
'''
        checks = r'''
int main() {
  runtime_resource_policy p{}; ShedLevels levels{12};
  assert(resource_shed_tier(p,"app",1,levels,100)==1);
  p.flags=RUNTIME_RESOURCE_MANAGED;
  assert(resource_shed_tier(p,"app",20,levels,100)==-1);
  assert(resource_shed_tier(p,"app",10,levels,100)==0);
  p.protect_until_ns=101;
  assert(resource_shed_tier(p,"app",1,levels,100)==-1);
  assert(resource_shed_tier(p,"app",1,levels,101)==0);
  assert(resource_shed_tier(p,"system",1,levels,102)==-1);
}
'''
        with tempfile.TemporaryDirectory() as temp:
            cpp = Path(temp) / 'pressure.cpp'
            binary = Path(temp) / 'pressure'
            cpp.write_text(harness + source[begin:end] + checks)
            subprocess.run(['c++', '-std=c++20', '-I', str(ROOT), str(cpp), '-o', str(binary)], check=True)
            subprocess.run([str(binary)], check=True)

    def test_pressure_candidate_order_protection_and_budget(self):
        source = (ROOT / 'app/src/main/cpp/kernel/proc.cpp').read_text()
        levels = source[source.index('ShedLevels shed_levels('):source.index('namespace {', source.index('ShedLevels shed_levels('))]
        begin = source.index('int resource_shed_tier(')
        end = source.index('// Copies a NUL-terminated guest path', begin)
        harness = r'''
#include "guest/runtime-manager/resource-policy.h"
#include <algorithm>
#include <atomic>
#include <cassert>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <csignal>
#include <cstring>
#include <string_view>
#include <vector>
constexpr int kMaxProcs=16;
struct ShedLevels { long ondemand_pct, interactive_pct, severe_pct; };
bool is_protected_daemon(const char* path) { return !strcmp(path,"system"); }
bool is_webkit_helper(std::string_view) { return false; }
bool is_early_shed_appex(const char*) { return false; }
namespace commpage { uint64_t absolute_time() { return 100; } uint64_t ticks_to_ns_saturating(uint64_t t) { return t; } }
namespace shm { struct Hold { explicit Hold(int) {} }; }
struct Pressure { int16_t level; bool incomplete; };
struct PressureStore { void store(Pressure) {} };
struct MemoryPressure { Pressure sample(long total, long available) { return {static_cast<int16_t>(available*100/total),false}; } };
MemoryPressure& memory_pressure() { static MemoryPressure p; return p; }
struct Proc { bool used=false, exited=false; int host_pid=0, pid=0; char path[256]{}; runtime_resource_policy resource{}; };
struct Table { int lock=0; PressureStore pressure; Proc procs[kMaxProcs]; } table;
Table* g=&table;
FILE* fake_meminfo(const char* path,const char* mode) {
  assert(!strcmp(path,"/proc/meminfo") && !strcmp(mode,"re"));
  FILE* f=tmpfile(); assert(f);
  fputs("MemTotal: 16777216 kB\nMemAvailable: 1677721 kB\nSwapTotal: 0 kB\nSwapFree: 0 kB\n",f);
  rewind(f); return f;
}
std::vector<int> killed;
int record_kill(int pid,int signal) { assert(signal==SIGKILL); killed.push_back(pid); return 0; }
int memorystatus_level() { return 10; }
void logf(const char*,...) {}
#define fopen fake_meminfo
#define kill record_kill
'''
        checks = r'''
#undef fopen
#undef kill
int main() {
  for (int i=0;i<12;++i) {
    auto& p=table.procs[i];
    p.used=true; p.pid=20+i; p.host_pid=100+i;
    snprintf(p.path,sizeof p.path,"app-%d",i);
    p.resource.flags=RUNTIME_RESOURCE_MANAGED;
    p.resource.memory_priority=12-i;
  }
  // The lowest priority process remains protected, despite sorting first.
  table.procs[0].resource.memory_priority=0;
  table.procs[0].resource.protect_until_ns=101;
  // A system daemon remains protected after its timed protection expires.
  strcpy(table.procs[1].path,"system");
  table.procs[1].resource.memory_priority=0;
  table.procs[1].resource.protect_until_ns=99;
  assert(shed_budget(16777216,1677721,0,0,0)==8);
  shed_under_pressure();
  assert(killed.size()==8);
  for (int i=0;i<8;++i) assert(killed[i]==111-i);
  // Remaining eligible priorities 9 and 10 are outside this sampling budget.
  assert(std::find(killed.begin(),killed.end(),102)==killed.end());
  assert(std::find(killed.begin(),killed.end(),103)==killed.end());
  assert(std::find(killed.begin(),killed.end(),100)==killed.end());
  assert(std::find(killed.begin(),killed.end(),101)==killed.end());
}
'''
        with tempfile.TemporaryDirectory() as temp:
            cpp = Path(temp) / 'candidates.cpp'
            binary = Path(temp) / 'candidates'
            cpp.write_text(harness + levels + source[begin:end] + checks)
            subprocess.run(['c++', '-std=c++20', '-I', str(ROOT), str(cpp), '-o', str(binary)], check=True)
            subprocess.run([str(binary)], check=True)

    def test_identity_permissions_expiry_and_independent_processes(self):
        source = (ROOT / 'app/src/main/cpp/kernel/proc.cpp').read_text()
        begin = source.index('int resource_policy(')
        end = source.index('// The action of XNU', begin)
        harness = r'''
#include "guest/runtime-manager/resource-policy.h"
#include <cassert>
#include <chrono>
#include <cstdint>
#include <atomic>
#include <ctime>
namespace commpage { uint64_t absolute_time() { return 1; } uint64_t ticks_to_ns_saturating(uint64_t t) { return t; } }
namespace d { enum { EPERM_=1, ESRCH_=3, EINVAL_=22, ENOTSUP_=45 }; }
namespace shm { struct Hold { explicit Hold(int) {} }; template<class T> void wake_all(T*) {} }
struct CpuUsageBudget { void reset() {} };
int start_reaper() { return 0; }
bool clock_ok=true;
int mock_cpu_clock(int,clockid_t* out) { *out=CLOCK_PROCESS_CPUTIME_ID; return clock_ok ? 0 : 1; }
#define clock_getcpuclockid mock_cpu_clock
struct Proc { int pid=2; bool exited=false; int host_pid=10;
  uint64_t start_abstime=123; runtime_resource_policy resource{};
  CpuUsageBudget cpu_budget; int32_t cpu_throttled=0;
  std::atomic<uint32_t> suspend_seq{0}, child_events{0}; };
struct Table { int lock=0; std::atomic<uint32_t> cpu_limits{0}; Proc procs[3]; } table;
Table* g=&table;
int caller=1, current=2;
int self_pid() { return caller; }
Proc& self() { return table.procs[current]; }
Proc* by_pid(int pid) { for (auto& p: table.procs) if(p.pid==pid) return &p; return nullptr; }
'''
        checks = r'''
int main() {
  table.procs[1].pid=3; table.procs[2].pid=1;
  runtime_resource_policy p{};
  assert(resource_policy(2,false,&p)==0 && p.start_abstime==123 && p.version==1);
  p.flags=RUNTIME_RESOURCE_MANAGED;
  p.memory_priority=10;
  assert(resource_policy(2,true,&p)==0);
  current=0; assert(!gpu_execution_allowed());
  current=1; assert(gpu_execution_allowed()); current=2;
  assert(table.procs[0].child_events==0 && table.procs[2].child_events==0);
  p.flags|=RUNTIME_RESOURCE_GPU_ALLOWED;
  assert(resource_policy(2,true,&p)==0);
  current=0; assert(gpu_execution_allowed()); current=2;
  p.start_abstime=122; assert(resource_policy(2,true,&p)==70);
  p.start_abstime=123; p.cpu_min_percent=10;
  assert(resource_policy(2,true,&p)==45); p.cpu_min_percent=0;
  p.cpu_max_percent=101; assert(resource_policy(2,true,&p)==22);
  p.cpu_max_percent=50;
  clock_ok=false; assert(resource_policy(2,true,&p)==45);
  clock_ok=true; assert(resource_policy(2,true,&p)==0);
  assert(table.cpu_limits==1 && table.procs[2].child_events==1);
  assert(table.procs[0].child_events==0);
  table.procs[0].cpu_throttled=1;
  assert(resource_policy(2,true,&p)==0 && table.procs[0].cpu_throttled==1);
  assert(table.procs[2].child_events==1);
  p.cpu_max_percent=0; assert(resource_policy(2,true,&p)==0);
  assert(table.cpu_limits==0 && table.procs[0].cpu_throttled==0);
  p.protect_until_ns=std::chrono::duration_cast<std::chrono::nanoseconds>(
    std::chrono::steady_clock::now().time_since_epoch()).count()+31000000000ULL;
  assert(resource_policy(2,true,&p)==22);
  p.protect_until_ns=1; assert(resource_policy(2,true,&p)==0);
  p.memory_priority=101; assert(resource_policy(2,true,&p)==22);
  caller=2; assert(resource_policy(2,false,&p)==1); caller=1;
  table.procs[0].exited=true; assert(resource_policy(2,false,&p)==3);
  assert(resource_policy(99,false,&p)==3);
}
'''
        with tempfile.TemporaryDirectory() as temp:
            cpp = Path(temp) / 'check.cpp'
            binary = Path(temp) / 'check'
            cpp.write_text(harness + source[begin:end] + checks)
            subprocess.run(['c++', '-std=c++20', '-I', str(ROOT), str(cpp), '-o', str(binary)], check=True)
            subprocess.run([str(binary)], check=True)
