import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
KERNEL = ROOT / 'app/src/main/cpp/kernel'


class WifiAssociateTest(unittest.TestCase):
    def test_inline_and_staged_join(self):
        header = (KERNEL / 'wifi.h').read_text().replace(
            '#include "trap.h"', 'namespace idroid::trap { struct Sys; }')
        source = (KERNEL / 'wifi.cpp').read_text()
        enqueue = source[source.index('uint32_t enqueue_join_locked()'):source.index('\nbool copy_guest_string(')]
        copy_string = source[source.index('bool copy_guest_string('):source.index('\nvoid push_shared_event_locked(')]
        set1_start = source.index('    case 1: {  // SSID: stage')
        set1 = source[set1_start:source.index('    case 2:', set1_start)]
        start = source.index('    case 20: {  // ASSOCIATE:')
        handler = source[start:source.index('      ILOG(kWifi, "wifi.associate', start)]
        unknown_start = source.index('    default:', source.index('    case 50:  // COUNTRY_CODE', start))
        unknown = source[unknown_start:source.index('\n  }\n}', unknown_start)]
        harness = r'''
#include "wifi.h"
#include <cassert>
#include <mutex>
using namespace idroid::wifi;
struct Sys { int err; static Sys ok(){return {0};} static Sys fail(int e){return {e};} };
namespace d { constexpr int EINVAL_=22, EFAULT_=14, ENXIO_=6, EOPNOTSUPP_=102; }
struct Req { uint64_t req_data; uint32_t req_len; int req_type=999, req_val=0; };
using A80211Req=Req;
bool valid_range=true;
namespace vm { bool range_in_guest(uint64_t,size_t){return valid_range;} }
template<class T> T* gp(uint64_t p){return reinterpret_cast<T*>(p);}
constexpr size_t kCmdRingSize=16;
uint64_t scan_clock_ms(){return 100;}
struct State {
  uint8_t profile_ssid[32]{}, profile_len=0;
  AssociationWait association_wait;
  std::mutex lock;
  uint8_t pending_ssid[32]{}, pending_ssid_len=0, pending_passphrase[64]{};
  uint8_t pending_passphrase_len=0, pending_bssid[6]{}, pending_security=0;
  Report report{}; bool has_report=false;
  bool client_connected=true, has_latest_scans=true;
  uint32_t latest_scan_count=1;
  ScanEntry latest_scans[kMaxScanResults]{};
  std::atomic<uint32_t> cmd_seq{0}, cmd_wake_gen{0};
  Command cmds[kCmdRingSize]{};
} state;
State* g_shared=&state;
namespace shm { using Hold=std::lock_guard<std::mutex>; }
uint32_t logged_lower=0, logged_upper=0, logged_format=0;
bool logged_has_key=false;
int auth_logs=0, reused=0;
void complete_association_locked(){++reused;}
template<class... Args> void record_log(const char*, Args...) {}
void record_log(const char* format, uint32_t lower, uint32_t upper, uint32_t key_format, bool has_key) {
  assert(!strcmp(format,"wifi.auth lower=%u upper=%u format=%u has_key=%d"));
  logged_lower=lower;logged_upper=upper;logged_format=key_format;logged_has_key=has_key;
  ++auth_logs;
}
#define ILOG(category, ...) record_log(__VA_ARGS__)
'''
        checks = r'''
void put(uint8_t* b,size_t off,uint32_t v){memcpy(b+off,&v,4);}
int main(){
 uint8_t request[0x290]{};put(request,0,1);put(request,0x10,3);memcpy(request+0x14,"new",3);
 put(request,8,1);put(request,0xc,64);put(request,0x40,12);put(request,0x44,10);
 memset(request+0x4c,'x',12);
 Req req{reinterpret_cast<uint64_t>(request),sizeof request};
 // A stale staged network must not supply any parameters to the inline network.
 memcpy(state.pending_ssid,"old",3);state.pending_ssid_len=3;
 state.pending_security=kSecWpa2Psk;state.pending_passphrase_len=8;
 memset(state.pending_passphrase,1,64);memset(state.pending_bssid,1,6);
 assert(associate(req).err==0 && state.cmd_seq==1);
 auto& cmd=state.cmds[1%kCmdRingSize];
 assert(cmd.op==kCmdJoin && cmd.ssid_len==3 && !memcmp(cmd.ssid,"new",3));
 assert(cmd.security==kSecWpa3Sae && cmd.passphrase_len==12);
 assert(!memcmp(cmd.passphrase,request+0x4c,12));
 for(auto b:cmd.bssid)assert(!b);
 auto& pending=state.association_wait;
 assert(pending.active && pending.request==cmd.seq);
 assert(!pending.acknowledge(cmd.seq+1,2) && pending.active);
 assert(pending.acknowledge(cmd.seq,2) && pending.result==2 && !pending.active);
 assert(!pending.acknowledge(cmd.seq,1));
 // Scan frequency hints follow this SSID and optional BSSID, with ambiguity unset.
 state.latest_scan_count=1;
 auto& scan=state.latest_scans[0];scan.ssid_len=3;memcpy(scan.ssid,"new",3);scan.frequency=5180;
 assert(enqueue_join_locked()!=0);
 assert(state.cmds[state.cmd_seq%kCmdRingSize].arg==5180);
 state.latest_scan_count=2;state.latest_scans[1]=scan;state.latest_scans[1].frequency=5955;
 assert(enqueue_join_locked()!=0);
 assert(state.cmds[state.cmd_seq%kCmdRingSize].arg==0);
 scan.bssid[0]=2;state.pending_bssid[0]=2;
 assert(enqueue_join_locked()!=0);
 assert(state.cmds[state.cmd_seq%kCmdRingSize].arg==5180);
 state.pending_bssid[0]=0;state.latest_scan_count=0;state.cmd_seq=1;
 // The current request replaces same-SSID parameters; empty SET20 preserves SET1 flow.
 state.pending_security=kSecWpa2Psk;state.pending_passphrase_len=8;state.pending_bssid[0]=2;
 assert(associate(req).err==0 && state.cmd_seq==2);
 assert(state.cmds[2%kCmdRingSize].passphrase_len==12 && state.cmds[2%kCmdRingSize].bssid[0]==0);
 assert(associate({0,0}).err==0 && state.cmd_seq==3);
 // Malformed requests cannot dispatch the already staged network or mutate it.
 for(uint32_t n:{0u,33u}) {put(request,0x10,n);assert(associate(req).err==22);}
 put(request,0x10,3);put(request,0,2);assert(associate(req).err==22);put(request,0,1);
 assert(associate({req.req_data,0x16}).err==22);
 assert(associate({req.req_data,0x13}).err==22);
 assert(associate({0,20}).err==22);
 valid_range=false;assert(associate(req).err==14);valid_range=true;
 assert(state.cmd_seq==3 && state.pending_ssid_len==3 && state.pending_passphrase_len==12);
 // Unsupported auth/key formats and absent or truncated parameters never dispatch.
 put(request,0xc,4);int logs_before=auth_logs;assert(associate(req).err==102);
 assert(auth_logs==logs_before+1 && logged_lower==1 && logged_upper==4 && logged_format==10 && logged_has_key);
 put(request,0xc,64);
 // Only a live host association with the exact negotiated authentication can be reused.
 put(request,0xc,8);put(request,0x44,6);put(request,0x40,32);
 state.has_report=true;auto& host=state.report;
 host.powered=host.associated=1;host.frequency=2412;host.ipv4_addr=1;host.bssid[0]=7;
 host.ssid_len=3;memcpy(host.ssid,"new",3);host.security=kSecWpa2Psk;
 uint32_t reuse_seq=state.cmd_seq;
 assert(associate(req).err==0 && reused==1 && state.cmd_seq==reuse_seq);
 request[0x34]=7;assert(associate(req).err==0 && reused==2);
 request[0x34]=8;assert(associate(req).err==0 && state.association_wait.active && reused==2);request[0x34]=0;
 host.security=kSecWpa3Sae;assert(associate(req).err==0 && state.association_wait.active && reused==2);
 host.security=kSecWpa2Psk;host.ssid[0]='z';assert(associate(req).err==0 && state.association_wait.active && reused==2);
 host.ssid[0]='n';host.associated=0;assert(associate(req).err==0 && state.association_wait.active && reused==2);
 host.associated=1;host.ipv4_addr=0;assert(associate(req).err==0 && state.association_wait.active && reused==2);
 assert(state.cmd_seq==reuse_seq);state.has_report=false;
 auto& wait=state.association_wait;
 assert(wait.update(host,true,101)==0);
 host.ipv4_addr=1;
 assert(wait.update(host,true,102)==1 && wait.update(host,true,103)==0);
 wait.start(host.ssid,3,host.bssid,host.security,104);
 wait.request=42;
 assert(!wait.update(host,true,105));
 assert(wait.acknowledge(42,1) && wait.active);
 host.ipv4_addr=0;assert(!wait.update(host,true,106));
 host.ipv4_addr=1;assert(wait.update(host,true,107)==1 && wait.result==1);
 // Binary PSKs wait for host association without dispatching a text join.
 put(request,0xc,8);put(request,0x44,6);put(request,0x40,32);
 memset(request+0x4c,0x80,32);uint32_t before_raw=state.cmd_seq;
 assert(associate(req).err==0 && state.cmd_seq==before_raw);
 assert(wait.update(host,false,101)==0);
 assert(wait.update(host,false,wait.deadline_ms)==2 && !wait.active);
 assert(state.pending_security==kSecWpa3Sae && state.pending_passphrase_len==12);
 put(request,0xc,64);put(request,0x40,12);memset(request+0x4c,'x',12);
 put(request,0x44,0);assert(associate(req).err==102);put(request,0x44,10);
 for(uint32_t n:{0u,64u}){put(request,0x40,n);assert(associate(req).err==22);}
 put(request,0x40,12);assert(associate({req.req_data,0x4c+11}).err==22);
 request[0x4c]=0;assert(associate(req).err==22);request[0x4c]='x';
 put(request,8,2);assert(associate(req).err==102);put(request,8,1);
 assert(state.cmd_seq==3 && state.pending_passphrase_len==12);
 state.client_connected=false;assert(associate(req).err==6 && state.cmd_seq==3);
 state.client_connected=true;
 uint8_t staged_name[]={'s','e','t','1'};
 assert(set_ssid({reinterpret_cast<uint64_t>(staged_name),4}).err==0);
 assert(associate({0,0}).err==0 && state.cmd_seq==4);
 assert(state.cmds[4%kCmdRingSize].ssid_len==4 && !memcmp(state.cmds[4%kCmdRingSize].ssid,"set1",4));
 assert(state.cmds[4%kCmdRingSize].passphrase_len==0);
 // An unknown string ioctl cannot stage authentication material.
 assert(unknown_set({req.req_data+0x4c,12}).err==0);
 assert(state.pending_passphrase_len==0 && state.pending_security==kSecUnknown);
 // Explicit WPA2 stays WPA2 even if scan metadata suggests SAE.
 put(request,0xc,8);assert(associate(req).err==0 && state.cmd_seq==5);
 assert(state.cmds[5%kCmdRingSize].security==kSecWpa2Psk);
 put(request,0x40,1);assert(associate(req).err==22);
 put(request,0xc,64);assert(associate(req).err==0 && state.cmd_seq==6);
 assert(state.cmds[6%kCmdRingSize].passphrase_len==1);
 // Explicit open request cannot inherit the previous request parameters.
 put(request,0xc,0);assert(associate(req).err==22);put(request,0x40,0);
 assert(associate(req).err==0 && state.cmd_seq==7);
 assert(state.cmds[7%kCmdRingSize].security==kSecOpen && !state.cmds[7%kCmdRingSize].passphrase_len);
 assert(logged_lower==1 && logged_upper==0 && logged_format==10 && !logged_has_key);
 for(auto b:state.cmds[7%kCmdRingSize].passphrase)assert(!b);
 // Byte-counted SSIDs retain embedded NUL bytes and support the full 32-byte limit.
 put(request,0x10,32);memset(request+0x14,'a',32);request[0x15]=0;
 assert(associate(req).err==0 && state.cmd_seq==8);
 assert(state.cmds[8%kCmdRingSize].ssid_len==32 && state.cmds[8%kCmdRingSize].ssid[1]==0);
 put(request,0x10,3);memcpy(request+0x14,"new",3);request[0x34]=7;
 put(request,0xc,8);put(request,0x44,6);put(request,0x40,32);
 state.profile_len=3;memcpy(state.profile_ssid,"alt",3);
 assert(associate(req).err==0 && state.cmd_seq==8 && state.association_wait.active);
 memcpy(state.profile_ssid,"new",3);
 assert(associate(req).err==0 && state.cmd_seq==9 && state.association_wait.request==9);
 auto& binary=state.cmds[9%kCmdRingSize];
 assert(binary.bssid[0]==7 && !binary.passphrase_len && binary.security==kSecWpa2Psk);
 for(auto b:binary.passphrase) assert(!b);
 put(request,0xc,4);put(request,0x40,0);
 state.has_report=true;host.security=kSecEap;
 assert(associate(req).err==0 && reused==3 && state.cmd_seq==9);
}
'''
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / 'wifi.h').write_text(header)
            body = harness + copy_string + '\nSys set_ssid(const Req& req){switch(1){\n' + set1 + '}return Sys::fail(99); }\n'
            body += enqueue + '\nSys associate(const Req& req){switch(20){\n' + handler
            body += 'return Sys::ok();\n}}return Sys::fail(99);}\n' + '\nSys unknown_set(const Req& req){switch(999){' + unknown + '}return Sys::fail(99); }\n' + checks
            (root / 'check.cpp').write_text(body)
            subprocess.run(['c++', '-std=c++17', '-I', str(KERNEL), '-pthread', str(root / 'check.cpp'), '-o', str(root / 'check')], check=True)
            subprocess.run([str(root / 'check')], check=True)


if __name__ == '__main__':
    unittest.main()
