import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
KERNEL = ROOT / 'app/src/main/cpp/kernel'


class WifiScanTimeTest(unittest.TestCase):
    def test_time_wire_cache_and_guest_layout(self):
        header = (KERNEL / 'wifi.h').read_text().replace(
            '#include "trap.h"', 'namespace idroid::trap { struct Sys; }')
        source = (KERNEL / 'wifi.cpp').read_text()
        fill = source[source.index('Sys fill_scan_entry('):source.index('\nSys fill_scan_result_from_report(')]
        current = source[source.index('Sys fill_scan_result_from_report('):source.index('\nSys fill_wlan_scan(')]
        harness = r'''
#include "wifi.h"
#include <algorithm>
#include <cassert>
#include <ctime>
#include <vector>
#include <mutex>
using namespace idroid::wifi;
struct Sys { int err; static Sys ok(){return {0};} static Sys fail(int e){return {e};} };
namespace d { constexpr int EINVAL_=22, EFAULT_=14; }
namespace vm { bool range_in_guest(uint64_t p,size_t){return p != 0;} }
template<class T> T* gp(uint64_t p){return reinterpret_cast<T*>(p);}
struct A80211Req { uint64_t req_data; uint32_t req_len; uint32_t req_type=103; };
struct A80211Channel { uint32_t words[3]; };
A80211Channel make_channel(uint32_t){return {};}
size_t copy_raw_ies(const ScanEntry&,uint8_t* dst,size_t cap){memset(dst,0x55,cap);return cap;}
uint64_t boot_now = 12000000000ULL;
int fake_clock_gettime(int, timespec* t){t->tv_sec=boot_now/1000000000;t->tv_nsec=boot_now%1000000000;return 0;}
struct State {
  std::mutex lock; bool has_latest_scans=true; uint32_t latest_scan_count=1;
  ScanEntry latest_scans[kMaxScanResults]{};
} state;
State* g_shared=&state;
namespace shm { using Hold=std::lock_guard<std::mutex>; }
#define ILOG(...) ((void)0)
#define CLOCK_BOOTTIME 7
#define clock_gettime fake_clock_gettime
'''
        checks = r'''
template<class T> T at(const std::vector<uint8_t>& b,size_t n){T v;memcpy(&v,b.data()+n,sizeof v);return v;}
int main(){
  ScanEntry e{};
  // Android has booted for 12 s; guest clock is 5 s. Observation was at 10 s.
  set_scan_time(e,10000000,11000000000ULL,boot_now,5000000000ULL);
  assert(e.observed_boot_ns==10000000000ULL && e.guest_timestamp_ns==3000000000ULL);
  assert(scan_age_ms(e,boot_now)==2000);
  ScanEntry cached=e; boot_now+=4000000000ULL;
  assert(scan_age_ms(cached,boot_now)==6000 && cached.guest_timestamp_ns==3000000000ULL);
  ScanEntry old{}; set_scan_time(old,1000000,12000000000ULL,12000000000ULL,5000000000ULL);
  assert(old.guest_timestamp_ns==0 && scan_age_ms(old,12000000000ULL)==11000);
  for(uint64_t us: {0ULL,13000000ULL,UINT64_MAX}) {
    ScanEntry invalid{};set_scan_time(invalid,us,12000000000ULL,12000000000ULL,5000000000ULL);
    assert(invalid.observed_boot_ns==0 && scan_age_ms(invalid,boot_now)==UINT32_MAX);
  }
  ScanEntry invalid{}; set_scan_time(invalid,1000000,13000000000ULL,12000000000ULL,5000000000ULL);
  assert(!invalid.observed_boot_ns);
  assert(scan_age_ms(e,UINT64_MAX)==UINT32_MAX);
  assert(scan_age_ms(e,1)==UINT32_MAX);
  // Back-to-back legacy and timed rows use their own wire stride, without native padding.
  std::vector<uint8_t> wire(kTimedScanEntrySize*2,0);
  uint64_t observed=10000000, sampled=11000000000ULL;
  memcpy(wire.data()+564,&observed,8);memcpy(wire.data()+572,&sampled,8);
  auto timed=decode_scan_entry(wire.data(),true,12000000000ULL,5000000000ULL);
  assert(timed.guest_timestamp_ns==3000000000ULL);
  auto legacy=decode_scan_entry(wire.data(),false,12000000000ULL,5000000000ULL);
  assert(!legacy.observed_boot_ns && !legacy.guest_timestamp_ns);
  wire[kTimedScanEntrySize]=42;
  assert(decode_scan_entry(wire.data()+kTimedScanEntrySize,true,boot_now,1).rssi==42);
  wire.assign(kLegacyScanEntrySize*2,0);wire[kLegacyScanEntrySize]=43;
  assert(decode_scan_entry(wire.data()+kLegacyScanEntrySize,false,boot_now,1).rssi==43);
  state.latest_scans[0]=cached; state.latest_scans[0].bssid[0]=42;
  Report report{};report.bssid[0]=42;
  std::vector<uint8_t> current(2280);
  assert(fill_scan_result_from_report({reinterpret_cast<uint64_t>(current.data()),2280},report).err==0);
  assert(at<uint32_t>(current,0x84)==6000 && at<uint64_t>(current,0x8d0)==3000000000ULL);
  boot_now+=1000000000ULL;
  assert(fill_scan_result_from_report({reinterpret_cast<uint64_t>(current.data()),2280},report).err==0);
  assert(at<uint32_t>(current,0x84)==7000 && at<uint64_t>(current,0x8d0)==3000000000ULL);
  boot_now-=1000000000ULL;
  // Every supported short size preserves the caller's tail; partial timestamp fields stay zero.
  for(uint32_t size: {0x8fu,0x90u,0x8d0u,0x8d4u,0x8d7u,0x8d8u,2280u}){
    std::vector<uint8_t> b(size+16,0xa5);memset(b.data(),0,size);
    auto r=fill_scan_entry({reinterpret_cast<uint64_t>(b.data()),size},cached);
    assert(r.err==(size<0x90 ? 22:0));
    for(size_t i=size;i<b.size();++i)assert(b[i]==0xa5);
    if(size>=0x90)assert(at<uint32_t>(b,0x84)==6000);
    if(size>=0x8d8)assert(at<uint64_t>(b,0x8d0)==3000000000ULL);
    else if(size>=0x8d0)for(size_t i=0x8d0;i<size;++i)assert(b[i]==0);
  }
}
'''
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / 'wifi.h').write_text(header)
            (root / 'check.cpp').write_text(harness + fill + current + checks)
            subprocess.run(['c++', '-std=c++17', '-I', str(KERNEL), str(root / 'check.cpp'), '-o', str(root / 'check')], check=True)
            subprocess.run([str(root / 'check')], check=True)


if __name__ == '__main__':
    unittest.main()
