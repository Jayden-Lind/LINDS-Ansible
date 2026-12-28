# shellcheck shell=bash
# A load balancer address of the cluster, for jd-ruleset-netns.sh and
# linds-ruleset-netns.sh. They source this file and use its functions. It
# needs their functions mkns, in_ and client.
#
# Two nodes have the address, and the route to it has a next hop for each of
# them, as BGP gives it. Each connection belongs to one node. If the router
# sends a packet of the connection to the other node, that node resets it.

BALANCED_PIDS=""   # the processes of balanced_start, for the trap of the caller

# Each server answers one letter. "L" (load): send 2 MB, as a web page does.
# "I" (idle): wait, then speak first, as a websocket does.
BALANCED_SERVER='
import socket,sys,threading,time
def serve(c):
    try:
        c.settimeout(10)
        if c.recv(1) == b"L":
            c.sendall(b"x"*2000000); c.recv(1)
        else:
            c.sendall(b"hello"); c.recv(1); time.sleep(4.5)
            c.sendall(b"ping"); c.recv(4); c.sendall(b"done")
    except OSError: pass
    c.close()
l=socket.create_server((sys.argv[1],443),backlog=100)
while True: threading.Thread(target=serve,args=(l.accept()[0],),daemon=True).start()'
BALANCED_CLIENT='
import socket,sys,threading
good=[]
def get(s,n):
    while n:
        d=s.recv(min(n,65536))
        if not d: raise OSError
        n-=len(d)
def one():
    try:
        s=socket.create_connection((sys.argv[1],443),5); s.settimeout(8)
        if sys.argv[2] == "load":
            s.sendall(b"L"); get(s,2000000); s.sendall(b"k")
        else:
            s.sendall(b"I"); get(s,5); s.sendall(b"k"); get(s,4); s.sendall(b"pong"); get(s,4)
        good.append(1)
    except OSError: pass
t=[threading.Thread(target=one) for _ in range(40)]
for x in t: x.start()
for x in t: x.join()
print(len(good))'

# balanced_start vlan-pid address gateway node1 node2 balanced-address: put
# two nodes on the VLAN of the namespace vlan-pid. Its own address moves to
# the bridge that joins them.
balanced_start() {
  local vlan=$1 addr=$2 gw=$3 vip=$6 node pid
  in_ "$vlan" ip link add name sw0 type bridge
  in_ "$vlan" ip link set sw0 up
  in_ "$vlan" ip addr flush dev "v$vlan"
  in_ "$vlan" ip link set "v$vlan" master sw0
  in_ "$vlan" ip addr add "$addr/24" dev sw0
  in_ "$vlan" ip route add default via "$gw"
  for node in "$4" "$5"; do
    pid=$(mkns); sleep 0.2
    in_ "$vlan" ip link add "n$pid" type veth peer name eth0 netns "$pid"
    in_ "$vlan" ip link set "n$pid" master sw0 up
    in_ "$pid" ip link set lo up
    in_ "$pid" ip link set eth0 up gso_max_segs 1
    in_ "$pid" ip addr add "$node/24" dev eth0
    in_ "$pid" ip addr add "$vip/32" dev lo
    in_ "$pid" ip route add default via "$gw"
    in_ "$pid" python3 -c "$BALANCED_SERVER" "$vip" & BALANCED_PIDS="$BALANCED_PIDS $! $pid"
  done
  # As sysctl.d has it on the routers: the ports choose the next hop. The
  # short timeout lets an idle connection leave the flowtable in the test.
  sysctl -qw net.ipv4.fib_multipath_hash_policy=1 net.netfilter.nf_flowtable_tcp_timeout=2
  ip route add "$vip/32" nexthop via "$4" nexthop via "$5"
  sleep 1
}
# balanced client-pid address load|idle -> how many of 40 connections worked
balanced() { in_ "$1" python3 -c "$BALANCED_CLIENT" "$2" "$3"; }
