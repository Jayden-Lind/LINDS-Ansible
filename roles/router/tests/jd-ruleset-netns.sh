#!/bin/bash
# What files/jd/etc/nftables.conf does to packets, tested in throwaway network
# namespaces: a router with the site's interfaces, a client on the LAN and on
# each VLAN, "the internet" beyond the WAN and a stand-in for the NordVPN
# tunnel. Nothing outside those namespaces is touched and nothing is left
# behind.
#
#   sudo unshare -n bash roles/router/tests/jd-ruleset-netns.sh \
#        roles/router/files/jd/etc/nftables.conf
#
# Needs root (for the namespaces), nft, iproute2 and python3. It exits with
# the number of failed checks. Run it after you edit the ruleset, before the
# router sees it.
#
# The flowtable checks count the packets of each transfer that the forward
# chain saw. That is a handful when the flow was offloaded and thousands when
# it was not.
set -u
RULES=${1:?usage: sudo unshare -n bash $0 path/to/nftables.conf}
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  PASS  $*"; }
bad()  { FAIL=$((FAIL+1)); echo "  FAIL  $*"; }
mkns() { unshare -n sleep 120 >/dev/null 2>&1 & echo $!; }
in_() { local pid=$1; shift; nsenter -t "$pid" -n "$@"; }
. "$(dirname "$0")/balanced-address.sh"

TRUNK=$(mkns); C52=$(mkns); C53=$(mkns); C58=$(mkns); INET=$(mkns); WG=$(mkns)
trap 'kill $TRUNK $C52 $C53 $C58 $INET $WG $BALANCED_PIDS 2>/dev/null; rm -f /tmp/nstest.*.$$' EXIT
sleep 0.3
ip link set lo up
sysctl -qw net.ipv4.ip_forward=1 net.ipv4.conf.all.rp_filter=2 net.ipv4.conf.default.rp_filter=2
# As sysctl.d/91-suricata.conf: the chain suricata needs the packet count. No
# Suricata runs here, so the queue rule accepts (bypass) and each connection
# that crosses a WAN has its first 60 packets on the slow path.
sysctl -qw net.netfilter.nf_conntrack_acct=1

# LAN trunk: lan0 (router) <-> lanc0 (TRUNK, the untagged LAN client 10.0.50.20)
ip link add lan0 type veth peer name lanc0; ip link set lanc0 netns $TRUNK
for v in 52 53 58; do ip link add link lan0 name lan0.$v type vlan id $v; done
ip addr add 10.0.50.1/24 dev lan0; ip addr add 10.0.52.1/24 dev lan0.52
ip addr add 10.0.53.1/24 dev lan0.53; ip addr add 10.0.58.1/24 dev lan0.58
for i in lan0 lan0.52 lan0.53 lan0.58; do ip link set $i up; done
in_ $TRUNK ip link set lo up; in_ $TRUNK ip link set lanc0 up
in_ $TRUNK ip addr add 10.0.50.20/24 dev lanc0; in_ $TRUNK ip route add default via 10.0.50.1
client() { # pid vlan addr gw
  in_ $TRUNK ip link add link lanc0 name v$1 type vlan id $2; in_ $TRUNK ip link set v$1 netns $1
  in_ $1 ip link set lo up; in_ $1 ip link set v$1 up; in_ $1 ip addr add $3 dev v$1; in_ $1 ip route add default via $4
}
client $C52 52 10.0.52.9/24 10.0.52.1
client $C53 53 10.0.53.9/24 10.0.53.1
client $C58 58 10.0.58.2/24 10.0.58.1
# WAN: wan0 (router, 203.0.113.2) <-> INET (gateway 203.0.113.1, "the internet" 198.51.100.10)
ip link add wan0 type veth peer name wanp; ip link set wanp netns $INET
ip addr add 203.0.113.2/24 dev wan0; ip link set wan0 up
in_ $INET ip link set lo up; in_ $INET ip link set wanp up; in_ $INET ip addr add 203.0.113.1/24 dev wanp
in_ $INET ip link add inet0 type dummy; in_ $INET ip link set inet0 up; in_ $INET ip addr add 198.51.100.10/32 dev inet0
in_ $INET ip route add 10.0.0.0/8 via 203.0.113.2
ip route add default via 203.0.113.1 dev wan0 metric 1024
# wg10: a veth to WG, with VLAN 58's policy routing as 30-wg10.network renders it
ip link add wg10 type veth peer name wgp; ip link set wgp netns $WG
ip addr add 10.5.0.2/16 dev wg10; ip link set wg10 up
in_ $WG ip link set lo up; in_ $WG ip link set wgp up; in_ $WG ip addr add 10.5.0.1/16 dev wgp
in_ $WG ip link add far0 type dummy; in_ $WG ip link set far0 up; in_ $WG ip addr add 192.0.2.10/32 dev far0
in_ $WG ip route add 10.0.0.0/8 via 10.5.0.2
ip route add default via 10.5.0.1 dev wg10 table 90
ip rule add from 10.0.58.0/24 iif lan0.58 lookup main suppress_prefixlength 0 pref 1000
ip rule add from 10.0.58.0/24 iif lan0.58 lookup 90 pref 1001

nft -f "$RULES" || { echo "RULESET DID NOT LOAD"; exit 1; }
nft insert rule inet router forward meta l4proto tcp tcp dport 9100 counter comment '"test: forward-chain packets"'
nft insert rule inet router forward meta l4proto tcp tcp sport 9100 counter comment '"test: forward-chain packets"'
fwd_seen() { nft list chain inet router forward | awk '/test: forward-chain packets/ {for(i=1;i<=NF;i++) if($i=="packets") n+=$(i+1)} END{print n+0}'; }

# seen_from client-pid dst port sink-pid -> the source address the sink saw
seen_from() {
  in_ $4 python3 -c "
import socket
s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); s.bind(('0.0.0.0',$3)); s.settimeout(1.5)
try:
    print(s.recvfrom(100)[1][0])
except Exception: print('nothing')" > /tmp/nstest.sink.$$ & local p=$!; sleep 0.3
  in_ $1 python3 -c "
import socket; socket.socket(socket.AF_INET,socket.SOCK_DGRAM).sendto(b'x',('$2',$3))"
  wait $p; cat /tmp/nstest.sink.$$; }
# connects client-pid dst port server-pid -> open or silent
connects() {
  in_ $4 python3 -c "
import socket
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1); s.bind(('0.0.0.0',$3)); s.listen(1); s.settimeout(1.5)
try:
    s.accept()
except Exception: pass" & local p=$!; sleep 0.3
  in_ $1 python3 -c "
import socket; s=socket.socket(); s.settimeout(1)
try:
    s.connect(('$2',$3)); print('open')
except ConnectionRefusedError: print('refused')
except Exception: print('silent')"; wait $p; }
# synfin client-pid src dst sink-pid -> how many crafted SYN+FIN packets the
# sink saw. Conntrack calls these flags invalid.
synfin() {
  in_ $4 nft add table ip t; in_ $4 nft add chain ip t c '{ type filter hook prerouting priority -300; }'
  in_ $4 nft add rule ip t c tcp dport 9999 counter
  in_ $1 python3 -c "
import socket,struct
def csum(b):
    t=sum(struct.unpack('!%dH'%(len(b)//2),b))
    while t>>16: t=(t&0xffff)+(t>>16)
    return ~t&0xffff
src,dst='$2','$3'
h=struct.pack('!HHIIBBHHH',40000,9999,1000,0,5<<4,0x03,64240,0,0)
c=csum(socket.inet_aton(src)+socket.inet_aton(dst)+struct.pack('!BBH',0,6,len(h))+h)
h=h[:16]+struct.pack('!H',c)+h[18:]
s=socket.socket(socket.AF_INET,socket.SOCK_RAW,socket.IPPROTO_TCP)
for _ in range(3): s.sendto(h,(dst,0))"
  sleep 0.2
  in_ $4 nft list chain ip t c | grep -oE 'packets [0-9]+' | awk '{print $2}'
  in_ $4 nft delete table ip t; }

echo "== source NAT"
r=$(seen_from $TRUNK 198.51.100.10 9001 $INET); [ "$r" = 203.0.113.2 ] && ok "LAN -> internet leaves as the WAN address" || bad "LAN -> internet: saw $r"
r=$(seen_from $C52 198.51.100.10 9002 $INET); [ "$r" = 203.0.113.2 ] && ok "VLAN 52 -> internet leaves as the WAN address" || bad "VLAN 52 -> internet: saw $r"
r=$(seen_from $C53 198.51.100.10 9003 $INET); [ "$r" = 203.0.113.2 ] && ok "VLAN 53 -> internet leaves as the WAN address" || bad "VLAN 53 -> internet: saw $r"
r=$(seen_from $C58 192.0.2.10 9004 $WG); [ "$r" = 10.5.0.2 ] && ok "VLAN 58 -> internet leaves by wg10 as its address" || bad "VLAN 58 -> internet: saw $r"
echo "== between the VLANs (no NAT)"
r=$(seen_from $TRUNK 10.0.53.9 9005 $C53); [ "$r" = 10.0.50.20 ] && ok "LAN -> VLAN 53 arrives with its own address" || bad "LAN -> VLAN 53: saw $r"
echo "== VLAN 52 isolation"
r=$(connects $TRUNK 10.0.52.9 9006 $C52); [ "$r" = open ] && ok "LAN -> VLAN 52: opens" || bad "LAN -> VLAN 52: $r"
r=$(connects $C52 10.0.50.20 9007 $TRUNK); [ "$r" = silent ] && ok "VLAN 52 -> LAN: no answer" || bad "VLAN 52 -> LAN: $r"
r=$(in_ $C52 python3 -c "
import socket; s=socket.socket(); s.settimeout(1)
try:
    s.connect(('10.0.52.1',22)); print('open')
except ConnectionRefusedError: print('refused')
except Exception: print('silent')"); [ "$r" = silent ] && ok "VLAN 52 -> router SSH: no answer" || bad "VLAN 52 -> router SSH: $r"
echo "== a private destination with no route"
out=$(in_ $TRUNK ping -c1 -W2 10.99.99.99 2>&1); echo "$out" | grep -q "Net Unreachable" && ok "LAN -> 10.99.99.99: Destination Net Unreachable" || bad "LAN -> 10.99.99.99: $out"
echo "== input: a private source address on the WAN is not the LAN"
# spoofed inet-pid src sink-pid -> how many answers the owner of the address
# saw. The WAN client opens TCP 22 and sends to UDP 53 of the router with the
# source address of a LAN host. The router sends an answer (a TCP reset, an
# ICMP error) to that LAN host only if the input chain let the packet in.
spoofed() {
  in_ $3 nft add table ip t; in_ $3 nft add chain ip t c '{ type filter hook prerouting priority -300; }'
  in_ $3 nft add rule ip t c ip saddr 203.0.113.2 counter
  in_ $1 ip addr add $2/32 dev inet0
  in_ $1 python3 -c "
import socket
s=socket.socket(); s.settimeout(1); s.bind(('$2',0))
try: s.connect(('203.0.113.2',22))
except Exception: pass
u=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); u.bind(('$2',0)); u.sendto(b'x',('203.0.113.2',53))"
  sleep 0.2; in_ $1 ip addr del $2/32 dev inet0
  in_ $3 nft list chain ip t c | grep -oE 'packets [0-9]+' | awk '{print $2}'
  in_ $3 nft delete table ip t; }
n=$(spoofed $INET 10.0.50.20 $TRUNK); [ "${n:-0}" = 0 ] && ok "from the WAN with the address of a LAN host: no answer goes to that host" || bad "from the WAN with a LAN source address: let in, $n answers went to the LAN host"
tcp() { in_ $1 python3 -c "
import socket; s=socket.socket(); s.settimeout(2)
try:
    s.connect(('$2',$3)); print('open')
except ConnectionRefusedError: print('refused')
except Exception: print('silent')"; }
r=$(tcp $TRUNK 10.0.50.1 22); [ "$r" = refused ] && ok "SSH from the LAN: let in" || bad "SSH from the LAN: $r"
r=$(tcp $C53 10.0.53.1 53); [ "$r" = refused ] && ok "DNS from VLAN 53: let in" || bad "DNS from VLAN 53: $r"
echo "== invalid packets"
n=$(synfin $INET 203.0.113.1 10.0.50.20 $TRUNK); [ "${n:-0}" = 0 ] && ok "from the WAN: dropped" || bad "from the WAN: $n reached the LAN"
n=$(synfin $TRUNK 10.0.50.20 198.51.100.10 $INET); [ "${n:-0}" = 0 ] && ok "to the WAN: dropped, no private source leaves" || bad "to the WAN: $n reached the internet"
n=$(synfin $C53 10.0.53.9 10.0.50.20 $TRUNK); [ "${n:-0}" -gt 0 ] && ok "between the LANs: passes (one-way flows are legitimate there)" || bad "between the LANs: dropped"
echo "== bulk transfers through the flowtable"
xfer() { # server-pid server-ip client-pid label
  in_ $1 python3 -c "
import socket,hashlib; s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1); s.bind(('0.0.0.0',9100)); s.listen(1); s.settimeout(8)
c,a=s.accept(); h=hashlib.sha256(); n=0
while True:
    d=c.recv(65536)
    if not d: break
    h.update(d); n+=len(d)
print(n,h.hexdigest())" > /tmp/nstest.srv.$$ & local p=$!; sleep 0.3
  local before sent after; before=$(fwd_seen)
  sent=$(in_ $3 python3 -c "
import socket,hashlib,os; d=os.urandom(1<<20); h=hashlib.sha256(); s=socket.socket(); s.settimeout(8); s.connect(('$2',9100))
for i in range(40): s.sendall(d); h.update(d)
s.close(); print(40<<20,h.hexdigest())"); wait $p
  after=$(fwd_seen)
  if [ "$sent" != "$(cat /tmp/nstest.srv.$$)" ]; then bad "$4: transfer failed"
  elif [ $((after - before)) -lt 200 ]; then ok "$4: 40 MiB intact, the forward chain saw $((after - before)) packets"
  else bad "$4: not offloaded, the forward chain saw $((after - before)) packets"; fi; }
xfer $INET 198.51.100.10 $TRUNK "LAN -> WAN"
xfer $INET 198.51.100.10 $C52 "VLAN 52 -> WAN"
xfer $INET 198.51.100.10 $C53 "VLAN 53 -> WAN"
xfer $TRUNK 10.0.50.20 $C53 "VLAN 53 -> LAN (both on the trunk)"
xfer $C53 10.0.53.9 $TRUNK "LAN -> VLAN 53 (both on the trunk)"
xfer $C52 10.0.52.9 $TRUNK "LAN -> VLAN 52 (both on the trunk)"
xfer $C52 10.0.52.9 $C53 "VLAN 53 -> VLAN 52 (both on the trunk)"
echo "== a load balancer address with two nodes on VLAN 53"
balanced_start $C53 10.0.53.9 10.0.53.1 10.0.53.202 10.0.53.203 172.16.1.12
# k8s-port-forward makes such a table for the ports that a Service publishes.
nft -f - <<'NFT'
table ip test_port_forward {
    chain prerouting {
        type nat hook prerouting priority dstnat - 10; policy accept;
        iifname "wan0" tcp dport 443 dnat to 172.16.1.12:443
    }
}
NFT
n=$(balanced $INET 203.0.113.2 load); [ "$n" = 40 ] && ok "internet -> the address: 40 of 40 downloads arrive" || bad "internet -> the address: only $n of 40 downloads arrive"
n=$(balanced $TRUNK 172.16.1.12 idle); [ "$n" = 40 ] && ok "LAN -> the address: 40 of 40 idle connections stay open" || bad "LAN -> the address: only $n of 40 idle connections stay open"
# --- IPv6. The main LAN gets 2001:db8:50::/64 and the internet is
# 2001:db8:ffff::10 beyond the WAN (2001:db8:fe::/64).
sysctl -qw net.ipv6.conf.all.forwarding=1
ip -6 addr add 2001:db8:50::1/64 dev lan0 nodad; ip -6 addr add 2001:db8:fe::2/64 dev wan0 nodad
in_ $TRUNK ip -6 addr add 2001:db8:50::20/64 dev lanc0 nodad
in_ $TRUNK ip -6 route add default via 2001:db8:50::1
in_ $INET ip -6 addr add 2001:db8:fe::1/64 dev wanp nodad; in_ $INET ip -6 addr add 2001:db8:ffff::10/128 dev inet0 nodad
in_ $INET ip -6 route add 2001:db8:50::/64 via 2001:db8:fe::2
ip -6 route add default via 2001:db8:fe::1 dev wan0
# connects6 client-pid dst port server-pid -> open, refused or silent
connects6() {
  in_ $4 python3 -c "
import socket
s=socket.socket(socket.AF_INET6); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1); s.bind(('::',$3)); s.listen(1); s.settimeout(2.5)
try:
    s.accept()
except Exception: pass" & local p=$!; sleep 0.3
  in_ $1 python3 -c "
import socket; s=socket.socket(socket.AF_INET6); s.settimeout(1.5)
try:
    s.connect(('$2',$3)); print('open')
except ConnectionRefusedError: print('refused')
except Exception: print('silent')"; wait $p; }
# arrives6 client-pid dst port sink-pid -> yes or no (one UDP packet)
arrives6() {
  in_ $4 python3 -c "
import socket
s=socket.socket(socket.AF_INET6,socket.SOCK_DGRAM); s.bind(('::',$3)); s.settimeout(1.5)
try:
    s.recvfrom(100); print('yes')
except Exception: print('no')" > /tmp/nstest.sink6.$$ & local p=$!; sleep 0.3
  in_ $1 python3 -c "
import socket; socket.socket(socket.AF_INET6,socket.SOCK_DGRAM).sendto(b'x',('$2',$3))"
  wait $p; cat /tmp/nstest.sink6.$$; rm -f /tmp/nstest.sink6.$$; }
sleep 1
# jd-torrent-01's interface identifier, on the same LAN client.
in_ $TRUNK ip -6 addr add 2001:db8:50:0:be24:11ff:fe98:9dfc/64 dev lanc0 nodad; sleep 0.5
T6=2001:db8:50:0:be24:11ff:fe98:9dfc
echo "== IPv6: the WAN opens only what the ruleset lists"
r=$(connects6 $TRUNK 2001:db8:ffff::10 9301 $INET); [ "$r" = open ] && ok "LAN -> internet: opens, and the answers come back" || bad "LAN -> internet over IPv6: $r"
r=$(connects6 $INET 2001:db8:50::20 9302 $TRUNK); [ "$r" = silent ] && ok "internet -> a LAN host, TCP: no answer" || bad "internet -> a LAN host, TCP: $r"
r=$(arrives6 $INET 2001:db8:50::20 9303 $TRUNK); [ "$r" = no ] && ok "internet -> a LAN host, UDP: does not arrive" || bad "internet -> a LAN host, UDP: arrived"
r=$(connects6 $INET $T6 6780 $TRUNK); [ "$r" = open ] && ok "internet -> jd-torrent-01 port 6780, TCP: opens" || bad "internet -> jd-torrent-01 6780/tcp: $r"
r=$(arrives6 $INET $T6 6780 $TRUNK); [ "$r" = yes ] && ok "internet -> jd-torrent-01 port 6780, UDP: arrives" || bad "internet -> jd-torrent-01 6780/udp: did not arrive"
r=$(connects6 $INET $T6 8080 $TRUNK); [ "$r" = silent ] && ok "internet -> jd-torrent-01, another port: no answer" || bad "internet -> jd-torrent-01 port 8080: $r"
r=$(connects6 $INET 2001:db8:50::20 6780 $TRUNK); [ "$r" = silent ] && ok "internet -> port 6780 of another host: no answer" || bad "internet -> port 6780 of another host: $r"
in_ $INET ping -6 -c1 -W2 2001:db8:50::20 >/dev/null 2>&1 && ok "internet -> a LAN host, ping: answered" || bad "internet -> a LAN host, ping: no answer"
echo "RESULT: $PASS passed, $FAIL failed"
exit $FAIL
