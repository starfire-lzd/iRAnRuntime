# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import subprocess
import shutil
import unittest

ROOT = Path(__file__).resolve().parents[2]
KERNEL = ROOT / 'app/src/main/cpp/kernel'


class KernelThreadDefaultsTest(unittest.TestCase):
    def compile_run(self, name, source):
        out = ROOT / 'build/kernel-thread-tests'
        out.mkdir(parents=True, exist_ok=True)
        cpp = out / (name + '.cpp')
        cpp.write_text(source)
        binary = out / name
        subprocess.run(['c++', '-std=c++20', '-I', str(KERNEL), str(cpp), '-o', str(binary)], check=True)
        subprocess.run([str(binary)], check=True, timeout=20)

    @unittest.skipUnless(shutil.which('xcrun'), 'requires Xcode iPhoneOS SDK')
    def test_guest_probes_compile(self):
        out = ROOT / 'build/kernel-thread-tests'
        out.mkdir(parents=True, exist_ok=True)
        for relative in ['tests/ikernel/sigwait.c', 'tests/ikernel/cpunumber.c',
                         'tests/abi/pthread_defaults.c']:
            source = ROOT / relative
            subprocess.run(['xcrun', '--sdk', 'iphoneos', 'clang', '-arch', 'arm64',
                            '-miphoneos-version-min=16.0', '-O1', str(source), '-o',
                            str(out / ('guest-' + source.stem))], check=True)

    def test_sigpending_merges_host_thread_and_process(self):
        source = (KERNEL / 'signals.cpp').read_text()
        start = source.index('uint32_t guest_sigpending(')
        end = source.index('bool guest_sigchld_autoreap()', start)
        self.compile_run('sigpending', r"""
#include <signal.h>
#include <pthread.h>
#include <unistd.h>
#include <cstdint>
#include <cassert>
struct ThreadHost { uint32_t pending_sigs=0,guest_sigmask=0; };
uint32_t g_pending_guest_sigs=0;
constexpr int kDeliverableDarwinSigs[]={1,30,31};
namespace proc { int darwin_signal_to_linux(int d) {
 return d==30?SIGUSR1:d==31?SIGUSR2:d==1?SIGHUP:0;
} }
uint32_t read_host_sigmask_darwin() {return 1u<<29;}
""" + source[start:end] + r"""
int main() {
 constexpr uint32_t usr1=1u<<29,usr2=1u<<30,hup=1;
 ThreadHost th; assert(guest_sigpending(&th)==0);
 th.pending_sigs=usr1; g_pending_guest_sigs=usr2; th.guest_sigmask=usr1|usr2;
 assert(guest_sigpending(&th)==(usr1|usr2));
 th.guest_sigmask=usr2; assert(guest_sigpending(&th)==usr2);
 th.pending_sigs=0;g_pending_guest_sigs=0;th.guest_sigmask=usr1;
 sigset_t one,old; sigemptyset(&one);sigaddset(&one,SIGUSR1);
 assert(pthread_sigmask(SIG_BLOCK,&one,&old)==0);
 assert(pthread_kill(pthread_self(),SIGUSR1)==0);
 assert(guest_sigpending(&th)==usr1 && guest_sigpending(nullptr)==usr1);
 th.guest_sigmask=0;assert(guest_sigpending(&th)==0);th.guest_sigmask=usr1;
 int taken=0;assert(sigwait(&one,&taken)==0 && taken==SIGUSR1);
 assert(guest_sigpending(&th)==0);
 assert(kill(getpid(),SIGUSR1)==0);
 th.pending_sigs=hup;th.guest_sigmask=usr1|hup;
 assert(guest_sigpending(&th)==(usr1|hup));
 assert(sigwait(&one,&taken)==0 && taken==SIGUSR1);
 assert(guest_sigpending(&th)==hup && th.pending_sigs==hup);
 assert(pthread_sigmask(SIG_SETMASK,&old,nullptr)==0);
}
""")

    def test_sigpending_syscall_copyout(self):
        source = (KERNEL / 'bsd_misc.cpp').read_text()
        start = source.index('    case B_sigpending:')
        end = source.index('    case B_task_read_for_pid:', start)
        self.compile_run('sigpending-copyout', r"""
#include <cstdint>
#include <cstring>
#include <cassert>
#include <initializer_list>
struct Sys { int err; static Sys ok(){return {0};} static Sys fail(int e){return {e};} };
struct Ctx { void* th; }; constexpr int B_sigpending=52;
namespace d {constexpr int EFAULT_=14;}
uint32_t guest_sigpending(void* th) {assert(th);return 0x60000000;}
bool copy_out(uint64_t to,const void* src,size_t n) {
 if(to==0 || to==1)return false; memcpy(reinterpret_cast<void*>(to),src,n);return true;
}
bool call(Ctx& c,int n,const uint64_t* a,Sys* out) { switch(n) {
""" + source[start:end] + r"""
 default:return false; } }
int main() {
 int marker;Ctx c{&marker};Sys result{};uint32_t pending=0;
 uint64_t arg=reinterpret_cast<uint64_t>(&pending);
 assert(call(c,B_sigpending,&arg,&result) && !result.err && pending==0x60000000);
 for(uint64_t bad: {0ull,1ull}) {assert(call(c,B_sigpending,&bad,&result) && result.err==14);}
}
""")

    def test_packed_registration(self):
        source = (KERNEL / 'bsd.cpp').read_text()
        start = source.index('        uint64_t main_qos =', source.index('case B_bsdthread_register:'))
        end = source.index('        // An app', start)
        self.compile_run('pthread-defaults', '''
#include <cstdint>
#include <cstring>
#include <cassert>
int main() {
  bool app=true; uint8_t bytes[56]; memset(bytes, 0xAA, sizeof bytes); auto* data=bytes;
''' + source[start:end] + '''
  uint64_t hint_read; uint32_t policy_read;
  memcpy(&hint_read, data+36, 8); memcpy(&policy_read,data+44,4);
  assert(hint_read==0x16f000000ull && policy_read==0);
  assert(data[35]==0xAA && data[48]==0xAA);
}
''')

    def test_signal_entry_preserves_errno(self):
        source = (KERNEL / 'signals.cpp').read_text()
        start = source.index('  struct KeepErrno {', source.index('extern "C" void idroid_signal_dispatch'))
        end = source.index('  auto* uc', start)
        self.compile_run('signal-errno', '''
#include <cerrno>
#include <cassert>
void dispatch(bool early) {
''' + source[start:end] + '''
 errno=EFAULT; if(early) return; errno=EBADF;
}
int main() { errno=ENOENT; dispatch(true); assert(errno==ENOENT);
 errno=EAGAIN; dispatch(false); assert(errno==EAGAIN); }
''')

    def test_cpu_and_cluster_assignment(self):
        source = (KERNEL / 'cpu_topo.h').read_text()
        start = source.index('inline uint64_t cpu_register(')
        self.compile_run('cpu-register', '''
#include <cstdint>
#include <cstddef>
#include <cassert>
#include <cstring>
struct Mask { bool cpus[256]{}; };
#define CPU_ISSET(c,m) ((m)->cpus[c])
struct Info { int total=8,p_cpus=2,e_cpus=6; bool heterogeneous=true; Mask p_mask,e_mask; };
void fill_cpu_to_cluster(const Info& t, uint8_t* out, size_t len) {
 memset(out,0,len); for(int c=0;c<t.total && c<len;++c) out[c]=t.heterogeneous && t.p_mask.cpus[c];
}
namespace idroid::cpu_topo {
''' + source[start:] + '''
int main() {
 using namespace idroid::cpu_topo; Info t;
 for(int c=0;c<8;++c) (c<2?t.p_mask:t.e_mask).cpus[c]=true;
 uint32_t seen=0;
 for(uint32_t n=0;n<24;++n) { auto cpu=thread_cpu(t,n); assert(cpu<8);
 assert((cpu<2)==(n%2==0)); seen|=1u<<cpu;
 assert(cpu_register(t,cpu)==(cpu|((cpu<2?1ull:0ull)<<12))); }
 assert(seen==255); t.heterogeneous=false;
 for(uint32_t n=0;n<16;++n) assert(thread_cpu(t,n)==n%8);
 t.total=0; assert(thread_cpu(t,9)==0);
}
''')

    def test_thread_host_read_stub(self):
        source = (KERNEL / 'loader.cpp').read_text()
        start = source.index('// The fields of ThreadHost that stubs load.')
        end = source.index('using TSDSites', start)
        self.compile_run('host-read-stub', r"""
#include <cstdint>
#include <cassert>
#include <initializer_list>
struct ThreadHost { uint64_t head[2], tsd, cpu_register; };
constexpr uint32_t kMrsTpidrEl0=0xD53BD040;
bool encode_b(uint64_t from,uint64_t to,uint32_t* out) {
 int64_t d=to-from; if(d<-(1ll<<27) || d>=(1ll<<27)) return false;
 *out=0x14000000u|((d>>2)&0x3ffffff); return true;
}
""" + source[start:end] + r"""
int main() {
 uint32_t stub[3]{}, branch=0; auto pc=reinterpret_cast<uint64_t>(stub)+128;
 auto target=[](uint64_t pc,uint32_t insn) {
   int32_t delta=static_cast<int32_t>(insn<<6)>>4; return pc+delta;
 };
 for(auto off:{kOffTsd,kOffCpuRegister}) {
   assert(emit_host_read(stub,pc,7,off,&branch));
   assert(stub[0]==(kMrsTpidrEl0|7));
   assert(stub[1]==(0xF9400000u|((off/8)<<10)|(7<<5)|7));
   assert(target(pc,branch)==reinterpret_cast<uint64_t>(stub));
   assert(target(reinterpret_cast<uint64_t>(stub)+8,stub[2])==pc+4);
 }
 auto original=branch;
 assert(!emit_host_read(stub,pc,31,kOffCpuRegister,&branch) && branch==original);
 assert(!emit_host_read(stub,pc+(1ull<<28),7,kOffCpuRegister,&branch) && branch==original);
}
""")

    def test_cpu_stubs_follow_pacga_reservation(self):
        source = (KERNEL / 'loader.cpp').read_text()
        start = source.index('  patch_shared_cache_fast_svc(tsd_text, cpu_reads);')
        end = source.index('  for (auto text : tsd_text)', start)
        initialization = source[start:end]
        self.assertLess(initialization.index('reserve_pacga_regions();'),
                        initialization.index('patch_cpu_reads(cpu_reads);'))

    def test_sigwait_selection_consumption_and_retry(self):
        self.compile_run('sigwait', '''
#include <signal.h>
#include <time.h>
#include <cerrno>
#include <cassert>
#include <cstdint>
int calls=0;
int fake_wait(const sigset_t*,siginfo_t*,const timespec*) { ++calls; if(calls==1) {errno=EINTR;return -1;} return SIGUSR1; }
#define sigtimedwait fake_wait
#include "sigwait.h"
#undef sigtimedwait
struct Env {
 int linux_of(int d) const {return d==30?SIGUSR1:d==15?SIGTERM:0;}
 bool ignored(int) const {return false;}
 bool interrupted() const {return false;}
 void dequeued(int) const {}
};
int main() { using namespace idroid::sigwait; Env env;
 assert(waited(bit(9)|bit(17))==0);
 assert(ignores(20,0,false) && !ignores(19,1,false));
 uint32_t thread=bit(30)|bit(15), process=0;
 assert(take(thread,&thread,&process,env)==15 && thread==bit(30));
 assert(take(bit(30),&thread,&process,env)==30 && thread==0);
 assert(take(bit(30),&thread,&process,env)==30 && calls==2);
}
''')
