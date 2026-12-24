import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
KERNEL = ROOT / 'app/src/main/cpp/kernel'


class WifiScanControlTest(unittest.TestCase):
    def test_configuration_and_serial_scan_replies(self):
        """Compile the production policy and reply handler against a host event sink."""
        header = (KERNEL / 'wifi.h').read_text().replace(
            '#include "trap.h"', 'namespace idroid::trap { struct Sys; }')
        source = (KERNEL / 'wifi.cpp').read_text()
        reply = source[source.index('void report_scans('):source.index('\nvoid report_discovery(')]
        def case_block(marker):
            start = source.index(marker)
            end = source.index('{', start)
            depth = 1
            end += 1
            while depth:
                depth += (source[end] == '{') - (source[end] == '}')
                end += 1
            return source[start:end]

        get_stats = case_block('    case 115: {  // RADIO_STATS')
        background = case_block('    case 47: {  // BGSCAN')
        abort = case_block('    case 382: {  // WiFiDeviceAbortScan')
        harness = r'''
#include "wifi.h"
#include <algorithm>
#include <cassert>
#include <mutex>
using namespace idroid::wifi;
#define ILOG(...) ((void)0)
namespace idroid::trap {
  struct Sys { int err; static Sys ok() {return {0};} static Sys fail(int e) {return {e};} };
}
using Sys = idroid::trap::Sys;
namespace d { constexpr int EINVAL_=22, EFAULT_=14; }
struct Req { uint32_t req_len; uint64_t req_data; };
namespace vm { bool range_in_guest(uint64_t p, size_t) {return p != 0;} }
template<class T> T* gp(uint64_t p) {return reinterpret_cast<T*>(p);}
bool give_guest(const Req& req,const void* src,size_t n) {
  if (!req.req_data) return false;
  memcpy(gp<void>(req.req_data),src,n); return true;
}
struct Scan {};
struct State {
  std::mutex lock;
  ScanFlight scan_flight;
  BackgroundScanConfig background_scan;
  uint32_t latest_scan_seq=0, latest_scan_count=0;
  bool has_latest_scans=false;
  ScanEntry latest_scans[kMaxScanResults]{};
  uint32_t cached_scan_seconds=0, cached_scan_microseconds=0;
  uint32_t other_scan_count=0, pno_ssid_scan_count=0, pno_bssid_scan_count=0;
  uint32_t active_scan_count=0, scan_channel_count=0, scan_index=0;
  ScanEntry active_scans[kMaxScanResults]{};
  bool has_active_scans=false, scan_enumerating=false, scan_waiting_host=false;
  bool scan_results_pending=false;
  bool client_connected=true;
  int event_seq=0, cmd_wake_gen=0;
  bool current_pending=true;
  Scan scan;
} state;
State* g_shared=&state;
namespace shm {
  using Hold=std::lock_guard<std::mutex>;
  void futex_wake_all(int*) {}
}
constexpr int kEvtScanDone=10;
void push_80211_event_locked(int) { ++state.event_seq; }
void start_host_scan_locked(bool foreground) {
  state.scan_flight.start(foreground);
  ++state.cmd_wake_gen;
}
uint32_t freq_to_channel(uint32_t f) { return (f-2407)/5; }
Report effective_report_locked() {Report r{}; r.powered=1; return r;}
'''
        handlers = ('Sys get_stats(const Req& req) { switch (115) { ' + get_stats +
                    '} return Sys::fail(99); }\n' +
                    'Sys set_background(const Req& req) { switch (47) { ' + background +
                    '} return Sys::fail(99); }\n' +
                    'Sys abort_scan(const Req& req) { switch (382) { ' + abort +
                    '} return Sys::fail(99); }\n')
        checks = r'''
void word(BackgroundScanConfig& c, size_t p, uint32_t n) { memcpy(c.bytes+p,&n,4); }
int main() {
  BackgroundScanConfig c;
  assert(!c.valid()); word(c,0,1); assert(c.valid() && !c.enabled());
  word(c,4,17); assert(!c.valid()); word(c,4,1);
  word(c,8,1); word(c,12,3); memcpy(c.bytes+16,"net",3);
  ScanEntry e{}; e.ssid_len=3; memcpy(e.ssid,"net",3); e.rssi=-60; e.frequency=2412;
  assert(c.valid() && c.enabled() && c.matches(e,1));
  word(c,8+0x34,static_cast<uint32_t>(-65)); assert(c.matches(e,1));
  e.rssi=-70; assert(!c.matches(e,1)); e.rssi=-60;
  c.bytes[8+0x30]=8; assert(!c.matches(e,1)); c.bytes[8+0x30]=4;
  c.bytes[8+0x31]=1; assert(c.matches(e,1));
  word(c,0xd64,1); word(c,0xd68,1); word(c,0xd6c,6);
  assert(!c.matches(e,1) && c.matches(e,6));
  word(c,0xd64,400); assert(!c.valid()); word(c,0xd64,399); assert(c.valid());
  word(c,0x388,361); assert(!c.valid()); word(c,0x388,360); assert(c.valid());
  word(c,12,33); assert(!c.valid()); word(c,12,32); assert(c.valid());
  c=BackgroundScanConfig{}; word(c,0,1); word(c,0x388,1);
  e.observed_boot_ns=1000000000; e.guest_timestamp_ns=500000000;
  e.bssid[0]=42; c.bytes[0x38c]=42; c.bytes[0x392]=2;
  assert(c.valid() && c.matches(e,1)); e.bssid[0]=43; assert(!c.matches(e,1));
  // A cancelled reply must not complete the request queued behind it, regardless of mySeq.
  state.scan_flight.start(true); state.scan_waiting_host=true;
  state.scan_flight.abort(); state.scan_waiting_host=false;
  state.scan_flight.request_foreground(); state.scan_waiting_host=true;
  state.scan_flight.sequence=91;
  report_scans(90,&e,1);
  assert(state.scan_flight.in_flight && state.scan_flight.pending_foreground);
  report_scans(91,&e,1);
  assert(state.event_seq==0 && state.cmd_wake_gen==1);
  assert(state.scan_flight.in_flight && state.scan_waiting_host);
  report_scans(92,&e,1);
  assert(state.event_seq==1 && !state.scan_waiting_host && state.active_scan_count==1);
  assert(state.latest_scans[0].observed_boot_ns==e.observed_boot_ns);
  assert(state.active_scans[0].guest_timestamp_ns==e.guest_timestamp_ns);
  assert(state.scan_results_pending && state.scan_enumerating && state.other_scan_count==1);
  // Unsolicited/duplicate reports refresh cache without producing SCAN_DONE.
  report_scans(93,&e,1); assert(state.event_seq==1 && state.other_scan_count==1);
  // Background filters do not apply to foreground replies.
  state.background_scan=c;
  state.scan_flight.start(true); report_scans(94,&e,1);
  assert(state.event_seq==2 && state.active_scan_count==1);
  state.scan_flight.start(false); report_scans(95,&e,1);
  assert(state.event_seq==2 && state.active_scan_count==0 && state.has_active_scans);
  assert(!state.scan_results_pending && state.pno_bssid_scan_count==1);
  e.bssid[0]=42; state.scan_channel_count=1;
  state.scan_flight.start(false); report_scans(96,&e,1);
  assert(state.event_seq==3 && state.active_scan_count==1 && state.scan_channel_count==0);
  state.scan_flight.start(false); state.scan_flight.abort();
  report_scans(97,&e,1); assert(state.event_seq==3);
  state.scan_flight.start(true); report_scans(98,nullptr,0);
  assert(state.event_seq==4 && state.active_scan_count==0 && state.has_active_scans);
  assert(state.has_latest_scans && state.latest_scan_count==0);
  assert(state.other_scan_count==3 && state.pno_bssid_scan_count==2);
  assert(state.scan_results_pending && state.scan_enumerating);
  assert(state.cached_scan_seconds>0 && state.cached_scan_microseconds<1000000);
  uint8_t stats[2568]; memset(stats,0xff,sizeof stats);
  assert(get_stats({sizeof stats,reinterpret_cast<uint64_t>(stats)}).err==0);
  uint32_t value=0; memcpy(&value,stats+0x74,4); assert(value==3);
  memcpy(&value,stats+0x360+0x64,4); assert(value==2);
  memcpy(&value,stats+0x4c,4); assert(value==0);
  memcpy(&value,stats+0x50,4); assert(value==0);
  assert(get_stats({2567,reinterpret_cast<uint64_t>(stats)}).err==22);
  assert(get_stats({2568,0}).err==14);
  // SET47 cannot dispatch over a completed but unread foreground result.
  int commands=state.cmd_wake_gen;
  assert(set_background({sizeof c,reinterpret_cast<uint64_t>(&c)}).err==0);
  assert(state.cmd_wake_gen==commands);
  state.scan_enumerating=false;
  assert(set_background({sizeof c,reinterpret_cast<uint64_t>(&c)}).err==0);
  assert(state.cmd_wake_gen==commands);
  // Abort clears the result enumeration and pending successor without an event.
  uint32_t version=1; state.scan_flight.start(true); state.scan_waiting_host=true;
  int events=state.event_seq;
  assert(abort_scan({4,reinterpret_cast<uint64_t>(&version)}).err==0);
  assert(!state.scan_waiting_host && !state.scan_results_pending && !state.scan_enumerating);
  assert(state.has_active_scans && !state.active_scan_count && !state.current_pending);
  report_scans(99,&e,1); assert(state.event_seq==events);
  assert(abort_scan({3,reinterpret_cast<uint64_t>(&version)}).err==22);
  version=0; assert(abort_scan({4,reinterpret_cast<uint64_t>(&version)}).err==22);
  assert(abort_scan({4,0}).err==14);
  // Empty target lists stop BGSCAN even when channel/cache fields are present.
  c=BackgroundScanConfig{}; word(c,0,1); word(c,0xd64,1); word(c,0x2028,1);
  assert(set_background({sizeof c,reinterpret_cast<uint64_t>(&c)}).err==0);
  assert(!state.background_scan.enabled() && state.cmd_wake_gen==commands);
}
'''
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / 'wifi.h').write_text(header)
            (root / 'check.cpp').write_text(harness + '\nnamespace idroid::wifi {\n' + reply + '\n}\n' + handlers + checks)
            subprocess.run(['c++', '-std=c++17', '-I', str(KERNEL), '-pthread', str(root / 'check.cpp'),
                            '-o', str(root / 'check')], check=True)
            subprocess.run([str(root / 'check')], check=True)

    def test_java_scan_failure_replies(self):
        source = (ROOT / 'app/src/main/java/dev/iosruntime/ikernel/AndroidWifiBridge.java').read_text()
        methods = []
        for name in ('handleScan(int seq)', 'sendEmptyScan(int seq)', 'handleScanResults(int seq)'):
            start = source.index('    private void ' + name)
            end = source.index('{', start) + 1
            depth = 1
            while depth:
                depth += (source[end] == '{') - (source[end] == '}')
                end += 1
            methods.append(source[start:end])
        harness = r'''
package dev.iosruntime.ikernel;
import java.io.*;
import java.nio.*;
import java.nio.charset.StandardCharsets;
import java.util.*;
class Check {
 static final int SCAN_MAGIC=0x54574449, SCAN_ENTRY_SIZE=580, MAX_SCAN_RESULTS=64;
 int scanSeq; byte[] latestScan;
 Object routeLock=new Object(); Link link=new Link();
 static class Link {
  OutputStream currentOut;
  boolean send(byte[] bytes) throws IOException {
   if(currentOut==null)return false;
   currentOut.write(bytes); currentOut.flush(); return true;
  }
 }
 Manager wifi=new Manager();
 static class Log { static void w(String t,String s) {} static void w(String t,String s,Throwable e) {}
  static void i(String t,String s) {} }
 static class Manager {
  int fault; List<ScanResult> rows=new ArrayList<>();
  boolean startScan(){return true;}
  List<ScanResult> getScanResults(){if(fault==1)throw new RuntimeException(); return rows;}
  WifiInfo getConnectionInfo(){if(fault==2)throw new RuntimeException(); return null;}
 }
 static class SystemClock { static long elapsedRealtimeNanos(){return 9000000000L;} }
 static class WifiInfo { String getBSSID(){return "";} }
 static class ScanResult {
  String SSID="real", BSSID="00:00:00:00:00:00"; int level=-60, frequency=2412;
  long timestamp=7000000; boolean fail;
  Object getInformationElements(){if(fail)throw new RuntimeException();return null;}
 }
 static class WifiScanIes {
  int length=0,count=0; boolean rsn=false; byte[] bytes=new byte[512];
  static WifiScanIes encode(Object o){return new WifiScanIes();}
 }
 static byte[] parseBssid(String s){return new byte[6];}
 static int classifyScanSecurity(ScanResult s){return 0;}
 static void check(boolean b){if(!b)throw new AssertionError();}
 int invoke() throws Exception {
  ByteArrayOutputStream out=new ByteArrayOutputStream(); link.currentOut=out;
  handleScan(50000); byte[] raw=out.toByteArray();
  ByteBuffer b=ByteBuffer.wrap(raw).order(ByteOrder.LITTLE_ENDIAN);
  check(b.getInt()==SCAN_MAGIC); check(b.getInt()==50000);
  int count=b.getInt();
  check(raw.length==12+count*SCAN_ENTRY_SIZE);
  if(count>0){check(b.getLong(12+564)==7000000L);check(b.getLong(12+572)==9000000000L);}
  return count;
 }
 public static void main(String[] args) throws Exception {
  Check c=new Check(); c.wifi.rows.add(new ScanResult()); check(c.invoke()==1);
  c.wifi.fault=1; check(c.invoke()==0);
  c.wifi.fault=2; check(c.invoke()==0);
  c.wifi.fault=0; c.wifi.rows.get(0).fail=true; check(c.invoke()==0);
  c.wifi=null; check(c.invoke()==0);
  c.link.currentOut=new OutputStream(){public void write(int b)throws IOException{throw new IOException();}};
  boolean failed=false; try{c.handleScan(123);}catch(IOException e){failed=true;} check(failed);
  c.link.currentOut=null; c.handleScan(124);
  check(c.latestScan.length==12 && ByteBuffer.wrap(c.latestScan).order(ByteOrder.LITTLE_ENDIAN).getInt(4)==124);
 }
'''
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / 'Check.java').write_text(harness + '\n'.join(methods) + '\n}')
            protocol = root / 'HostLinkProtocol.java'
            subprocess.run([sys.executable, str(ROOT / 'scripts/generate-protocol.py'),
                            '--schema', str(ROOT / 'scripts/hostlink-protocol.json'),
                            '--schema', str(ROOT / 'scripts/hostlink-wifi.json'),
                            '--java', str(protocol)], check=True)
            subprocess.run(['javac', '-d', tmp, str(protocol),
                            str(ROOT / 'app/src/main/java/dev/iosruntime/ikernel/WifiCodec.java'),
                            str(root / 'Check.java')], check=True)
            subprocess.run(['java', '-cp', tmp, 'dev.iosruntime.ikernel.Check'], check=True)


if __name__ == '__main__':
    unittest.main()
