# SPDX-License-Identifier: GPL-3.0-or-later
import subprocess
import tempfile
import unittest
from pathlib import Path

KERNEL = Path(__file__).resolve().parents[2] / 'app/src/main/cpp/kernel'


class NetworkSnapshotTest(unittest.TestCase):
    def test_link_and_primary_paths(self):
        source = (KERNEL / 'bsd_net.cpp').read_text()
        start = source.index('NetworkSnapshot network_snapshot()')
        snapshot = source[start:source.index('\nnamespace {', start)]
        start = source.index('uint32_t map_interface(')
        mapping = source[start:source.index('// A connected datagram', start)]
        harness = r'''
#include "network_route.h"
#include "wifi.h"
#include <arpa/inet.h>
#include <cassert>
namespace idroid::wifi {
NetworkReport sample{};
void network_snapshot(NetworkReport* out) { *out = sample; }
}
namespace idroid::trap {
NetworkRoute network_route() { return {inet_addr("10.1.0.4")}; }
uint32_t en0_host_ifindex() { return 17; }
''' + snapshot + mapping + r'''
}
int main() {
    using namespace idroid::trap;
    auto& link = idroid::wifi::sample.link;
    auto& path = idroid::wifi::sample.primary;
    assert(network_snapshot().primary().addr == inet_addr("10.1.0.4"));
    link.powered = link.associated = 1;
    link.ipv4_addr = inet_addr("192.168.3.20");
    link.ipv4_mask = inet_addr("255.255.255.0");
    link.ipv4_gw = inet_addr("192.168.3.1");
    link.reserved[0] = (17 << 8) | 2;
    assert(link.on_link(inet_addr("192.168.3.1")));
    assert(!link.on_link(inet_addr("192.168.4.1")));
    auto view = network_snapshot();
    assert(view.en0_flags() == 0x8863);
    assert(view.en0.addr == link.ipv4_addr && view.en0.gateway == link.ipv4_gw && !view.primary().routed());
    path = {inet_addr("10.1.0.4"), inet_addr("255.255.255.255"), 0, (4 << 8) | 13};
    view = network_snapshot();
    assert(view.primary().addr == path.addr && view.default_index() == 5);
    assert(view.en0.functional_type() == 3 && view.other.functional_type() == 5);
    assert(!strcmp(view.other_name(), "pdp_ip0"));
    assert(guest_ifindex_to_host(4) == 17 && guest_ifindex_to_host(5) == 4);
    for (unsigned i : {1u, 4u, 5u, 17u}) assert(host_ifindex_to_guest(guest_ifindex_to_host(i)) == i);
    path.flags = (12 << 8) | 133;
    assert(!strcmp(network_snapshot().other_name(), "utun0"));
    link.associated = 0;
    assert(!network_snapshot().en0.addr && network_snapshot().primary().addr == path.addr);
    assert(!link.on_link(link.ipv4_gw));
    assert(network_snapshot().en0_flags() == 0x8823);
    link.powered = 0;
    assert(network_snapshot().en0_flags() == 0x8822);
    link.powered = 1;
    link.associated = 1;
    link.reserved[0] |= 4;
    path = {link.ipv4_addr, link.ipv4_mask, link.ipv4_gw, (17 << 8) | 7};
    view = network_snapshot();
    assert(view.default_index() == 4 && view.primary().gateway == link.ipv4_gw && !view.other.addr);
}
'''
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / 'wifi.h').write_text((KERNEL / 'wifi.h').read_text().replace(
                '#include "trap.h"', 'namespace idroid::trap { struct Sys; }'))
            (root / 'check.cpp').write_text(harness)
            subprocess.run(['c++', '-std=c++20', '-I', str(KERNEL), str(root / 'check.cpp'),
                            '-o', str(root / 'check')], check=True)
            subprocess.run([str(root / 'check')], check=True)
