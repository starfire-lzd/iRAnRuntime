// SPDX-License-Identifier: GPL-3.0-or-later

// The commpages: the read-write one at 0xFFFFFC000 and the read-only one at 0xFFFFF4000
// (layout version 1). Offsets from xnu osfmk/arm/cpu_capabilities.h.
#include <fcntl.h>
#include <sys/auxv.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/sysinfo.h>
#include <unistd.h>

#include <atomic>
#include <cerrno>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <initializer_list>

#include "commpage.h"
#include "fileport.h"
#include "proc.h"
#include "path.h"
#include "cpu_topo.h"
#include "log.h"
#include "signals.h"
#include "quiescent.h"
#include "vm.h"

extern "C" __attribute__((visibility("hidden"))) uint64_t g_fast_time_boot_cnt = 0;
extern "C" __attribute__((visibility("hidden"))) uint64_t g_fast_time_mul_int = 0;
extern "C" __attribute__((visibility("hidden"))) uint64_t g_fast_time_mul_frac = 0;
extern "C" __attribute__((visibility("hidden"))) uint32_t g_fast_time_mode = 0;

namespace idroid::commpage {
namespace {

template <typename T>
void put(uint8_t* page, uint32_t off, T v) {
  memcpy(page + off, &v, sizeof v);
}

uint64_t cntvct() {
  uint64_t v;
  asm volatile("isb; mrs %0, cntvct_el0" : "=r"(v));
  return v;
}

const uint64_t host_rate = host_frequency();
const uint64_t boot_counter = cntvct();

// _COMM_PAGE_CPU_QUIESCENT_COUNTER: how many times every CPU has been through the kernel.
// dispatch_once and os_once keep its value in a token whose work is done, and a later call
// turns the token into ~0, "done for everybody", once the counter has moved by four: no CPU
// can then still hold something it read before the work. Code that reads tokens itself takes
// any other value for "not done yet", so the counter has to move.
//
// Here it moves on guest traps, by one, each step at least 4 ms after the one before (quiescent.h).
// Four steps take at least 12 ms: longer than the slowest scheduler tick (10 ms, HZ=100). That each
// CPU that ran the process has been in the host's kernel by then is a rule of thumb, not a proof:
// a kernel with full dynticks may leave a CPU alone that has one thread to run.
constexpr uint32_t kQuiescentCounter = 0x180;

// System flags share the guest page with a per-image quiescent counter.
constexpr uint32_t kMultiuserConfig = 0x108;  // _COMM_PAGE_MULTIUSER_CONFIG
struct Shared {
  uint8_t page[vm::kPage];
  quiescent::Pace pace;
};
constexpr size_t kSlotSize = 2 * vm::kPage;
constexpr size_t kSlots = proc::kMaxProcs + 1;
constexpr size_t kSharedSize = vm::kPage + kSlots * kSlotSize;
static_assert(sizeof(Shared) <= kSlotSize);

struct Config {
  uint32_t flags;
  size_t used;
};
Config* g_config = nullptr;
Shared* g_shared = nullptr;
int g_lease = -1;
char g_backing_path[path::kMax];

Shared* slot(size_t i) {
  return reinterpret_cast<Shared*>(reinterpret_cast<uint8_t*>(g_config) + vm::kPage + i * kSlotSize);
}

int private_descriptor(int fd) {
  if (fd < 0) fatal("commpage backing: open: %s", strerror(errno));
  const int result = fcntl(fd, F_DUPFD_CLOEXEC, fileport::kPrivate);
  close(fd);
  if (result < 0) fatal("commpage backing: reserve descriptor");
  return result;
}

// The open-file-description lock leases the slot until all forked processes
// running that image release their descriptor, including on signal death.
int new_description(int access) {
  return private_descriptor(open(g_backing_path, access | O_CLOEXEC));
}

bool lock_byte(int fd, off_t byte, short type, bool wait) {
  struct flock range{};
  range.l_type = type;
  range.l_whence = SEEK_SET;
  range.l_start = byte;
  range.l_len = 1;
  int result;
  do {
    result = fcntl(fd, wait ? F_OFD_SETLKW : F_OFD_SETLK, &range);
  } while (result < 0 && errno == EINTR);
  return result == 0;
}

void lock_config(int fd) {
  if (!lock_byte(fd, 0, F_WRLCK, true)) fatal("commpage: lock configuration: %s", strerror(errno));
}

bool slot_available(int fd, size_t i) {
  struct flock range{};
  range.l_type = F_WRLCK;
  range.l_whence = SEEK_SET;
  range.l_start = i + 1;
  range.l_len = 1;
  if (fcntl(fd, F_OFD_GETLK, &range) != 0) fatal("commpage: query image slot: %s", strerror(errno));
  return range.l_type == F_UNLCK;
}

uint32_t* user_flags(Shared* image) {
  return reinterpret_cast<uint32_t*>(image->page + kMultiuserConfig);
}

// Host HWCAPs -> Darwin cpu_capabilities64.
uint64_t capabilities(int ncpu) {
  unsigned long hw = getauxval(AT_HWCAP), hw2 = getauxval(AT_HWCAP2);
  uint64_t c = 0x100 /*AdvSIMD*/ | 0x400 /*Vfp*/ | 0x1000 /*Event*/ | 0x2000 /*FMA*/ |
               0x20 /*Cache64*/ | 0x80 /*FastThreadLocalStorage*/ | 0x800 /*UCNormalMemory*/;
  c |= static_cast<uint64_t>(ncpu & 0xFF) << 16;
  if (ncpu == 1) c |= 0x8000;
  if (hw & HWCAP_FPHP) c |= 0x8;                    // FP16
  if (hw & HWCAP_ASIMDHP) c |= 0x200;               // AdvSIMD HPFPCvt
  if (hw & HWCAP_ASIMDFHM) c |= 0x4000;             // FHM
  if (hw & HWCAP_AES) c |= 0x01000000;              // ARMv8 crypto
  if (hw & HWCAP_ATOMICS) c |= 0x02000000;          // LSE
  if (hw & HWCAP_CRC32) c |= 0x04000000;
  if (hw & HWCAP_SHA512) c |= 0x80000000ull;
  if (hw & HWCAP_SHA3) c |= 0x100000000ull;
  if (hw & HWCAP_FCMA) c |= 0x200000000ull;
  if (hw & HWCAP_FLAGM) c |= 0x10000000000ull;
  if (hw2 & HWCAP2_FLAGM2) c |= 0x20000000000ull;
  if (hw & HWCAP_ASIMDDP) c |= 0x40000000000ull;   // DotProd
  if (hw & HWCAP_ASIMDRDM) c |= 0x80000000000ull;
  if (hw & HWCAP_SB) c |= 0x200000000000ull;
  if (hw2 & HWCAP2_FRINT) c |= 0x400000000000ull;
  if (hw & HWCAP_LRCPC) c |= 0x1000000000000ull;
  if (hw & HWCAP_ILRCPC) c |= 0x2000000000000ull;
  if (hw & HWCAP_JSCVT) c |= 0x4000000000000ull;
  if (hw & HWCAP_PACA) c |= 0x8000000000000ull;    // instructions exist; keys are off
  if (hw & HWCAP_DCPOP) c |= 0x10000000000000ull;
  if (hw2 & HWCAP2_DCPODP) c |= 0x20000000000000ull;
  if (hw & HWCAP_USCAT) c |= 0x40000000000000ull;  // LSE2
  if (hw & HWCAP_DIT) c |= 0x200000000000000ull;
  // Never: SME/SME2 (Apple's ABI for them is not the host's), AMX, TPRO.
  return c;
}

}  // namespace

uint64_t frequency() { return kFrequency; }

const Scale host_scale = make_scale(host_rate);

uint64_t absolute_time() {
  return kFrequency + scale_ticks(cntvct() - boot_counter, host_scale);
}

void update_fast_time(bool allow) {
  g_fast_time_boot_cnt = boot_counter;
  g_fast_time_mul_int = host_scale.mul_int;
  g_fast_time_mul_frac = host_scale.mul_frac;
  const uint32_t mode = (allow && host_rate > 0) ? 1u : 0u;
  __atomic_store_n(&g_fast_time_mode, mode, __ATOMIC_RELEASE);
}

void quiescent_tick() {
  const auto now = [] {
    uint64_t v;
    asm volatile("mrs %0, cntvct_el0" : "=r"(v));
    return v;
  };
  auto& counter = *reinterpret_cast<std::atomic<uint64_t>*>(g_shared->page + kQuiescentCounter);
  quiescent::Claim step;
  if (quiescent::claim(counter, g_shared->pace, now(), host_rate, &step))
    quiescent::publish(counter, g_shared->pace, step, cntvct);
}

bool is_backing_fd(int fd) { return fd >= 0 && fd == g_lease; }

uint32_t multiuser_config() {
  return __atomic_load_n(user_flags(g_shared), __ATOMIC_ACQUIRE);
}

void set_multiuser_config(uint32_t flags) {
  const int fd = new_description(O_RDWR);
  lock_config(fd);
  g_config->flags = flags;
  for (size_t i = 0; i < g_config->used; ++i)
    __atomic_store_n(user_flags(slot(i)), flags, __ATOMIC_RELEASE);
  close(fd);
}

void install(const char* backing_dir) {
  int fd;
  if (!g_config) {
    if (mkdir(backing_dir, 0700) != 0 && errno != EEXIST)
      fatal("commpage backing directory: %s", strerror(errno));
    char directory[path::kMax];
    int length = snprintf(directory, sizeof directory, "%s/.commpage", backing_dir);
    if (length < 0 || static_cast<size_t>(length) + sizeof "/backing" > sizeof g_backing_path)
      fatal("commpage backing directory too long");
    if (mkdir(directory, 0700) != 0 && errno != EEXIST)
      fatal("commpage private backing directory: %s", strerror(errno));
    memcpy(g_backing_path, directory, length);
    memcpy(g_backing_path + length, "/backing", sizeof "/backing");
    if (unlink(g_backing_path) != 0 && errno != ENOENT)
      fatal("commpage old backing: %s", strerror(errno));
    fd = private_descriptor(open(g_backing_path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0600));
    if (ftruncate(fd, kSharedSize) != 0) fatal("commpage: size backing");
    void* map = mmap(nullptr, kSharedSize, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (map == MAP_FAILED) fatal("commpage: map backing");
    g_config = static_cast<Config*>(map);
  } else {
    fd = new_description(O_RDWR);
  }
  lock_config(fd);
  size_t i = 0;
  while (i < kSlots && !slot_available(fd, i)) ++i;
  if (i == kSlots) fatal("commpage: no free image slot");
  const int lease = new_description(O_RDONLY);
  if (!lock_byte(lease, i + 1, F_RDLCK, false)) fatal("commpage: acquire image slot: %s", strerror(errno));
  g_shared = slot(i);
  const auto offset = static_cast<off_t>(vm::kPage + i * kSlotSize);
  if (mmap(reinterpret_cast<void*>(vm::kCommpage), vm::kPage, PROT_READ, MAP_SHARED | MAP_FIXED,
           lease, offset) == MAP_FAILED ||
      mmap(reinterpret_cast<void*>(vm::kCommpageRo), vm::kPage, PROT_READ | PROT_WRITE,
           MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED, -1, 0) == MAP_FAILED)
    fatal("commpage map failed");
  if (g_lease >= 0) close(g_lease);
  g_lease = lease;
  memset(g_shared->page, 0, vm::kPage);
  *user_flags(g_shared) = g_config->flags;
  if (i >= g_config->used) g_config->used = i + 1;
  // The initial writable mapping retains the backing file after close.
  if (!lock_byte(fd, 0, F_UNLCK, false)) fatal("commpage: unlock configuration");
  close(fd);
  for (uint64_t addr : {vm::kCommpage, vm::kCommpageRo}) vm::mark(addr, vm::kPage, true);
  g_shared->pace.store(cntvct() & ~1ull, std::memory_order_relaxed);
  auto* rw = g_shared->page;
  auto* ro = reinterpret_cast<uint8_t*>(vm::kCommpageRo);
  int ncpu = static_cast<int>(sysconf(_SC_NPROCESSORS_CONF));
  uint64_t caps = capabilities(ncpu);
  struct sysinfo si;
  sysinfo(&si);
  uint64_t mem = static_cast<uint64_t>(si.totalram) * si.mem_unit;
  const cpu_topo::Info& topo = cpu_topo::info();

  for (uint8_t* p : {rw, ro}) {
    memcpy(p + 0x000, "commpage 64-bit\0", 16);
    put<uint64_t>(p, 0x010, caps);
    put<uint16_t>(p, 0x01E, 3);                        // _COMM_PAGE_THIS_VERSION
    put<uint32_t>(p, 0x020, static_cast<uint32_t>(caps));
    put<uint8_t>(p, 0x022, static_cast<uint8_t>(ncpu));
    put<uint8_t>(p, 0x024, 14);                        // user page shift 32
    put<uint8_t>(p, 0x025, 14);                        // user page shift 64
    put<uint16_t>(p, 0x026, 64);                       // cache line
    put<uint8_t>(p, 0x02F, cpu_topo::cluster_count(topo));  // _COMM_PAGE_CPU_CLUSTERS
    put<uint8_t>(p, 0x034, static_cast<uint8_t>(ncpu));
    put<uint8_t>(p, 0x035, static_cast<uint8_t>(ncpu));
    put<uint8_t>(p, 0x036, static_cast<uint8_t>(ncpu));
    put<uint8_t>(p, 0x037, 14);                        // kernel page shift
    put<uint64_t>(p, 0x038, mem);
    put<uint32_t>(p, 0x080, 0xda33d83d);               // CPUFAMILY_ARM_BLIZZARD_AVALANCHE (A15)
    put<uint32_t>(p, 0x084, 0);                        // dev firmware: no
    cpu_topo::fill_cpu_to_cluster(topo, p + 0x200, 256);  // _COMM_PAGE_CPU_TO_CLUSTER
  }
  // The A15 timebase is also used by Swift when it converts task deadlines to ticks.
  // Only let the guest read the hardware counter directly when its frequency matches.
  const bool direct = host_rate == kFrequency;
  put<uint64_t>(rw, 0x088, direct ? kFrequency - boot_counter : 0);
  put<uint8_t>(rw, 0x090, direct ? 1 : 0);  // USER_TIMEBASE_SPEC or USER_TIMEBASE_NONE
  put<uint8_t>(rw, 0x091, 0);                          // no continuous hw clock
  put<uint64_t>(rw, 0x098, 0);                         // continuous == absolute (no sleep)
  struct timespec now;
  clock_gettime(CLOCK_REALTIME, &now);
  const uint64_t wall_us = static_cast<uint64_t>(now.tv_sec) * 1000000 + now.tv_nsec / 1000;
  put<uint64_t>(rw, 0x0A0, wall_us - absolute_time() / (kFrequency / 1000000));
  put<uint8_t>(rw, 0x0C8, 0);                          // no approximate time
  mprotect(ro, vm::kPage, PROT_READ);
  update_fast_time(!(log_on(Log::kTrap) || log_on(Log::kEnter) || log_on(Log::kCaller)) &&
                   !probes_configured());
  ILOG(kLoad, "commpage caps %#llx ncpu %d mem %llu timebase %llu/%llu, host counter %llu Hz (CNTFRQ_EL0 %llu)",
       (unsigned long long)caps, ncpu, (unsigned long long)mem,
       (unsigned long long)kTimebaseNumer, (unsigned long long)kTimebaseDenom,
       (unsigned long long)host_rate, (unsigned long long)reported_frequency());
}

}  // namespace idroid::commpage
