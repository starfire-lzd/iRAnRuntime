# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
KERNEL = ROOT / 'app/src/main/cpp/kernel'


class HostLinkWifiCodecTest(unittest.TestCase):
    def test_stream_framing_generated_codecs_and_device_updates(self):
        header = (KERNEL / 'wifi.h').read_text().replace(
            '#include "trap.h"', 'namespace idroid::trap { struct Sys; }')
        source = (KERNEL / 'hostlink/wifi.cpp').read_text()
        codec = source[source.index('bool valid_wifi_report('):source.index('struct WifiCmdWatchCtx')]
        harness = r'''
#include "wifi.h"
#include <algorithm>
#include <cassert>
#include <cstring>
#include <vector>
namespace wifi = idroid::wifi;
namespace idroid::wifi {
Report received{};
DefaultRoute route{};
P2pInfo p2p{};
std::vector<ScanEntry> scans;
std::vector<DiscoveryEntry> discovery;
uint32_t scan_sequence, discovery_sequence, join_sequence, join_status;
int reports, p2p_reports;
void report(const Report& value, DefaultRoute primary) { received=value; route=primary; ++reports; }
void report_p2p(const P2pInfo& value) { p2p=value; ++p2p_reports; }
void report_scans(uint32_t seq, const ScanEntry* entries, size_t count) {
    scan_sequence=seq; scans.clear(); if(count) scans.assign(entries,entries+count);
}
void report_discovery(uint32_t seq, const DiscoveryEntry* entries, size_t count) {
    discovery_sequence=seq; discovery.clear(); if(count) discovery.assign(entries,entries+count);
}
void join_result(uint32_t seq, uint32_t status) { join_sequence=seq; join_status=status; }
}
'''
        checks = r'''
void feed(const std::vector<uint8_t>& bytes, size_t chunk) {
    WifiFrameReader reader;
    size_t position=0;
    while(position<bytes.size()) {
        size_t amount=std::min({chunk,reader.remaining(),bytes.size()-position});
        memcpy(reader.destination(),bytes.data()+position,amount);
        position+=amount;
        auto status=reader.advance(amount);
        assert(status!=WifiFrameReader::kInvalid);
        if(status==WifiFrameReader::kFrame) {
            assert(apply_wifi_frame(reader.frame(),12000000000ULL,5000000000ULL));
            reader.reset();
        }
    }
}
int main() {
    uint8_t ssid[32]{'t','e','s','t'}, bssid[6]{1,2,3,4,5,6}, zeros[512]{};
    HL_WifiNetwork network{};
    network.magic=HL_WIFI_NETWORK_MAGIC; network.powered=1; network.associated=1;
    network.rssi=-52; network.frequency=5180; network.linkSpeed=866;
    network.ipv4=0x0102a8c0; network.mask=0x00ffffff; network.gateway=0x0100a8c0;
    network.ssidLength=4; network.ssid=ssid; network.bssid=bssid; network.security=3;
    network.interfaceFlags=0x700; network.p2pFlags=5;
    network.defaultIpv4=0x0100000a; network.defaultMask=0x000000ff;
    network.defaultGateway=0x0200000a; network.defaultFlags=9;
    std::vector<uint8_t> bytes(HL_WIFI_NETWORK_MIN_BYTES);
    assert(hl_write_WifiNetwork(bytes.data(),bytes.size(),&network)==bytes.size());
    for(size_t chunk: {1u,3u,4096u}) {
        feed(bytes,chunk);
        assert(wifi::received.rssi==-52 && wifi::received.link_speed==866);
        assert(wifi::received.ipv4_addr==0x0102a8c0 && wifi::route.addr==0x0100000a);
        assert(wifi::received.ssid_len==4 && !memcmp(wifi::received.ssid,ssid,32));
        assert(wifi::received.reserved[0]==0x700 && wifi::route.flags==9);
    }
    std::vector<uint8_t> invalid=bytes;
    hl_put_uint(invalid.data()+4,2,4);
    int before=wifi::reports; feed(invalid,1); assert(wifi::reports==before);
    std::vector<uint8_t> legacy(bytes.begin(),bytes.begin()+HL_WIFI_REPORT_MIN_BYTES);
    hl_put_uint(legacy.data(),HL_WIFI_REPORT_MAGIC,4);
    feed(legacy,1); assert(wifi::route.addr==0 && wifi::received.rssi==-52);

    HL_WifiJoinResult joined{HL_WIFI_JOIN_RESULT_MAGIC,71,1};
    std::vector<uint8_t> joined_bytes(HL_WIFI_JOIN_RESULT_MIN_BYTES);
    assert(hl_write_WifiJoinResult(joined_bytes.data(),joined_bytes.size(),&joined));
    bytes.insert(bytes.end(),joined_bytes.begin(),joined_bytes.end());
    feed(bytes,7); assert(wifi::join_sequence==71 && wifi::join_status==1);

    HL_WifiTimedScanHeader timed{HL_WIFI_TIMED_SCAN_MAGIC,91,2};
    HL_WifiScanEntry row{};
    row.rssi=-63; row.frequency=2437; row.capability=0x1234; row.security=3;
    row.ssidLength=4; row.ssid=ssid; row.bssid=bssid; row.ieLength=3; row.ies=zeros;
    row.observedMicros=10000000; row.sampledBootNanos=11000000000ULL;
    std::vector<uint8_t> batch(HL_WIFI_TIMED_SCAN_HEADER_MIN_BYTES+2*HL_WIFI_SCAN_ENTRY_MIN_BYTES);
    size_t offset=hl_write_WifiTimedScanHeader(batch.data(),batch.size(),&timed);
    offset+=hl_write_WifiScanEntry(batch.data()+offset,batch.size()-offset,&row);
    row.ssidLength=33;
    assert(hl_write_WifiScanEntry(batch.data()+offset,batch.size()-offset,&row));
    feed(batch,13);
    assert(wifi::scan_sequence==91 && wifi::scans.size()==1);
    assert(wifi::scans[0].rssi==-63 && wifi::scans[0].capability==0x1234);
    assert(wifi::scans[0].observed_boot_ns==10000000000ULL);
    assert(wifi::scans[0].guest_timestamp_ns==3000000000ULL);
    HL_WifiScanHeader old_header{HL_WIFI_SCAN_MAGIC,92,1};
    std::vector<uint8_t> old_batch(HL_WIFI_SCAN_HEADER_MIN_BYTES+HL_WIFI_LEGACY_SCAN_ENTRY_MIN_BYTES);
    offset=hl_write_WifiScanHeader(old_batch.data(),old_batch.size(),&old_header);
    memcpy(old_batch.data()+offset,batch.data()+HL_WIFI_TIMED_SCAN_HEADER_MIN_BYTES,HL_WIFI_LEGACY_SCAN_ENTRY_MIN_BYTES);
    feed(old_batch,3);
    assert(wifi::scan_sequence==92 && wifi::scans.size()==1 && !wifi::scans[0].guest_timestamp_ns);
    timed.count=0; timed.sequence=93; batch.resize(HL_WIFI_TIMED_SCAN_HEADER_MIN_BYTES);
    assert(hl_write_WifiTimedScanHeader(batch.data(),batch.size(),&timed));
    feed(batch,1); assert(wifi::scan_sequence==93 && wifi::scans.empty());
    WifiFrameReader reader;
    timed.count=wifi::kMaxScanResults+1;
    hl_write_WifiTimedScanHeader(batch.data(),batch.size(),&timed);
    memcpy(reader.destination(),batch.data(),4); assert(reader.advance(4)==WifiFrameReader::kMore);
    memcpy(reader.destination(),batch.data()+4,8); assert(reader.advance(8)==WifiFrameReader::kInvalid);
    reader.reset(); memset(reader.destination(),0,4); assert(reader.advance(4)==WifiFrameReader::kInvalid);

    wifi::Command command{};
    command.magic=HL_WIFI_COMMAND_MAGIC; command.seq=123; command.op=wifi::kCmdJoin;
    command.arg=7; command.ssid_len=4; command.security=3; command.passphrase_len=8;
    memcpy(command.ssid,ssid,32); memcpy(command.bssid,bssid,6);
    memcpy(command.passphrase,"password",8);
    uint8_t encoded[HL_WIFI_COMMAND_MIN_BYTES];
    assert(encode_wifi_command(command,encoded,sizeof encoded));
    assert(sizeof command==sizeof encoded && !memcmp(encoded,&command,sizeof encoded));
    assert(!encode_wifi_command(command,encoded,sizeof encoded-1));

    uint8_t ifname[16]{'p','2','p','0'};
    HL_WifiP2p direct{};
    direct.magic=HL_WIFI_P2P_MAGIC; direct.flags=7; direct.ssidLength=4;
    direct.ssid=ssid; direct.passphrase=zeros; direct.ownerMac=bssid; direct.clientMac=bssid;
    direct.frequency=5180; direct.peerCount=2; direct.interfaceName=ifname;
    std::vector<uint8_t> p2p(HL_WIFI_P2P_MIN_BYTES);
    assert(hl_write_WifiP2p(p2p.data(),p2p.size(),&direct));
    feed(p2p,1); assert(wifi::p2p_reports==1 && wifi::p2p.peer_count==2 && !strcmp(wifi::p2p.ifname,"p2p0"));
    uint8_t host[128]{'p','e','e','r'}, name[64]{'m','a','p'}, type[48]{'_','a','p'};
    HL_WifiDiscoveryHeader found{HL_WIFI_DISCOVERY_MAGIC,101,1};
    HL_WifiDiscoveryEntry service{host,name,type,0x0100000a,1234,0};
    std::vector<uint8_t> discovery(HL_WIFI_DISCOVERY_HEADER_MIN_BYTES+HL_WIFI_DISCOVERY_ENTRY_MIN_BYTES);
    offset=hl_write_WifiDiscoveryHeader(discovery.data(),discovery.size(),&found);
    assert(hl_write_WifiDiscoveryEntry(discovery.data()+offset,discovery.size()-offset,&service));
    feed(discovery,5);
    assert(wifi::discovery_sequence==101 && wifi::discovery.size()==1 && wifi::discovery[0].port==1234);
    return 0;
}
'''
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            (work / 'wifi.h').write_text(header)
            (work / 'check.cpp').write_text(harness + codec + checks)
            subprocess.run(['cc', '-std=c11', '-c', str(KERNEL / 'hostlink/protocol.c'),
                            '-o', str(work / 'protocol.o')], check=True)
            result = subprocess.run(['c++', '-std=c++17', '-Wall', '-Wextra', '-Werror',
                                     '-I', str(KERNEL), str(work / 'check.cpp'), str(work / 'protocol.o'), '-o', str(work / 'check')],
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            result = subprocess.run([str(work / 'check')], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == '__main__':
    unittest.main()
