# SPDX-License-Identifier: GPL-3.0-or-later
import selectors
import socket
import sys

host, peer = sys.argv[1:]
message = b'androidruntime-en0\0'
with selectors.DefaultSelector() as selector, socket.socket() as tcp, \
        socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as udp, socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as group:
    group.bind(("", 45939))
    group.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP,
                     socket.inet_aton("239.255.42.19") + socket.inet_aton(host))
    group.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_IF, socket.inet_aton(host))
    group.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_TTL, 255)
    selector.register(group, selectors.EVENT_READ)
    tcp.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    for server in (tcp, udp):
        server.bind((host, 45938))
        selector.register(server, selectors.EVENT_READ)
    tcp.listen()
    first = True
    while events := selector.select(120):
        for key, _ in events:
            if key.fileobj is group:
                data, addr = group.recvfrom(64)
                if addr[0] == peer and data == message:
                    if first:
                        udp.sendto(b"unicast", (peer, 45941))
                        first = False
                        print("NetworkProbe mac_multicast=1", flush=True)
                    group.sendto(b"multicast", ("239.255.42.20", 45941))
                    group.sendto(message, ("239.255.42.20", 45940))
            elif key.fileobj is udp:
                data, addr = udp.recvfrom(64)
                if addr[0] == peer and data == message:
                    udp.sendto(data, addr)
            else:
                conn, addr = tcp.accept()
                with conn:
                    conn.settimeout(3)
                    try:
                        if addr[0] == peer and conn.recv(len(message), socket.MSG_WAITALL) == message:
                            conn.sendall(message)
                    except OSError:
                        continue
