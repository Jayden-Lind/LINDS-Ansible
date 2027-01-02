# router role

Builds the Debian 13 routers from plain config files: **jd-router-01**, which
replaced jd-vyos-01 on 2026-09-06, and **linds-router-01**, which replaced
linds-vyos-01 on 2026-11-06 ([its own section](#linds-router-01) has what it
is and where it is not like JD's). The VMs come from LINDS-Terraform
(`proxmox/vms-jd-router.tf`, `proxmox/vms-linds-router.tf`, from the Debian
genericcloud image); this role turns one into the router.

Most of this file was written about jd-router-01 and still reads that way.
Where it names an interface, an address or a VLAN without saying whose, it is
JD's; where LINDS differs, the LINDS section says so.

## Layout — where things live

| What | Where |
|---|---|
| A daemon config that is one site's, as the file it is on the box | `files/<site>/etc/…`: `files/jd/etc/`, `files/linds/etc/` (below that, the path on the box: `files/jd/etc/nftables.conf` → `/etc/nftables.conf`) |
| What every router gets unchanged | `files/etc/…`: sysctl, kernel modules, chrony, lldpd, FRR's `daemons`, Suricata, rsyslog, apt and unattended-upgrades, journald, the unit files |
| The failover daemon, the WireGuard endpoint re-resolver, miniupnpd's table script, the Kubernetes port-forward daemon | `files/usr/local/sbin/`, unit files in `files/etc/systemd/system/` |
| The few rendered files (they carry vault secrets) | `templates/`: WireGuard `.netdev` (peer endpoint + key), `swanctl/conf.d/secrets.conf` (EAP users), `ddclient.conf` (Cloudflare token), `wg-reresolve/*.conf` |
| Certificates / keys | rendered from the vault by `tasks/ipsec.yml` (VyOS's bare-base64 PKI blobs, wrapped as PEM by `filter_plugins/router_filters.py`) |
| Secrets | `inventory/router.yml` (ansible-vault values, inherited from the VyOS routers) |
| What a site is: its name, which optional parts it has, its tunnels, what the validator expects | `inventory/group_vars/jd_router.yml`, `inventory/group_vars/linds_router.yml` |
| Task flow | `tasks/main.yml` → one task file per area, in dependency order |
| Failover and port-forward daemon tests | `tests/` — `python3 -m unittest discover -s roles/router/tests` |
| What the LINDS ruleset does to packets, in throwaway network namespaces | `tests/linds-ruleset-netns.sh` — `sudo unshare -n bash roles/router/tests/linds-ruleset-netns.sh roles/router/files/linds/etc/nftables.conf` |
| What the JD ruleset does to packets, in throwaway network namespaces | `tests/jd-ruleset-netns.sh` — `sudo unshare -n bash roles/router/tests/jd-ruleset-netns.sh roles/router/files/linds/etc/nftables.conf` |

To change something, **edit the file under `files/<site>/etc/` (or
`files/etc/` if every router should get it) and run the playbook for that
router**. Hand edits on the box are fine for experiments; `--check --diff`
shows exactly what the role would put back.

## One role, two sites

`router_site` (`jd`, `linds`; set in the site's group_vars) names the
directory under `files/` that holds the site's own files. A task names such a
file as `files/<router_site>/…` and nothing else: there is no falling back to
another site's copy, so a site that lacks a file fails at that task, and the
play refuses to start for a host without `router_site`. A router given
another site's DHCP ranges would be worse than a failed run.

The split is by one question: would the file be the same on the other
router? If so it is under `files/etc/` and changing it changes both. The
per-site ones are the networkd files, `nftables.conf`, `frr.conf`, the two
kea files, `unbound.conf`, `swanctl.conf` and `strongswan.d/router.conf`,
the sshd drop-in, `miniupnpd.conf`, `avahi-daemon.conf`,
`nic-tuning.service`, `resolv.conf`, and at JD `wan-failover.json`.

What only some sites have is switched in group_vars:

| Variable | Default | JD | LINDS | What it is |
|---|---|---|---|---|
| `router_upnp` | on | on | on | miniupnpd: UPnP IGD + NAT-PMP/PCP for the main LAN |
| `router_mdns` | on | on | on | avahi as an mDNS reflector between VLANs |
| `router_suricata` | on | on | on | Suricata on the LAN trunk, EVE to Loki |
| `router_failover` | off | off | off | `wan-failover`: needs a second WAN. Without it the default route is the one in the WAN's DHCP lease. On at JD until 2026-10-24 (see "The backup WAN") |
| `router_road_warrior` | off | on | off | IKEv2 remote access: its server certificate, the EAP users, `ipsec10` |
| `router_k8s_port_forward` | off | on | off | `k8s-port-forward`: WAN port forwards for the Kubernetes Services that ask for them (see "Port forwards") |

A part that is off is not installed. Turning one off on a router that has
it does not uninstall it, with one exception: the remote-access certificate,
its key and the EAP users are removed, because the credential directories
are pruned to what the site should hold.

**A changed comment is a changed file.** The deploy restarts the daemon of the
file, deletes and makes again the interface of a changed `.netdev`, and
reboots the box for a changed `.link`. To change only a comment, first write
the same text to the file on the router by hand. The deploy then finds no
difference. For Kea, also write the copy that the role validates,
`/etc/kea/.<file>.candidate`.

**The WireGuard `.netdev` files and keys are written by `wireguard.yml`**,
not `network.yml`, so `--tags wireguard` is the tag for a tunnel change.
They were moved behind `firewall.yml` because a tunnel starts handshaking
the moment its netdev exists: on a router still being built that would be
out of the management NIC, through the router it is about to replace, with
that router's key.

## Running it

Name the router. Without `--limit` the play does both, one after the other
(`serial: 1`), and stops if the first fails.

```sh
ansible-playbook playbooks/router.yml --limit jd-router-01 --check --diff   # what would change
ansible-playbook playbooks/router.yml --limit jd-router-01                  # apply
ansible-playbook playbooks/router.yml --limit jd-router-01 --tags firewall  # one area (plus the validators)
ansible-playbook playbooks/router.yml --limit jd-router-01 -e router_apt_upgrade=true   # upgrade run
```

A normal run **upgrades nothing and cannot reboot the box**: it installs
missing packages and pushes config. `apt full-upgrade`, a newer backports
kernel and the reboot that follows it happen only in an upgrade run
(`router_apt_upgrade`, off by default). Every task file has a tag of its own
name (`packages`, `system`, `network`, `tuning`, `firewall`, `upnp`, `mdns`,
`logging`, `dns`, `dhcp`, `services`, `ipsec`, `wireguard`, `routing`,
`failover`, `suricata`, `port_forward`); `validate` is tagged `always`.

A run ends in `tasks/validate.yml`: every daemon's own config checker
(`nft -c`, `vtysh -C`, `kea-dhcp4 -t`, `suricata -T`, `sshd -t`,
`swanctl --list-conns`, `unbound-control status`), an interface check against
`router_expected_interfaces`, and `systemctl --failed` must be empty. A green
run is a box that would route the moment its links come up.

## What each piece is

The daemons are the same on both routers; the config paths below are relative
to `files/jd/` or `files/linds/` unless the file is a shared one (see the
layout above), and the notes are JD's.

| Area | Daemon | Config | Notes |
|---|---|---|---|
| Interfaces, VLANs, WAN DHCP/PD, RA, WireGuard, XFRM | systemd-networkd | `etc/systemd/network/` | `.link` names NICs by MAC (`mgmt0`/`lan0`/`wan0`); the WAN keeps its lease through renews (`KeepConfiguration=dhcp`); PD `/56` → `lan0` (sla 0) and `lan0.52` (sla 1) |
| Firewall + NAT | nftables | `etc/nftables.conf` | One `inet` table, rule comments carry the VyOS rule numbers; the `output` chain has the build-time mgmt guard |
| Port forwards to Kubernetes | `k8s-port-forward` (a script) | `etc/k8s-port-forward/ca.crt`, `templates/k8s-port-forward.json.j2` | Owns `table ip k8s_port_forward`; see "Port forwards" |
| Static + BGP | FRR (`bgpd`, `staticd`), from deb.frrouting.org | `etc/frr/frr.conf` | Same dialect as VyOS's `protocols`; `systemctl reload frr` diffs |
| Dual-WAN failover | `wan-failover` | `etc/wan-failover.json` | Per-WAN default in tables 1001/1002 for the health check (90/100 are the WireGuard tunnels'); hysteresis; carrier check; SNAT conntrack flush on switch |
| IPsec | strongSwan (swanctl) | `etc/swanctl/swanctl.conf` | `LINDS` site-to-site over `ipsec0`, `LINDS_MOBILE` and `LINDS_MOBILE_PQ` road-warrior over `ipsec10`; `encap = yes` is a line here, not a template patch |
| DHCP | Kea, from ISC's repository (services `isc-kea-dhcp4-server`, `isc-kea-dhcp-ddns-server`) | `etc/kea/` | DDNS into AD DNS: the A record of each lease, and its PTR record (see "Reverse DNS for leases") |
| DNS forwarder | Unbound (Debian's) | `etc/unbound/unbound.conf`, `etc/default/unbound` | Upstream Quad9 over DNS over TLS; expired answers served at once and refreshed behind the client: see below |
| NTP / LLDP / DDNS | chrony, lldpd (from its author's OBS repository), ddclient | `etc/chrony/`, `etc/default/` | The routers have no SNMP agent. Prometheus reads the exporters. |
| mDNS reflector | avahi-daemon | `etc/avahi/avahi-daemon.conf` | Repeats mDNS between `lan0`, `lan0.52`, `lan0.53` and `lan0.58` so devices on one can be found from the others; publishes nothing itself |
| Blocking | The same Suricata, in the path of the traffic on NFQUEUE 0 (`router_ips`) | `etc/suricata/drop.conf`, `etc/systemd/system/suricata.service.d/inline.conf`, the chains `suricata` and `suricata_dns` in `files/<site>/etc/nftables.conf` | The start of each connection that crosses a WAN; fails open; `router unblock`; see "Suricata blocks" |
| IDS | Suricata 8 + suricata-update, from trixie-backports | `etc/suricata/` | One worker thread on `lan0`; WAN traffic and DNS only (BPF filter); TLS flows bypassed after the handshake; EVE → rsyslog imfile → Alloy → Loki; weekly rule refresh reloads in place |
| Troubleshooting and metrics | `router` (a script), node-exporter, frr-exporter, smokeping-prober | `usr/local/sbin/router`, `etc/default/prometheus-*`, `etc/prometheus/smokeping_prober.yml` | See "Troubleshooting" below; the exporters listen on the cluster network only |
| Kernel | linux-image-cloud-amd64 from trixie-backports (7.x, `router_kernel_backports`), sysctl, modules, grub | `etc/sysctl.d/`, `etc/modules-load.d/`, `etc/modprobe.d/`, `etc/default/grub.d/` | `ignore_routes_with_linkdown` keeps a link-down build reachable; `ip_nonlocal_bind` lets daemons bind `.1` addresses before the LAN link is up |

## Port forwards

The router forwards a WAN port only to a Kubernetes Service that asks for
it. `nftables.conf` has no forward of its own.

How a forward is made:

1. A LoadBalancer Service has the annotation `public.linds.com.au/ports`,
   for example `"2456-2457/udp"` (LINDS-Kubernetes
   `docs/publish-a-service.md`).
2. `k8s-port-forward` lists the LoadBalancer Services every 20 seconds. It
   uses a token that can only read Services (`k8s_port_forward_token` in
   `inventory/router.yml`).
3. It writes each port into the map `forwards` of `table ip
   k8s_port_forward`, in one transaction. The chain of that table does the
   DNAT, before `table inet router` and miniupnpd (priority `dstnat - 10`).
4. In the forward chain, the rule "the WAN opens only forwarded ports" drops
   every other new IPv4 connection from the WAN.

The daemon refuses a request, and `router forwards` shows the reason, when:

* the Service's address is not in `router_k8s_port_forward_backend_cidrs`
  (`172.16.1.0/24` at JD);
* the Service does not have that port and protocol;
* the WAN port is in `router_k8s_port_forward_reserved_ports` (500/udp and
  4500/udp: IKE and NAT-T for the IPsec tunnels);
* an older Service has the same WAN port and protocol.

To see the forwards:

* `router forwards`: each forward with its count of new connections, each
  refused request, the static rules and the UPnP mappings.
* `router logs forwards`: the log of the daemon.
* Alerts (LINDS-Kubernetes `monitoring/core/router-metrics.yaml`):
  `RouterPortForwardAPIDown`, `RouterPortForwardRefused`,
  `RouterPortForwardStale`.

If the Kubernetes API does not answer, the forwards stay as they are. At
start, the daemon loads the last list from
`/var/lib/k8s-port-forward/state.json`. Thus the forwards come back after a
reboot, also when the cluster is down.

**CAUTION:** `nft flush ruleset` and `systemctl restart nftables` (its stop
step is a flush) remove every table: also `table ip k8s_port_forward` and
`table inet miniupnpd`. `k8s-port-forward` loads its table again in 20
seconds. miniupnpd does not: run `systemctl restart miniupnpd`, or every
UPnP and PCP mapping fails. To load a changed ruleset, use `systemctl
reload nftables`. It replaces `table inet router` only.

To forward a port to a host outside Kubernetes, add a DNAT rule to the chain
`prerouting_nat` in `files/jd/etc/nftables.conf`. The chain has an example.

To rotate the token:

1. Delete the Secret `kube-system/router-port-forward-token`. Argo CD makes it
   again, with a new token.
2. Encrypt the new token:
   `kubectl -n kube-system get secret router-port-forward-token -o jsonpath='{.data.token}' | base64 -d | ansible-vault encrypt_string --stdin-name k8s_port_forward_token`
3. Replace `k8s_port_forward_token` in `inventory/router.yml` with the
   output.
4. Run `ansible-playbook playbooks/router.yml --limit jd-router-01 --tags port_forward`.

**IPv6:** there is no NAT, so a forward is an accept rule, not a DNAT. The
forward chain of each site has three kinds of rule for new IPv6 connections
from the WAN:

* ping to a LAN host is let through (20 a second);
* each open port has one accept rule. JD has one: port 6780 of jd-torrent-01
  (BitTorrent). LINDS has none;
* the last rule drops all other new connections and counts them.

Connections that a LAN host starts are not changed. Their answers are
established, and ICMPv6 errors about them are related.

To open a port to a host, add an accept rule above the drop rule. Use the
JD rule as the pattern. The rule names the host by the last 64 bits of its
address, because the first 64 bits are the ISP's prefix and can change. The
host must make those bits from its MAC address (EUI-64) or have a fixed
token. A host with privacy addresses gets a new address each day and no
rule can name it. Then run the test script (below) and load the ruleset.

UPnP and PCP do not open IPv6 ports (miniupnpd runs with
`ipv6_disable=yes`). Its accept rules are in `table inet miniupnpd`, and a
drop in `table inet router` wins over an accept in a different table. IPv4
mappings work as before.

To see what the drop rule counts: `nft list chain inet router forward`.
The cluster has no IPv6, so none of the above applies to it.

To test a changed ruleset before a router loads it:

```sh
sudo unshare -n bash roles/router/tests/jd-ruleset-netns.sh roles/router/files/jd/etc/nftables.conf
sudo unshare -n bash roles/router/tests/linds-ruleset-netns.sh roles/router/files/linds/etc/nftables.conf
```

## DNS blocklists

Unbound on the two routers does not resolve names that are on a blocklist:
advertising, trackers, malware and phishing. It answers "no such name"
(NXDOMAIN) at once, so a page does not wait for a blocked name. This covers
each device that asks the router: the LANs, the cluster's DNS and the domain
controllers. It does not cover a device that uses a different resolver.

| List | What | Records (2026-11-28) |
|---|---|---|
| `hagezi-tif-medium` (log name `threats`) | HaGeZi Threat Intelligence Feeds, medium: malware, phishing, scams | 851,000 |
| `hagezi-normal` (`ads`) | HaGeZi Multi Normal: advertising, trackers, telemetry | 364,000 |
| `oisd-big` (`oisd`) | OISD Big: advertising and trackers that the list above does not have, some malware and phishing | 443,000 |

A name has two records in a list (the name and its subdomains). For a name
that is on more than one list, the first list of the table answers and gives
the log name (the sequence of the zones in `blocklist.conf`).

These lists replaced the first set on 2026-11-28. The first set had the
IPFire DBL malware and phishing lists. They refused names that the sites
use (a tracker that the Plex app waits for, links in mail, a file-sharing
site) and all names of some hosting platforms. A comparison with three
independent feeds of known bad names showed that the HaGeZi threat list
refuses more of them.

Where things are:

* `/etc/unbound/blocklists`: the lists and where they come from.
* `/etc/unbound/blocklist.conf`: one response policy zone (RPZ) for each
  list. The site's `unbound.conf` includes it.
* `/var/lib/unbound/rpz/`: the zone files. `dns-blocklist-update.timer`
  fetches the lists each day at about 04:40. A download that fails or is too
  small changes nothing.
* `/var/lib/unbound/rpz/src/`: each list as it was downloaded. The zone file
  of a list is the download without the records that an earlier list in the
  table has. Unbound asks the zones in the order of `blocklist.conf`, and
  the first zone that has a name answers, so those records could never
  answer. About a quarter of all records are such duplicates. The first
  list is loaded whole, and a refused question still has the log name of
  the same list as before.
* Unbound uses about 650 MB of memory with these lists (40 MB without). It
  reads them when it starts: a restart of Unbound is about 15 seconds
  without DNS. The daily update loads a changed list without a restart.

**The torrent hosts are exempt:** jd-torrent-01 and VLAN 51 at JD, VLAN 36
at LINDS. Unbound refuses nothing for them and does not log their questions.
The site's `unbound.conf` does this with tags: each client network has the
tag `filter`, the torrent hosts have `nofilter`, and each zone in
`blocklist.conf` is for `filter` only. To exempt one more host, add an
`access-control-tag` line with `nofilter` for its address.

To see what it blocks: Grafana, dashboard "DNS blocking"; on the router,
`router blocked` and the line `Blocklist` of `router`. Each refused question
is a line in the journal (`rpz: applied [ads] ...`), which goes to Loki.
Metrics: `router_dns_blocked_total`, `router_dns_blocklist_names`,
`router_dns_blocklist_changed_timestamp_seconds`.

To unblock a name: `router unblock NAME` (see "How to unblock" below). It
works at once for DNS.

**If an app stops working:** find its device on the dashboard and look at
the names that it was refused when the fault occurred. An app can wait for a
tracker before it does its work. Example, 2026-11-27: the Plex app on an
Apple TV stopped playback after some seconds, because `kochava.com` and
`analytics.plex.tv` were refused. `router unblock` of the two names on each
router was the repair, and the two names are in `router_unblocked` now.

To add a list: add a line to `blocklists` and an `rpz:` clause to
`blocklist.conf`. The file must be in RPZ format. Before that, find what the
list refuses of the names that the sites use (the Suricata dashboard has the
DNS lookups of a day): a list that is too strict breaks sign-in pages and
links in mail. Memory: about 600 bytes for each record. A name that
an earlier list has costs nothing: `dns-blocklist-update` removes it from
the zone. Put the list whose log name you want first.

To remove a list: remove its line and its `rpz:` clause. The next
`dns-blocklist-update` removes the zone file.

**CAUTION:** The zone name of an `rpz:` clause must be the `$ORIGIN` of the
list's file if the file has one (the IPFire DBL lists do; the lists in use
have none). With a different name Unbound loads the file and matches
nothing.

## Suricata blocks

On a router with `router_ips: true` (jd-router-01), Suricata is in the path
of the traffic and can drop a packet. There is one Suricata: it logs DNS,
TLS, QUIC and HTTP, it reports, and it blocks. On the other router it reads
a copy of the traffic and cannot block. `suricata.yaml` is the same file on
the two; `suricata.service.d/inline.conf` makes the difference
(`tasks/ips.yml`).

**What it sees:** the first 60 packets of each connection that crosses
`wan0`, the backup WAN or `wg10`, in the two directions, and DNS between the
LAN and the router. The firewall decides this (`files/jd/etc/nftables.conf`,
the chains `suricata` and `suricata_dns`). 60 packets are enough for all that
Suricata reads: the addresses, a DNS question, the server name of a TLS or
QUIC session, an HTTP request and the start of its answer. The rest of the
connection goes by the flowtable. Suricata does not see traffic between two
LANs or to LINDS.

**What it never sees:** jd-torrent-01 and VLAN 51 (the set `suricata_exempt`
and the two IPv6 rules of the chain `suricata`). These hosts are not logged
and not blocked. To add a host, add it to the set.

**What it blocks:** the rule groups in `etc/suricata/drop.conf`
(suricata-update makes them drop rules at each refresh) and the list of
malware and phishing names (`/etc/suricata/blocklist.rules`). All other
rules only report.

| Group | What |
|---|---|
| `ET DROP`, `ET CINS`, `ET COMPROMISED` | Lists of hostile addresses. All traffic from such an address is dropped: its connections to a published port, and its answers to a LAN device. |
| `Threat list (malware, phishing)` | The list of names that Unbound refuses too (`hagezi-tif-medium`, "DNS blocklists"). A TLS, QUIC or HTTP connection that names one is dropped, and a DNS question for one to a resolver outside the network. This covers a device that does not ask the router for its names. A DNS question to the router is Unbound's to refuse. |
| `PTS STALKERWARE` | The servers of phone-spying apps. |
| `ET MALWARE`, `ET MOBILE_MALWARE`, `ET EXPLOIT_KIT`, `ET PHISHING`, `ET COINMINER` | Signatures of known malware traffic. |

**CAUTION:** Do not add a rule group without a look at what it matches (the
Suricata dashboard, 30 days). A blocked name or address shows to the user
as a page that does not load.

### How to see what it blocks

| Question | Where |
|---|---|
| What did it block? | Grafana, Suricata dashboard, "Blocked by the router". On the router: `router blocked` |
| Did it block this device, name or address? | `router blocked TEXT` |
| Is it on? | `router ips`, and the line `IPS` of `router` |
| Where is the log? | Loki: `{job="suricata", event_type="alert"} \| alert_action="blocked"` |
| Which metrics show it? | `router_ips_enabled`, `router_ips_attached`, `router_ips_blocked_total` |

### How to unblock

The dashboard and `router blocked` show what was blocked: a name or an
address. On the router:

```sh
router unblock gofile.io          # the name and its subdomains
router unblock 203.0.113.7        # an address
router unblock                    # the list
router reblock gofile.io          # block it again
```

One list is for the DNS blocklists and for Suricata. For DNS the change
works at once. On a router where Suricata blocks, the command takes about
half a minute, because Suricata loads its rules again. After that, the name
or address is not blocked by a list or a rule. It is still logged.

The list is `/etc/router/unblock.list`. It is state of the router, like
the DHCP leases: `router unblock` keeps it, and the role only makes it on a
new router (with `router_unblocked`). Two files are made from it:
`/var/lib/unbound/rpz/allow.rpz` (Unbound: the name passes) and
`/etc/suricata/unblock.rules` (Suricata: pass rules, which win over drop
rules).

### If a device cannot connect

1. Look at "Blocked by the router" on the dashboard, or run
   `router blocked ADDRESS-OF-THE-DEVICE`.
2. If the block is there, run `router unblock THING`.
3. If no block is there, run `router ips off 10`. This stops Suricata for 10
   minutes: nothing is blocked and nothing is logged. It starts again by
   itself. If the connection works now, Suricata is the cause: look at
   `router logs ids` and at the `drop` events in the log.

### How to test it

1. From a device on the LAN, ask the router for a name that is on a list.
   On 2026-11-27 `control.kochava.com` (an advertising tracker) was on the
   malware list: `dig @10.0.50.1 control.kochava.com` gets NXDOMAIN (the DNS
   blocklist), and `curl --resolve control.kochava.com:443:1.1.1.1
   https://control.kochava.com/` gets no connection (Suricata).
2. Run `router blocked`. The two blocks must show, with the device and the
   name.
3. `tests/jd-suricata-inline-netns.sh` tests all of it with a real Suricata
   in network namespaces: blocks by address and by name, the exempt host,
   `router unblock`, and a Suricata that stops. Run it on a router. The
   script says how.

### If it fails

* **NOTE:** It fails open. If Suricata does not run, the firewall accepts the
  packets (`queue flags bypass`). If its queue is full, the kernel accepts
  them (`fail-open` in `suricata.yaml`). Nothing is blocked and nothing is
  logged. `RouterIPSNotAttached` reports this, because nothing else shows it.
* A Suricata that runs but does not answer is the bad case: new connections
  wait in its queue. `suricata-watchdog.service` sees packets that wait for
  3 seconds and kills Suricata. The traffic then passes, and systemd starts a
  new Suricata. The journal has a line from `suricata-watchdog`.
* **CAUTION:** Keep `exception-policy: ignore` in `suricata.yaml`. With the
  default, `auto`, an inline Suricata drops traffic at a memory limit, with
  no rule behind the drop.
* **CAUTION:** A drop rule with `noalert` drops and logs nothing.
  suricata-update makes some (`drop.conf` says why), and
  `suricata-update.service` makes them alert rules again. After a change to
  the rule refresh, check: `grep -c '^drop.*noalert;' /var/lib/suricata/rules/suricata.rules`
  must print 0.
* A `drop` event in `eve.json` with no alert is a block by the engine, not by a
  rule. Its `reason` field says why.

## Conventions and sharp edges

### The role, packages and updates

* **The role prunes.** `/etc/systemd/network` and the swanctl credential
  directories are made to match the role exactly — delete a file from
  `files/etc/systemd/network/` and the interface is gone on the next run.
* **A changed `.link` file or a kernel package change means a reboot** (the
  run does it). The kernel is the cloud flavour from trixie-backports
  (`router_kernel_backports: true`); the kernel before it stays installed
  as a fallback GRUB entry. The kernel package only changes in an upgrade run
  (`-e router_apt_upgrade=true`) or on a first build. Until 2026-10 it was
  `state: latest` on every run, so any run could reboot the router, and
  while backports sat between a `linux` upload and its `linux-signed-amd64`
  one (the meta-package is uninstallable for those days) every run died at
  that task before reaching any config. An upgrade run still fails in that
  window; wait and run it again. Anything else
  reloads in place; a changed `.netdev` is deleted and recreated.
* **Some packages are newer than Debian 13's.** The role takes them from
  two more sources, and it uses Debian 13 for all other packages:

  | Package | Source | Why |
  | --- | --- | --- |
  | `linux-image-cloud-amd64` | trixie-backports (`router_kernel_backports`) | Kernel 7.x, not 6.12 |
  | `suricata`, `suricata-update` | trixie-backports, pinned in `etc/apt/preferences.d/router-backports.pref` | Suricata 8, not 7.0 |
  | `wireguard-tools`, `mtr-tiny` | trixie-backports, same pin | Newer `wg` and `mtr` |
  | `frr`, `frr-pythontools` | `deb.frrouting.org`, component `frr-stable` | The newest FRR release, not 10.3 |
  | `isc-kea-dhcp4`, `isc-kea-dhcp-ddns`, `isc-kea-hooks` | ISC's `kea-3-2` repository on Cloudsmith | Kea 3.2, not 2.6 |
  | `lldpd` | openSUSE Build Service, `home:vbernat` (the lldpd author) | 1.0.23, not 1.0.18 |

  The signing keys are in `files/etc/apt/keyrings/`. A new key needs a
  commit. If apt cannot read a repository, a normal run on a router that
  has these packages shows a warning and goes on with the package lists
  that it has. A new router, a change of the sources or the keys, and an
  upgrade run stop.

  The `lldpd-obs.asc` key ends on 2029-03-08. Nothing stops on that day:
  the apt of Debian 13 (`sqv`) accepts a signature that was made before
  the end of the key. The router cannot read the repository after the next
  release of lldpd, until the extended key is in the role.

  The build service publishes the extended key at
  `https://api.opensuse.org/public/source/home:vbernat/_pubkey`. The
  `Release.key` of the repository can be older: it changes only with a
  release. Do not replace the file of the role with the extended key. That
  key refuses each release from before the extension. Add it to the file:

  1. Make sure that both files have the same fingerprint:
     `gpg --show-keys --with-fingerprint <file>`.
  2. Import both files into an empty folder (`gpg --homedir <folder>
     --import <file>`), then export the key with `--armor --export`.
  3. Test the result on Debian 13, with `Release` and `Release.gpg` from the
     repository: `sqv --keyring <new key> Release.gpg Release`.

  `frr-stable` moves to the next major release when FRR makes one, and an
  upgrade run then installs it: read the FRR release notes before the run.
  ISC makes one repository for each stable series. To move to the next
  series, change the name in `isc-kea.sources`. strongSwan, nftables,
  iproute2 and Unbound stay on Debian 13 (Unbound gets its updates from
  Debian security).
* **ISC's Kea replaces Debian's.** The packages and the services have
  different names (`isc-kea-dhcp4-server`, not `kea-dhcp4-server`). The
  binaries, `/etc/kea`, `/var/lib/kea` and the `_kea` user are the same.
  Do not install Debian's Kea packages: their AppArmor profiles name the
  same binaries. Kea 3 accepts control sockets only under `/var/run/kea`.
* **Security updates apply unattended.** unattended-upgrades with the two
  Debian-Security origins only, 04:00 local (+0-30 min) via a timer
  drop-in, never an automatic reboot; needrestart restarts touched daemons
  in that run, so an OpenSSL fix costs a BGP and an IPsec reconvergence.
  needrestart's stock config never restarts `frr` or `strongswan` by itself;
  `needrestart/conf.d/50-router.conf` overrides both, and the override keys
  must be spelled exactly like the stock ones (they are regexes used as hash
  keys). The package itself was missing from the role until 2026-10, so
  before that nothing was restarted at all. `needrestart -b` lists what is
  running on replaced libraries. The backports packages, FRR, Kea and lldpd
  are not security origins. They only move through an upgrade run of this
  role. `router` shows what waits, and `router metrics` writes the same as
  `router_updates_pending{origin}` and `router_reboot_required`. An alert
  fires after 7 days.
  `journalctl -t unattended-upgrade` and
  `/var/log/unattended-upgrades/` show what happened; `unattended-upgrade
  --dry-run -d` previews.
* **The role removes the packages of the cloud image that the router does not
  use**: `reportbug`, `ssh-import-id` and `polkitd` (`tasks/system.yml`).
* **cloud-init is off after the build.** The role makes
  `/etc/cloud/cloud-init.disabled`. If cloud-init ran again with a new instance
  id, it would do its first-boot work again.

### Hardening and logs

* **The kernel hardening settings are in `etc/sysctl.d/90-router.conf`.**
  A user that is not root cannot make a user namespace. A process can trace
  only its own children. Kernel addresses are hidden from all users, root too.
  **NOTE:** `perf` and `dropwatch` need those addresses. Run
  `sysctl kernel.kptr_restrict=0` while you use them, then set it back to 2.
* **SSH logins use a key only, and `root` cannot log in.** The settings are
  in the sshd drop-in of each site. Log in with your account and use `sudo`.
  If SSH does not work, use `qm guest exec` on the Proxmox host.
* **A kernel fault restarts the router.** `kernel.panic_on_oops=1` makes an
  oops a panic, and `kernel.panic=10` restarts 10 seconds later. Without
  these, the router stays down until someone gets to the hypervisor.
* **The daemons that take input from other machines run in a systemd
  sandbox.** `tasks/hardening.yml` installs one drop-in for each unit, and
  each file says what its daemon needs. `systemd-analyze security UNIT` shows
  the result. `ssh` and `qemu-guest-agent` have no sandbox because they give
  root access. `frr` has none because a restart drops every route.
  * If a daemon stops with `status=31/SYS`, it made a system call that the
    sandbox blocks. `journalctl -k | grep type=1326` gives the call number.
    Add the call to `SystemCallFilter` in the drop-in.
  * After you change a drop-in, test what the daemon does, not only that it
    runs. node-exporter ran and died at each scrape: its `timex` collector
    uses `adjtimex`, which `@system-service` does not include.
* **The RDMA modules do not load** (`etc/modprobe.d/no-rdma.conf`). The
  initramfs holds the mlx5 modules and its own copy of `modprobe.d`, so the
  role runs `update-initramfs`. The change applies at the next boot.
* **The journal carries events, not heartbeats.** Measured 2026-10-05: 424
  entries an hour, nearly all of them routine, and journald writing 2.6 GiB a
  day to store about 2 MB of text. What was turned down:
  `wg-reresolve@.service` has `LogLevelMax=notice` (systemd's
  start/finish lines for a unit that runs every minute); kea-dhcp4 logs at
  WARN except its `leases` logger, so no per-packet lines: one
  `DHCP4_LEASE_ALLOC` line for a new lease, and `DHCP4_INIT_REBOOT` plus
  `DHCP4_LEASE_REUSE` for a renewal answered from Kea 3's lease cache (about
  70 lines an hour at JD, 2026-10-20); kea-dhcp-ddns logs at WARN (failed updates
  still show); Unbound logs no periodic statistics (`unbound-control
  stats_noreset` has the numbers); the apt timers no longer wait for
  a network-online that cannot arrive and log a timeout as an error; and
  packets addressed to 127/8 from the wire are dropped in `prerouting_raw`
  before the kernel can log each as a martian (`log_martians` stays on for
  the rest). One consequence had to be handled too: Alloy closes a syslog
  session that has been idle for two minutes, which the quieter stream now
  often is, and rsyslog announced every reconnect in five lines.
  `rsyslog.d/50-remote.conf` keeps its own messages to errors
  (`internalmsg.severity`) and logs that one error once per thousand
  (`ConErrSkip`); the reconnect itself loses nothing. To see a DHCP exchange in full, set the `kea-dhcp4` logger back
  to INFO and `config-reload` over the control socket.
* **The journal is in RAM** (`Storage=volatile`, 256 MB at most, in
  `journald.conf.d/90-size-cap.conf`). On disk, journald rewrote its index
  pages for each new line: about 6.7 GB of writes a day for a 282 MB
  journal. rsyslog keeps `/var/log/syslog`, `auth.log` and `kern.log` on
  disk and sends every line to Loki. After a reboot, `journalctl -b -1` is
  empty. Read the earlier boot in `/var/log/syslog` or in Loki.

### Interfaces and the WAN

* **No `ConfigureWithoutCarrier` on the LAN side.** With it, `10.0.53.1` would
  exist on the link-down `lan0.53` during a build, and the kernel would
  discard the ARP requests of the router in service on VLAN 53 as
  martian-source (they come from what is then a local address) — the
  management leg goes dark. Addresses
  appear with carrier; daemons bind ahead of that via `ip_nonlocal_bind`.
* **The management NIC is gone.** VM 1101 was built through `mgmt0`
  (VLAN 53, 10.0.53.250); after cutover it was removed from Terraform along
  with the virtio WAN, so the LAN NIC is Proxmox `net0` and the WAN is the
  SR-IOV VF (`hostpci0`). The `output` chain's mgmt-guard rules reference an
  interface that no longer exists and are inert.
* **Hardware GRO is on for the virtio ports** (`GenericReceiveOffloadHardware=yes`
  in the `.link` file): `lan0` at JD, and `lan0` and `wan0` at LINDS. At JD
  `wan0` is an SR-IOV port, which does not have this offload. The host then
  gives the port TCP packets of up to 64 KB. If it is off, the host cuts
  each packet into 1500-byte frames before the router gets it. Measured
  between two VLANs through the router, one flow: at JD about 330 MB/s with
  it off and 1.5 GB/s with it on, at LINDS 520 MB/s and 2.1 GB/s
  (2026-11-18). This matters most for SMB between the cluster (VLAN 53) and
  `jd-fs-01` (main LAN), and for NFS between the VLANs at LINDS. The kernel
  turns LRO off on a router, but it keeps this offload, because virtio-net
  reports it as `rx-gro-hw`. Check: `ethtool -k lan0 | grep rx-gro-hw` shows
  `on`, and on the host `ethtool -k tap1101i0` shows
  `tcp-segmentation-offload: on`. The Suricata ring (tpacket v3, below)
  captures these packets whole. A changed `.link` file makes the role
  restart the router. To change this setting without a restart, run
  `ethtool -K <port> rx-gro-hw on` and put the new file on the router before
  you merge the change.
* **`DHCP=yes` on `wan0`, not `DHCP=ipv4`.** With `WithoutRA=solicit`
  networkd ignores the RA's request to start DHCPv6 (it assumes the client
  already started at link setup), and that start only happens when `DHCP=`
  includes ipv6. `ipv4` alone left the client created but never running: RA
  default route, no address, no delegated prefix. Found at cutover.
* **The backup WAN: off at JD since 2026-10-24.** The cellular modem on
  VLAN 99 has no mobile service (below), so JD runs with one WAN:
  `router_failover: false`, no `wan-failover`, and networkd installs the
  default route from wan0's DHCP lease (`UseGateway=yes`, as at LINDS).
  The daemon, its files and its routes are not on the router. Still in
  place for a backup later: VLAN 99 (`lan0.99`; the modem stays reachable at
  192.168.0.1), table 1002, the NAT and firewall rules for `lan0.99`, and
  JD's `wan-failover.json`. To bring a working backup back: set
  `router_failover: true`, revert the PR that turned it off (wan0's
  `UseGateway=no` and table 1001 for the primary's health check come back
  with it), and run the playbook.
  * Why it is off: the modem's mobile service stopped with the old NBN plan
    (about 2026-10-21 22:04, when the modem's IPv6 lease went). The backup's
    only health-check target was the modem itself (192.168.0.1), which still
    answered on the LAN, so the backup stayed "healthy". In the NBN modem
    swap on 2026-10-23 the router failed over to it for 15 minutes and got
    almost nothing back: the modem answers "network unreachable" to
    everything beyond it.
  * The checks were then changed (2026-10-23) to ping 1.1.1.1 and 9.9.9.9
    out of `lan0.99` (table 1002), healthy if either answers: a dead mobile
    link is never used, and `RouterBackupWANDown` says so. About 6 MB of
    mobile data a day.
  * To test the backup without a failover: `ping -I lan0.99 1.1.1.1` and
    `curl --interface lan0.99 https://1.1.1.1/cdn-cgi/trace` (shows the
    mobile public address).
  * A restarted `wan-failover` withdraws the route of a WAN that fails its
    first `fall` rounds. Before, it left the previous run's route in place.

### Firewall and port forwards

* **nftables is validated before install** (`nft -c`), as are the kea files.
  FRR and Suricata are validated after the daemons are up, in `validate.yml`.
* **The firewall replaces its own table, not the ruleset.** `nftables.conf`
  starts with `table inet router` / `delete table inet router`, so a reload
  leaves `table inet miniupnpd` (the UPnP/NAT-PMP pinholes) alone. Do not
  put `flush ruleset` back.
* **miniupnpd runs with our table setup, not Debian's.** Its packaged
  `nft_init.sh` would add a second forward base chain with policy DROP.
  `/etc/default/miniupnpd` points the start/stop hooks at
  `/usr/local/sbin/miniupnpd-nft` instead; the unit is masked while the
  package installs so the first start never sees Debian's defaults. UPnP
  is main-LAN only, `secure_mode` (clients map only to themselves), IPv6
  pinholes off (see "Port forwards", IPv6).
* **Software flowtable, main LAN, VLAN 52 and VLAN 53 <-> WAN.** The last
  forward rule hands established TCP/UDP flows between `lan0`, `lan0.52`,
  `lan0.53` and `wan0` to `flowtable ft`; later packets skip the ruleset. `conntrack -L |
  grep -c OFFLOAD` shows how many. Only a packet from the side that opened the
  connection adds it. **CAUTION:** Do not remove `ct direction original` from the
  `flow add` rules of a site. The kernel looks up the route of the other direction
  without the ports, and takes the first next hop. The load balancer addresses of
  the cluster have a next hop for each node. Without the condition, the router
  sends some connections to the wrong node, and that node resets them. The
  flowtable lists only the real devices, `wan0` and `lan0`. Tunnels are excluded
  (xfrm and WireGuard cannot be software-offloaded). Capture pitfall: the flowtable's ingress
  hook on the parent `lan0` handles tagged frames itself, so an offloaded
  VLAN flow never appears in a `tcpdump -i lan0.52`; use `tcpdump -i lan0 -e
  vlan 52` instead. A capture on `lan0.52` during the 2026-09-06 UniFi
  console outage was read as "return direction lost", which was this
  artefact. When adding another VLAN, prove both directions the same way.
* **Invalid packets stop at the WAN.** The forward chain drops packets that
  conntrack calls invalid when they come from a WAN or go to a WAN. Masquerade
  skips those packets, so they would leave with a private source address.
  **CAUTION:** Do not apply this rule between the LANs. The hypervisor is on
  the main LAN and on VLAN 53 and answers directly. Conntrack then sees one
  direction of the flow and calls it invalid. Neighbour discovery also counts
  as invalid, so the `invalid` value of `conntrack -S` is not a fault count.
* **A private destination never leaves through a WAN.** LINDS, the k8s
  VIPs and the pod and service ranges exist only as BGP routes; with a
  session or the tunnel down they fell through to the default route and went
  to the ISP, masqueraded by the catch-all rule (about six minutes at every
  boot, and any port forward whose VIP is not advertised). The `forward` and
  `output` chains now reject RFC 1918 destinations leaving by `wan0`, and by
  `lan0.99` except the modem's own 192.168.0.0/24: LAN hosts get "network
  unreachable" at once, and the router's own daemons retry instead of
  holding a session sourced from the WAN address (rsyslog did, and Loki
  labelled the router's logs with the ISP's reverse DNS name). This is
  deliberately not three reject routes in `frr.conf`: an unreachable route
  also fails the loose reverse-path check for every packet arriving *from*
  those ranges without a more specific route. Check:
  `ping 10.99.99.99` from a LAN host answers "Destination Net Unreachable"
  from 10.0.50.1.
* **LAN hosts may ping the router** (input rule 52). VyOS's input
  default-drop with ICMP accepted only on the WAN swallowed LAN pings to
  `10.0.50.1`; this is the one deliberate addition to the input chain.
* **IPv6 input is drop-by-default** (ICMPv6, DHCPv6-client and IKE are
  allowed). VyOS accepted everything over v6. Forward from the WAN is
  drop-by-default too (see "Port forwards", IPv6).

### VLANs, mDNS and Wi-Fi

* **mDNS is repeated between the main LAN, VLAN 52, VLAN 53 and VLAN 58**
  (avahi as a reflector, since 2026-10-09). mDNS never crosses a router, so a
  phone on the main LAN could not find the Shield on VLAN 58 (it was missing
  from the YouTube app's cast list) although every cast port on it was
  reachable from there. avahi repeats each question and answer heard on one
  of `lan0`, `lan0.52`, `lan0.53`, `lan0.58` onto the other three. It does
  nothing else: it publishes nothing of its own, `allow-interfaces` keeps it
  off the WANs, and it is IPv4 only. Input rule 15 admits the multicast group
  on those four interfaces, ahead of rule 2, so mDNS is now the second thing
  (after DHCP) that VLAN 52 may send the router.
  * It makes a device findable, not reachable. Who may connect to whom is
    still the forward chain: VLAN 52 only answers what the LAN started
    (rules 99/100), VLAN 58 is not restricted.
  * VLAN 53 is in the list for Home Assistant (hostNetwork on a cluster
    node). The iPhones and the Apple TV (the Home app's home hub) find its
    HomeKit Bridge (`_hap._tcp`, TCP 21064) through the reflector, then
    connect to it. The forward chain does not restrict the main LAN to
    VLAN 53. Home Assistant also finds devices on the other networks by
    mDNS.
  * It does not carry SSDP (the HEOS app, DLNA): that is 239.255.255.250 and
    would need a relay of its own.
  * A question sent from a port other than 5353 (mDNS calls it legacy
    unicast; one-shot lookup tools do it) is not carried across: its answers
    come back by unicast to a random port on the router, which the input
    chain does not admit. Phones, browsers and the cast and AirPlay stacks
    ask from 5353.
  * Every service type crosses, so each of the four networks sees the
    service names of the other three (Jayden's choice, 2026-10-22, after one
    day with an allowlist). A new kind of device on another network works
    without a config change. A day of capture (2026-10-21) showed what is
    really used across: the main LAN looks for the Denon on VLAN 52 (AirPlay,
    Spotify Connect) and the Shield on VLAN 58 (Cast, Spotify Connect). The
    rest, about 41,000 records a day onto each VLAN, is the main LAN's Apple
    devices, printers and file shares talking to each other.
    `reflect-filters=` in the config can narrow it; the config file says how
    avahi applies it.
  * Test from a LAN host with a question sent from port 5353 (see the legacy
    unicast note above). On 2026-10-22 the Shield and the Denon resolved
    through 10.0.50.1 (SRV and address records).
  * The cache is left on: a repeated question is answered from it while the
    device itself stays silent (the config file says how). No recommends at
    install, so libnss-mdns stays out of `/etc/nsswitch.conf`.
  * Check: `journalctl -u avahi-daemon` has "Joining mDNS multicast group"
    for exactly those four interfaces; `tcpdump -ni lan0.58 udp port 5353`
    shows the router's repeats coming from 10.0.58.1; a browse for
    `_googlecast._tcp.local` from a LAN host is answered from 10.0.50.1.
    Proven both ways on 2026-10-09: the Shield found and connected to from
    a LAN host, and a test announcement sent from an access point on VLAN 52
    heard by a LAN host and seen leaving the office access point's Wi-Fi
    interface.
* **The IoT devices live on VLAN 52 with fixed addresses** (reservations in
  `kea-dhcp4.conf`, 10.0.52.230 and up, above the pool; Home Assistant is
  configured with them). VLAN 52 may not open a connection to a private
  address (forward rules 99/100). That suits devices that are only polled:
  Home Assistant, hostNetwork on a cluster node, starts every exchange with
  the inverter, the battery, the IR remote and the vacuum. The aircons are
  the exception and have forward rule 98: they answer ECHONET Lite to port
  3610 from a port of their own, which conntrack counts as a new flow from
  VLAN 52 rather than a reply. A device that has to reach something private
  itself needs a rule of its own next to it. Being found from the main LAN
  is the reflector's job (above).
  * Kea answers a VLAN 52 client once. Kea 2.6 also offered it a 10.0.50.x
    address, because its raw socket on `lan0` saw the tagged frames (ISC
    issue #3792, fixed in Kea 3.1.7). If a 10.0.50.x offer shows up next to
    a 10.0.52.x one again, it went out untagged and never reached the client.
* **Wi-Fi clients' IPv6 depends on which VLANs the access points' switch
  ports carry.** Nothing in this role, but this is where it shows. An
  access point bridges every VLAN its port hands it, tagged or not, through
  one bridge with multicast snooping on. Once that bridge hears an IGMP or
  MLD querier on any of them it stops flooding: an IPv6 group other than
  `ff02::1` reaches Wi-Fi only if a client there reported it in the last
  260 s. Wi-Fi clients report their solicited-node groups once, when they
  form the address, and do not answer queries (four queries, v1 and v2, 0 of
  7 clients). So four minutes after a device joins, lan0's neighbour
  solicitations no longer reach it, and once the router's entry lapses the
  device has no IPv6 until it happens to introduce itself again: every new
  connection tries IPv6, waits about 180 ms and falls back (one Mac went 40
  hours like that).
  The cellular modem on VLAN 99 is such a querier (IGMPv3 and MLDv2 every
  125 s), and the UniFi switches were another while IGMP snooping was on
  for the Default network. Since 2026-10-07 the two access point ports
  (24-port switch port 18, 8-port switch port 7) carry the untagged LAN and
  VLAN 52 only ("Tagged VLAN Management: Custom") and IGMP snooping is off
  on the Default network. Before: the router re-found a forgotten Wi-Fi
  address 0 times in 8. After: 16 in 16.
  It comes back if an access point lands on a port left at "Allow All", or
  IGMP snooping is turned on for the main LAN.
  * Look: `Icmp6OutDestUnreachs` in `/proc/net/dev_snmp6/wan0` (about 16 an
    hour when it works, about 1,600 when it does not).
  * Test, with a Wi-Fi device that is awake:
    `ip -6 neigh del ADDR dev lan0; ping -6 -c1 ADDR; ip -6 neigh show ADDR`
    must end REACHABLE.
  * By hand meanwhile: `ip -6 neigh replace ADDR lladdr MAC dev lan0 nud stale`.
* **VLAN 52 gets its delegated /64 but no RA** — mirrors VyOS, which had
  `pd interface eth1.52` without a router-advert entry. Set `IPv6SendRA=yes`
  and `Announce=yes` in `30-lan0.52.network` to change that.

### DNS and DHCP

* **Upstream DNS decides where browsers connect, not just how fast a name
  resolves.** The catch-all forwarder was Cloudflare until 2026-10-07. It
  answers quickly, but it does not pass the client subnet on, and Google's
  and Microsoft's name servers then send clients somewhere 125-160 ms away
  much of the time: 30% of the answers LAN clients got in 30 h for
  Google-hosted names that can be served locally (fonts.gstatic.com,
  fonts.googleapis.com, i.ytimg.com, mail.google.com ...) pointed 128 ms
  away instead of 11 ms, and every connection to one then pays that round
  trip two or three times. Of the 300 names this LAN asks for most,
  Cloudflare's answer was over 50 ms away where Quad9's was under 25 ms for
  25 of 283 on IPv4 and 27 of 200 on IPv6 (the reverse: 1 and 0), the
  Microsoft 365 ones among them. Quad9 `9.9.9.9` (DNSSEC, blocks
  known-malicious names, one shared cache) answers as fast as Cloudflare:
  12 ms median, 28 ms at the 95th percentile, against 11 and 19. The
  isolated VLANs are handed it over DHCP as well.
  * Not the resolvers that pass the client subnet on (Quad9 `9.9.9.11`,
    Google): they map just as well, but cache per subnet, so names this
    network has not asked for lately are slow. `9.9.9.11` was tried first,
    for twenty minutes: 4.5% of lookups took over 100 ms.
  * Not Telstra's own: as fast and as well placed, but they rewrite the
    sites Australian ISPs are ordered to block.
  * If Quad9 refuses a name that is wanted, `9.9.9.10` / `149.112.112.10`
    is the same service without the block list (and without DNSSEC).
  * To re-check after changing upstream, resolve the busiest names in the
    DNS log through each candidate and time a TCP handshake to each answer.
    The measurements are in the comments of `unbound.conf`.
* **Both routers send their upstream queries to Quad9 over DNS over TLS
  (DoT).** In each site's `etc/unbound/unbound.conf` the catch-all
  forward zone has `forward-tls-upstream: yes` and its addresses on port
  853. The ISP cannot read the names that the router looks up. Clients do
  not change: they send plain DNS to the router on port 53. The
  measurements below are JD's.
  * Unbound checks the certificate of the server: `#dns.quad9.net` after
    each address is the name it must carry, against the system CA store
    (`tls-system-cert`, loaded once at start). An attacker who intercepts
    the connection gets SERVFAIL, not answers. Tested 2026-10-22: with a
    wrong name every lookup was SERVFAIL and the journal said "certificate
    verify failed". If Quad9 changes the name on its certificate, every name
    not in the cache fails: look in `journalctl -u unbound` (log-servfail
    gives each SERVFAIL's reason).
  * On an open connection, a lookup takes the same time as on UDP. A new
    connection adds about 25-30 ms, and Quad9 closes an idle connection
    after about 10 s, so at this query rate most upstream lookups open a new
    one. With expired answers served from the cache (below), clients seldom
    wait for one.
  * The internal forwarders (`linds.com.au`, `k8s.linds.com.au`, the
    reverse zones) stay on plain DNS, port 53.
  * DoT does not apply to VLAN 51 and VLAN 52. DHCP gives them Quad9
    directly, so they do not use the router for DNS.
  * To check: `unbound-control stats_noreset | grep num.query.tcpout`
    increases, and `ss -tn '( dport = :853 )'` shows connections to Quad9.
* **Unbound replaced pdns-recursor on 2026-10-22.** Both are good DNS
  forwarders. Unbound can answer from an expired record at once and refresh
  it behind the client (`serve-expired`, RFC 8767); pdns-recursor serves
  stale answers only when upstream fails. Replaying 30 h of the main LAN's
  real lookups (2026-10-06): 58% answered from cache with a 15-minute floor,
  about 92% with expired answers served too. A miss costs a client 14 ms,
  plus 25-30 ms when the DoT connection must be made again.
  * An expired record is answered with a TTL of 30 s and the EDE "Stale
    Answer" (`router dns NAME` shows it), for up to a day after it expired.
    A site that changes address is followed one lookup late. Seen
    2026-10-22: an expired name answered in 0 ms, fresh one second later.
  * No TTL floor. With serve-expired it makes no answer faster, and it kept
    answers past their TTL: when a CDN takes a server out by short TTLs,
    the old 900 s floor sent clients to it for up to 15 minutes.
    `prefetch` refreshes a record asked for in the last tenth of its life.
  * Answers without data (no AAAA, no HTTPS record, NXDOMAIN) live 300 s at
    most (`cache-max-negative-ttl`).
  * `prefer-ip4`: Quad9 over IPv4, whose route fails over to the cellular
    modem. IPv6 has no backup path. `infra-keep-probing` asks the
    forwarders again soon after a WAN outage.
  * After changing an internal record: `unbound-control flush NAME`, or
    `unbound-control flush_zone linds.com.au` for the subtree.
  * No DNSSEC validation (`module-config: "iterator"`): Quad9 validates.
    So `etc/default/unbound` turns off the root trust anchor update, and
    the resolvconf hook (the router's own `resolv.conf` is a fixed file).
  * The router itself asks this Unbound: `resolv.conf` lists 127.0.0.1,
    then Quad9 (9.9.9.9) in plain text for when Unbound is not running. The
    name each tunnel end dials goes to Quad9 and not to the DCs: at JD
    `linds-pfsense.linds.com.au` (the DCs hold it as a CNAME to itself), at
    LINDS `jd.linds.com.au` (the DCs answer it with 10.0.52.7, the UniFi
    console). LAN clients at LINDS get the public address for that name too.
  * Debian confines `/usr/sbin/unbound` with AppArmor: it reads its config
    under `/etc/unbound` only. A test config elsewhere fails with
    "Permission denied".
  * Prometheus: `router metrics` writes Unbound's counters into
    `router.prom` (`router_dns_*`, from `unbound-control stats_noreset`);
    `statistics-cumulative` keeps a reader from resetting them.
* **IPv6 clients get DNS from the RA.** lan0's RA carries RDNSS =
  `_link_local` (fe80::be24:11ff:fe01:1101, EUI-64 of the pinned MAC);
  Unbound listens on it (`interface: fe80::be24:11ff:fe01:1101%lan0`) and
  input rule 9 admits DNS to fe80::/10 from lan0. The GUA is not used
  because the ISP prefix changes. `access-control` must allow `fe80::/10`:
  clients query a link-local listener from their link-local, and Unbound
  answers REFUSED to a source it does not allow. `ip-freebind` lets
  Unbound start before an address is up.
* **DHCP hostnames reach DNS via kea DDNS → AD**, not a hostfile: there is no
  `hostfile-update` equivalent, and the forwarder's `linds.com.au` stub asks
  AD anyway.
* **Reverse DNS for leases.** kea-dhcp-ddns also writes the PTR record of
  each lease, into the reverse zones in `reverse-ddns` of
  `files/<site>/etc/kea/kea-dhcp-ddns.conf`. A lease whose address is in no
  zone of that list gets no PTR record. To add a subnet:
  1. Make its reverse zone on the DCs first: add it to `windows_dns_zones`
     in `inventory/group_vars/windows/dns.yml`, then run
     `ansible-playbook playbooks/windows.yml --tags dns`. If the zone does
     not exist, Kea's updates to it fail.
  2. Add the zone to `reverse-ddns` at the site of the subnet.
  3. Add the zone to the `local-zone` and `forward-zone` lists in
     `unbound.conf` at BOTH sites. Otherwise Unbound answers NXDOMAIN for it
     (its default for private reverse zones).
  4. Existing leases get their PTR at their next renewal
     (`ddns-update-on-renew`). To do it at once, send
     `{"command":"lease4-resend-ddns","arguments":{"ip-address":"<address>"}}`
     to `/var/run/kea/kea4-ctrl-socket` for each lease.

  Kea writes the PTR record only after the A record update succeeds, and it
  replaces all PTR records of that address. A name that several devices
  send (for example `watch`) has the A record of the device that renewed
  last, but each device's address has its own PTR record. A new record is on
  the DC that took the update at once. The other DCs get it by AD
  replication, after about 3 minutes at the same site and 5-15 minutes at
  the other site. Until then, a lookup can give NXDOMAIN, and Unbound keeps
  that answer for up to 5 minutes (`unbound-control flush_zone <zone>`
  removes it).

### Suricata

* **Suricata runs as the `suricata` user.** `run-as` in `suricata.yaml` drops
  root after the capture opens. Three capabilities stay: `CAP_NET_RAW`,
  `CAP_NET_ADMIN` and `CAP_SYS_NICE`. The user owns `/var/log/suricata`,
  `/run/suricata` and `/var/lib/suricata/cache`. `suricatasc` still works
  from root.
  * **CAUTION:** Keep `etc/suricata/update.yaml`. `suricata-update` tests new
    rules with a log directory that only root can use. Without this file the
    test fails and no rule update succeeds.
  * `etc/logrotate.d/suricata` is Debian's file with `su` added. The user
    owns the directory, so logrotate must not work in it as root.
* **Suricata no longer disables offloads on lan0.** The switch is the
  top-level `capture: disable-offloading: false`; the same key inside the
  af-packet interface block is ignored, and with it Suricata turned sg, TSO,
  GSO and GRO off on lan0 every start (after rule loading, so a check a few
  seconds after a restart still shows them on). `nic-tuning.service` sets
  the VF rx ring to 8192, enables UDP GRO forwarding on both NICs and
  re-asserts lan0's offloads (`sg` before `tso`, which needs it). It also
  puts each queue's interrupt on the CPU its driver chose (queue N on CPU N);
  irqbalance is not installed, because it ignored those hints. Check: in
  `/proc/interrupts` each `virtio1-input.N` and `mlx5_compN` line grows in
  one column only. All of it is ethtool or /proc, none of it is expressible in
  `.link` files. `ethtool -k lan0 | grep -E "^(scatter|tcp-seg|generic)"`
  must show four `on`s.
* **Suricata runs `workers`, not `autofp`.** tpacket v3 only exists in the
  workers runmode; under autofp it silently fell back to v2, whose fixed
  frame size truncated every GRO super-packet at 1514 bytes
  (`decoder.ipv4.trunc_pkt` climbing, stream gaps). v3 with
  `block-size: 131072` captures them whole. The `bpf-filter` (below) cuts
  each packet to `default-packet-size`, so that is 65600, not the MTU
  default of 1514. `ring-size` counts frames of that size: 2048 frames are
  2049 blocks of 128 KB (256 MB; kernel memory that nothing else can use). Do not use the old 65536 with 64 KB frames:
  that is 8 GB, and the ring mmap fails. Suricata raises `ring-size` to at
  least `max-pending-packets` (1024). `detect.profile: high` uses about the
  same memory as `medium` with this ruleset. Check with
  `suricatasc -c dump-counters` → `trunc_pkt` flat, `max_pkt_size` well
  above 1514.
* **Suricata: one worker thread.** The tap is on the trunk parent, so every
  inter-VLAN packet appears twice (untagged and tagged). With two workers
  the fanout hash split the copies across threads (`pkt_on_wrong_thread`
  at 4%) and every LAN<->VLAN flow raised "Applayer Wrong direction first
  Data" and "3way handshake wrong seq" alerts. One worker sees everything
  in order; it idles at a few percent CPU today. If `capture.kernel_drops`
  ever climbs, the fix is not more workers on this capture layout.
* **Suricata inspects WAN traffic and DNS only.** The `bpf-filter` on
  `lan0` keeps a packet if one end is outside the private ranges, or if it
  is DNS. Traffic between two private addresses is not inspected: VLAN to
  VLAN, SMB from the cluster to `jd-fs-01`, and the tunnel to the other
  site. At JD that traffic was most of Suricata's load (2.9 of 3.1 TB in
  one day), and it caused all of the capture drops.
  * The capture stays on `lan0`. On `wan0`, NAT puts the router's address
    on every IPv4 packet, so an alert could not name the device.
  * DNS stays in because the router resolves names for the LAN. Only here
    does a lookup show the device that made it.
  * Each test is written twice in the filter. A frame that the router sends
    on a VLAN has its tag inside the frame, and `vlan` moves the offsets.
  * Limits: IPv6 between two VLANs passes the filter (global addresses look
    like WAN traffic). During a failover to the cellular modem, Suricata
    sees WAN traffic twice: before NAT and after NAT.
  * TLS flows are bypassed after the handshake
    (`encryption-handling: bypass`). In Suricata 7 this needs
    `stream.bypass: yes`, which also bypasses a TCP flow that passes the
    reassembly depth. `flow_bypassed.local_pkts` counts the bypassed
    packets.
  * The reassembly depth is 1 MiB for each direction of a session
    (`stream.reassembly.depth`). Keep the key in the file: without it,
    Suricata 7 has no limit, and a plain HTTP download at line rate keeps
    the worker at 100%. `tcp.stream_depth_reached` counts the sessions
    that reached it.
  * The EVE `tls` log is extended, and `quic` is logged too. Each `tls`
    event, and the `quic` event of each client hello, has the SNI. The
    `tls` events also have the TLS version and the JA3/JA3S hashes. The "Top TLS SNI" panel of the
    Suricata dashboard reads `tls_sni`. Rules that match on the SNI work
    with or without it, because the client hello is inspected before the
    bypass.
  * Check: `capture.kernel_packets` does not move during an SMB copy from
    the cluster, and `eve.json` still has `dns` and `tls` events.
* **Suricata's stream memory has wide caps.** `stream.memcap` is 256 MiB and
  `stream.reassembly.memcap` 1 GiB. With the WAN-only capture filter,
  reassembly uses a few MiB (3.3 MiB at most in 2026-10). The caps keep a
  runaway inside Suricata (`tcp.segment_memcap_drop` climbs) rather than
  letting it grow until `MemoryMax=4G` on the unit
  (`suricata.service.d/memory.conf`) kills it. Before the filter, the
  internal SMB traffic filled the compiled-in 256 MiB cap within hours,
  which is why it was once unlimited. Watch `tcp.reassembly_memuse`.
* **HOME_NET is per site and includes IPv6.** `suricata.yaml` takes
  `vars.address-groups` from `files/<site>/etc/suricata/site-address-groups.yaml`
  (a node-level `!include`: an include at the end of the file would replace
  all of `vars`). JD's HOME_NET has the delegated /56, ULA and link-local.
  Without IPv6 in HOME_NET, most rules (a `$HOME_NET` source) never matched
  IPv6 traffic, about a third of the LAN's. `validate.yml` fails when lan0
  has a global address outside HOME_NET: add the new prefix to the site file.
* **Suricata alert suppressions are per site** (`files/<site>/etc/suricata/threshold.in`).
  suricata-update reads the file at each rule refresh and writes
  `/etc/suricata/threshold.config`, which Suricata loads. A line
  `suppress re:"<regex>", track ..., ip ...` becomes one suppression for
  every enabled rule whose text matches, so a whole rule family stays
  suppressed while ET Open adds and removes rules. Edit `threshold.in`, not
  the generated file; the role runs suricata-update (and the reload) when it
  changes. `suricatasc -c dump-counters` shows `detect.alerts_suppressed`.
  * At JD it suppresses the P2P, Tor, reputation-list (DROP, CINS,
    COMPROMISED) and ET DNS families for jd-torrent-01 only. The host has
    three addresses in the file: 10.0.50.24 (a Kea reservation), its IPv6
    address in the delegated prefix and its link-local address. If the
    delegated prefix changes, change the second address.
  * At LINDS it suppresses the same families, plus two ET DYN_DNS rules, for
    VLAN 36 only (LINDS-Torrent-02, behind NordVPN).
  * At both sites it suppresses "executable from a host with no name" for
    the Windows servers (Windows Update). At LINDS it limits the rules of
    the list of malware and phishing names to one alert an hour for each
    device and rule.
  * A `threshold` line for one rule replaces the threshold in the rule. JD
    uses this for "Potential SSH Scan OUTBOUND": 30 connections in 120 s, not
    5, because the jump host fetches its git repositories over SSH.
* **An alert is something to look at** (`etc/suricata/disable.conf`, both
  sites, changed 2026-11-18). Before, jd-router-01 had about 5,200 alerts a
  day and linds-router-01 1,100; more than half of JD's were "a device used
  Discord". Disabled for every host:
  * `ET INFO` (4,544 rules): informational by its own name. The DNS and TLS
    logs keep every name, so a search loses nothing.
  * The engine's own protocol events (`SURICATA ...`, 395 rules). Capture
    problems still show in `suricatasc -c dump-counters`.
  * Six single rules: lookups in `.to` and `.cc`, the Steam client, a user
    agent that contains "hacker", the Python package index.
  The same alerts, replayed with these settings, come to about 25 a day at
  each site: scans and exploit attempts at the published services, reputation
  hits, remote-access tools. To see what a change would remove, count
  `{job="suricata", event_type="alert"}` by signature in Loki first.
* **Rule sources** (`etc/suricata/update.yaml`): ET Open and the Echap
  stalkerware indicators. Most traffic is encrypted, so the additions match
  names (DNS, TLS and QUIC server names), not content.
* **The list of malware and phishing names** (`/etc/suricata/blocklist.rules`,
  from `templates/suricata-blocklist.rules.j2`): HaGeZi Threat Intelligence
  Feeds, the list that Unbound refuses. It is not a source of
  suricata-update.
  * `dns-blocklist-update` fetches the list for Unbound each day at about
    04:40. `suricata-blocklist` writes its names as a Suricata dataset
    (`/var/lib/suricata/blocklist/threats.lst`): before Suricata starts, and
    before the daily rule reload at about 05:15.
  * The rules look for the registered domain of a name
    (`shop.example.com` gives `example.com`). About 97% of the list are
    registered domains. The other names are single hosts below a shared
    domain: Unbound refuses those, Suricata does not match them.
  * On a router that blocks, the rules drop. On the other router they
    report, and the rule names say "Blocked" there too.
  * To see if a name is on the list that Suricata has now (the command
    wants the name in base64, as in the dataset):
    `suricatasc -c "dataset-lookup threats string $(printf example.com | base64)"`.
  * The daily rule reload reads the dataset again. No restart is necessary.
  * The IPFire DBL malware and phishing lists had this task until
    2026-11-28. They had names that the sites use and all names of some
    hosting platforms (see "DNS blocklists").
  * suricata-update does not add ET Open by itself when the file has a
    `sources` list. Keep ET Open in the list.
  * A source was rejected if its rules matched names that normal devices use
    all day (the file lists them). Test a new source the same way: collect
    the `rrname` and `sni` values from `eve.json` for some days and compare.
  * Dry run of a new configuration, without a change to the live rules:
    `suricata-update -c <update.yaml> --disable-conf <file> -D <dir>/data
    -o <dir>/out --no-reload --no-test --threshold-in <file> --threshold-out
    <file>`, then `chmod 755 <dir>/out` (Suricata reads the rules as its own
    user) and `suricata -T -S <dir>/out/suricata.rules -l <dir a suricata
    user can write> --set threshold-file=<file>`.
* **EVE reaches Loki through rsyslog imfile.** Suricata 8's
  `logrotate.d/suricata` renames `eve.json`, creates a new one and sends
  Suricata a HUP; imfile follows the new file by its inode. Suricata 7's
  rotation used `copytruncate`, and imfile without `reopenOnTruncate` kept
  its old offset: after the first weekly rotation (2026-09-13) the reader
  sat 6 GB into a file that never grew that large again, and the Grafana
  Suricata dashboard was empty for three weeks while everything looked
  healthy on the box. `reopenOnTruncate` stays on in
  `rsyslog.d/60-suricata-eve.conf` in case a rotation truncates again. If the
  dashboard is empty: `ss -tn state established '( dport = :1515 )'` should
  show two sessions, and `/var/spool/rsyslog/imfile-state:*` should hold an
  offset just below the size of `eve.json`.

### BGP and routes

* **`systemctl reload frr` can attach a new route-map before it exists.**
  frr-reload adds the `neighbor ... route-map NAME in` line before the
  `route-map NAME` lines, and FRR denies everything through a route-map that
  does not exist until its route-map timer (5 s) runs. On 2026-10-20 the
  cluster peers showed 0 prefixes for those seconds, and the routes came by
  LINDS. To add an inbound route-map to a live box, make the route-map first
  in `vtysh` (`conf t`), wait 6 s, then attach it. A boot or a restart is
  not affected: the whole file is loaded before the sessions come up.
* **ECMP hashes the 5-tuple.** `fib_multipath_hash_policy=1` (v4 and v6)
  in sysctl.d, so flows from one client spread across the five Talos
  next-hops of a service VIP instead of all landing on one node.
* **The BGP session between the sites holds for 30 s** (`timers 10 30`;
  the default is 180 s). At a reboot, the tunnel can go down before the
  router's Cease goes through it. On 2026-11-06 JD then kept the old session
  and its routes for the full 180 s: 3 min 18 s to recover.
* **BGP import from the cluster is filtered** (`RM-K8S-IN` in jd's
  `frr.conf`): the pod CIDRs, the service range and the LoadBalancer pool
  (`K8S-PODS`, `K8S-SVC`, `K8S-EXT`), nothing else. The peer group accepts
  any host on 10.0.53.0/24 that speaks BGP as AS 64512, so without the
  filter such a host could announce any route, a default route too. All the
  cluster's routes were inside these lists when the filter went on
  (2026-10-20). If the LoadBalancer pool in LINDS-Terraform
  `proxmox/cilium.tf` changes, change `K8S-EXT` with it.
* **BGP export to LINDS carries the JD LANs** (`JD-LANS`: 10.0.50.0/24,
  10.0.53.0/24, VLAN 58's 10.0.58.0/24, and the road-warrior pool
  10.0.10.0/24 so LINDS can answer remote-access clients). VyOS sent LINDS
  everything: its `RM-EXPORT-IPSEC` was defined but applied to no neighbour.
  A JD network missing from `JD-LANS` gets no answer from LINDS, which sends
  the replies out its WAN. VLAN 58 was missing from 2026-09-06 to
  2026-10-16, and the Shield's Plex fell back to LINDS-Plex-01's public
  address through NordVPN. VLAN 51 (no hosts) is still not sent. FRR does
  not refresh a neighbour when a route-map changes: `vtysh -c 'clear ip bgp
  10.255.0.2 soft out'` after editing the export.
* **k8s export prefix-lists need `le 32`.** The Talos nodes advertise
  specific routes only (/24 pod CIDRs, /32 service and LoadBalancer IPs),
  never the aggregates the prefix-lists name (10.244.0.0/16, 10.96.0.0/12,
  172.16.1.0/24). Exact-match entries never fired, so LINDS learned no route
  back to the JD cluster and replies to JD pods were black-holed (radarr
  "failed to fetch", 2026-09-06). `le 32` makes them match the specifics.
  This bit despite matching VyOS's config verbatim, so the nodes' advertising
  must have changed at some point; verify with `show ip bgp neighbors
  10.255.0.2 advertised-routes`.
* **`no bgp ebgp-requires-policy` in `frr.conf`.** FRR's RFC 8212 default
  discards every eBGP update on a neighbour without a policy, so the k8s
  peers sat at `(Policy)` with 0 prefixes. VyOS emits the line unconditionally.
  After adding it, existing sessions need `clear ip bgp * soft in`.

### IPsec and remote access

* **IKE listens on IPv6 too.** Input rule 3 is family-agnostic and charon
  binds `[::]:500/4500`; ddclient keeps the AAAA record for
  `jd-pfsense.linds.com.au` current. Inside-tunnel IPv6 is still a future
  step (ULA pool). Because of that AAAA, an IPv4-only service must never be
  published on `dyn_host`: a dual-stack client prefers the AAAA, the router
  answers ICMPv6 on it, and the service traffic dies with nothing to fall
  back from. `dyn_host_v4` (`jd.linds.com.au`) is the A-only name to point
  those at — Valheim was the first, after players resolving
  `valheim.linds.com.au` through a CNAME at `dyn_host` got the AAAA and
  timed out while the owner, on internal DNS with no AAAA, could not
  reproduce it.
* **The site-to-site tunnel dials IPv4 at both ends.** JD dials
  `linds-pfsense.linds.com.au` and LINDS dials `jd.linds.com.au`
  (`dyn_host_v4`); both names have only an A record. LINDS must not dial
  `jd-pfsense.linds.com.au`: charon dials the first address the resolver
  returns, for that name the road warriors' AAAA, and JD's `LINDS`
  connection matches the peer by the address of `linds-pfsense`, which is
  IPv4 only. linds-vyos-01 dialled `jd-pfsense` until 2026-10-15; every
  attempt went over IPv6 and failed, so only JD ever brought the tunnel
  up. `ipsec0`'s MTU (1436) is sized for an IPv4 outer header as well: over
  IPv6 a full-size packet is about 12 bytes too big for the WAN, and TCP
  falls back on path MTU discovery. The `LINDS` child has
  `replay_window = 1024`. With the default of 32, the kernel dropped ESP
  packets that arrived more than 32 places out of order under load
  (`XfrmInStateSeqError` in `/proc/net/xfrm_stat`).
* **After a WAN failover the tunnel follows the best path**
  (`prefer_best_path = yes` in jd's `strongswan.d/router.conf`). Without it
  charon keeps an SA on any path that still works: after the failover of
  2026-10-14 the `LINDS` SA stayed bound to the modem's 192.168.0.87 for a
  day and a half, its packets leaving by wan0 only because rule 200
  masqueraded them. The move is a MOBIKE path check, which tries every
  address the peer has advertised and keeps the first that answers.
  linds-router-01 accepts IKE over IPv4 only (its input rule 3), so the
  tunnel stays on IPv4. linds-vyos-01 answered over IPv6 too, and the test on
  2026-10-15 moved the tunnel there. After a failover, `swanctl --list-sas
  --ike LINDS` must show IPv4 addresses; if it shows IPv6, `swanctl
  --terminate --ike LINDS` and JD dials again over IPv4 within a second.
* **LINDS refuses a new tunnel from the cellular backup.** linds-router-01
  accepts IKE only from `jd.linds.com.au` (`remote_addrs`), the fixed line.
  It answers a dial from the cellular address with NO_PROPOSAL_CHOSEN, and
  charon does not retry that answer. An SA that already exists can move to
  the backup (MOBIKE, above), but a new one cannot start there. With the
  backup on, it is the default route for the first ~15 s of a boot, so the
  first dial always fails.
  The trap dials again when traffic goes into `ipsec0`: FRR connects to
  10.255.0.2 every 10 s (`timers connect 10`), and after a failed dial the
  kernel waits `xfrm_acq_expires` (60 s, in jd's `strongswan.d/router.conf`;
  the default 165 s kept the tunnel down for 2 min 47 s after the boot on
  2026-10-20). So the tunnel comes back within about a minute of wan0 being
  the active WAN. To dial at once: `swanctl --initiate --child LINDS`.
  linds-router-01 has the same two settings (its `strongswan.d/router.conf`,
  `timers connect 10` to 10.255.0.1): JD refuses a dial from an address that
  `linds-pfsense.linds.com.au` does not have yet, as right after the cutover.
  That wait was about 10 minutes. To make it short, ddclient checks the
  address each minute, and the role keeps the records' TTL at 60 s
  (`router_ddns_ttl`) through the Cloudflare API: ddclient 3.11 sends only the
  address and cannot set a TTL.
* **Two `LINDS` SAs at once** happen when both ends dial at the same moment:
  each end has a trap that dials. Do not terminate one of them by id. On
  2026-10-15 the LINDS router (linds-vyos-01 then) kept sending on the deleted
  one, and LINDS→JD traffic was lost for 75 seconds. Terminate the whole
  connection (`swanctl --terminate --ike LINDS`): the trap dials again.
* **Remote access:** `dpd_action = clear` (a responder never re-initiates to
  a road warrior), `unique = replace` (a reconnecting client evicts its own
  stale SA), `fragmentation = yes` (mandatory over v6). To go dual-stack, add
  a ULA pool — never one carved from the delegated prefix — and `::/0` to
  `local_ts`.

## The WAN is the ConnectX-4 VF

Since 2026-09-06 `wan0` is VF 0 (`0000:c2:00.2`) of the ConnectX-4 Lx port
`ens5f0np0` on jd-proxmox-02, passed through as `hostpci0` (see
`proxmox/vms-jd-router.tf`), driven by `mlx5_core` in the guest. The host's
`sriov-wan-setup.service` creates the VF at boot with wan0's MAC
(`BC:24:11:01:11:02`, so `10-wan0.link` needed no change), `trust off`,
`spoofchk on`, `state auto`, bound to `vfio-pci`. The VyOS VM no longer has
a `hostpci` entry, so it cannot grab the VF if it is ever started.

Since 2026-11-10 the VF is not trusted and the NIC drops frames from the
guest that do not have wan0's MAC. The router does not need more: it uses
one MAC, no promiscuous mode and no VLANs on wan0. If wan0 gets a second MAC
(a macvlan, a bridge) or must change its MAC, set `trust on` and
`spoofchk off` again in the script. The script
(`/usr/local/sbin/sriov-wan-setup.sh`) and its unit are only on the host;
they are in no repository.

On the same day the unused WAN bridge `vmbr1` was removed from the host
(LINDS-Terraform `proxmox/network.tf`). The PF `ens5f0np0` has no bridge and
no address, and IPv6 is disabled on it (`pre-up` line in
`/etc/network/interfaces`), so the host itself sends nothing to the WAN. The
PF must stay up: the link state of the VF follows it.

Consequences: the VM is pinned to this host and vfio locks its memory;
`hostpci` changes need a cold start; the VF's queue count is what the
firmware gives (`ethtool -l wan0`: 4). The move also got a new ISP lease
(different v4 address and /56) despite the unchanged client-id, which is
why `retry_initiate_interval` exists in `strongswan.d/router.conf`: charon
initiated LINDS before the lease landed and would never have tried again.

**Back to virtio if needed:** make a bridge on `ens5f0np0` again (the
former `vmbr1`), drop the `hostpci` block, add a `net1` `network_device` on
that bridge with the same MAC, cold start. Nothing in the guest changes.

## linds-router-01

The router of the LINDS site: VM 114 on linds-proxmox-01
(`LINDS-Terraform/proxmox/vms-linds-router.tf`). Its files are
`files/linds/`, its data `inventory/group_vars/linds_router.yml`, and it
gets everything under `files/etc/` that jd-router-01 gets.

| Interface | What | Address |
|---|---|---|
| `lan0` | LAN trunk, untagged main LAN (VyOS `eth0`) | 192.168.6.1/24, and the first /64 of the delegated /56 |
| `lan0.36` | VLAN 36: leaves by NordVPN | 10.0.36.1/24 |
| `lan0.80` | VLAN 80: management | 10.0.80.1/24 |
| `lan0.110` | VLAN 110: cameras | 10.0.110.1/24 |
| `lan0.300` | VLAN 300: servers (Talos workers, Plex, TrueNAS, the DCs) | 10.3.1.1/24 |
| `wan0` | WAN (VyOS `eth1`) | DHCP, DHCPv6 + prefix delegation |
| `ipsec0` | site-to-site to JD (VyOS `vti0`), BGP to 10.255.0.1 | 10.255.0.2/30 |
| `wg101` | NordVPN, table 100 | 10.5.0.2/32 |

To build it again beside a running router, get the build-time management
NIC and the steps from the history:
`git log -p -- roles/router/files/linds/etc/systemd/network/30-mgmt0.network`.

### What runs at this site

Everything jd-router-01 has that does not need hardware this site lacks. The
sections above describe each; what is particular to LINDS:

* **UPnP IGD and NAT-PMP/PCP** for the main LAN (192.168.6.0/24), clients
  mapping ports to themselves only. Plex on VLAN 300 keeps its fixed forward
  (32400 → 10.3.1.20) in `nftables.conf`.
* **mDNS reflector** between the main LAN, VLAN 80 and VLAN 300
  (`avahi-daemon.conf`, input rule 15). Not VLAN 36, which is kept apart, and
  not VLAN 110, which had nothing on it on 2026-10-13. Adding a network is one
  name in each of those two files. The forward chain here accepts everything
  between the VLANs, so a device that is found can also be reached.
* **Suricata** on `lan0`, which as the trunk parent sees every VLAN. Its EVE
  events reach Loki under `job="suricata"` like JD's; the `hostname` label
  tells the two routers apart, and a Grafana panel that does not filter on
  it now shows both sites. The router's other logs arrive with
  `hostname="linds-router-01"`.
* **The flowtable fast path** for the main LAN and VLAN 300, to the WAN and
  to each other: the pairs JD offloads, on the same kernel. Nothing at this
  site needs it for speed; `nftables.conf` says how to switch it off while
  chasing a fault.
* **A private destination never leaves through the WAN**, DNS answers kept
  at least 15 minutes, security updates unattended at 04:00, and the tunnel
  re-initiating on its own (the trap policy), all as at JD.

What it does not have: a second WAN (`router_failover` is off, the default
route is the one in the DHCP lease), remote access for phones and laptops
(that terminates at JD), the SR-IOV WAN (both NICs are virtio), and DNS in
the router advertisement (the RA is as VyOS sent it; clients use the
resolver DHCPv4 hands them).

### Design choices

Where this site's configuration is not JD's, or not what VyOS did, and why:

* **The router no longer answers the internet.** VyOS's input chain was
  default-accept (its two rules, IKE and port 32400, therefore did nothing),
  so anything not bound to a LAN address was reachable from the WAN: NTP
  (`allow-client 0.0.0.0/0`) and BGP among them. Input here is default-drop
  with JD's rules. From the WAN it takes IKE, ESP and ping; DNS, NTP,
  SSH and BGP are for private source addresses.
* **The default route has a next hop.** VyOS's was `0.0.0.0/0 interface
  eth1`: ARP for every destination, answered by Telstra's gateway for all
  of them (579 and then 764 neighbour entries an hour apart on 2026-10-13,
  every one with the same MAC). The DHCP lease
  carries a router and networkd uses it. If the WAN has a lease and nothing
  gets out: `ip route replace default dev wan0` is the VyOS way back.
* **DNS goes to Quad9, not Cloudflare,** for the reason given under "Upstream
  DNS decides where browsers connect". Measured from this site on
  2026-10-13: of 50 common names, Cloudflare sent 10 somewhere over 50 ms
  away where Quad9 never did (nine of Google's at about 120 ms instead of
  5 ms, and outlook.office365.com); the reverse, none. The numbers are in
  `unbound.conf`.
* **A network with no source NAT rule is stopped at the WAN.** VyOS had no
  rule for VLAN 110 or for VLAN 80 apart from 10.0.80.4, so their packets
  went to Telstra with a private source address and were lost there. They
  have no internet here either; `postrouting_filter` drops them instead.
  There is no catch-all masquerade as at JD, on purpose.
* **The router answers NTP for VLAN 80.** VLAN 80 has no internet, but its
  devices ask public NTP servers (the UniFi devices ask
  `[0-3].ubnt.pool.ntp.org`). Rule 25 in `prerouting_nat` sends this NTP to
  the chrony of the router. The reply comes back from the address that the
  device asked, so no device needs a change. 10.0.80.4 has internet and keeps
  its own servers. To see the rule work, run
  `nft list chain inet router prerouting_nat` (the counter) and
  `chronyc clients`.
* **VLAN 36 cannot reach Telstra's own network directly.** The policy
  routing lists the private ranges as VyOS's did. JD's two tunnel VLANs use
  "whatever the main table has a route for" instead, which includes the
  WAN's connected /17: traffic from them to another Telstra customer in it
  leaves by the WAN, not the tunnel. That is still so at JD.
* **Conntrack helpers:** ftp and tftp, as at JD. VyOS also loaded h323,
  nfs, pptp, sip and sqlnet; the only flows the sip helper held were the
  torrent client's peers on port 5060 and scans of the WAN address.
* **Dynamic DNS updates and the `linds.com.au` forwarders** go to the two
  DCs here and then JD's. VyOS listed 10.0.50.1 for both, which is JD's
  router: a forwarder that could never take an update and asks the same DCs.
* **BGP** no longer listens for 10.0.53.0/24 (JD's nodes; they peer with
  JD's router), and the prefix-lists and `RM-EXPORT-IPSEC` that VyOS defined
  but applied to nothing are gone. LINDS sends JD everything it has, as
  before. The router-id is pinned to the value VyOS picked.
* **kea is authoritative,** as at JD: a client asking for an address the
  server has no record of is told no at once instead of waiting.
* **sysctls are JD's file.** Reverse-path filtering is loose where VyOS had
  it off (with a default route present that passes everything VyOS passed);
  VyOS's `tcp_timestamps=0`, `tcp_low_latency` and 26 MB default socket
  buffer, which only touched the router's own connections, are not carried.
* **The tunnel asks for IPv4 only** inside it. VyOS offered both families
  and JD only ever agreed to IPv4.


## Remote access: the post-quantum key and the VPN profile

The remote access at JD has two connections. charon uses the connection
that has the proposal of the device.

| Connection | For | Proposal | Server certificate |
|---|---|---|---|
| `LINDS_MOBILE_PQ` | A device with the VPN profile | AES-256-GCM, SHA-384, group 20 | `ipsec_remote_g2`: ECDSA P-384, from `linds-CA-G2` |
| `LINDS_MOBILE` | A device with a profile made before 2026-12 | AES-256-GCM, SHA-256, group 14 | `ipsec_remote`: RSA 2048, from `linds-CA` |

With each connection, a person logs in with an account name and a password
(EAP-MSCHAPv2).

`LINDS_MOBILE_PQ` has a post-quantum preshared key (PPK, RFC 8784). A device
that has the key mixes it into the keys of the session. A recording of that
session cannot be decrypted later with a quantum computer. strongSwan 6.0.1
has no ML-KEM key exchange, and the PPK does not need one.

| Item | Where |
|---|---|
| The key, 32 random bytes in base64 | `ipsec_mobile_ppk` in `inventory/group_vars/router/secrets.yml` |
| The identity of the key | `router_ipsec_mobile_ppk_id`, and `ppk_id` in `files/jd/etc/swanctl/swanctl.conf` |
| The key on the router | `/etc/swanctl/conf.d/secrets.conf`, section `ppk-mobile` |
| The key on a device | The VPN profile, `templates/vpn.mobileconfig.j2` |

All devices use the same key: the router accepts only the `ppk_id` of the
connection. Each person still logs in with their own account.

### Make the VPN profile

The profile is for iOS 18, macOS 15, or later. It has the CA certificates
`linds-CA` and `linds-CA-G2` (`router_vpn_profile_cas`), the CA and the key
type of the server certificate that the device asks for (`linds-CA-G2`,
ECDSA P-384),
the server name, the proposal (AES-256-GCM, SHA-384, group 20) and the key.
The server shows a certificate, and the person logs in with an account name
and a password (`AuthenticationMethod` `Certificate` with
`ExtendedAuthEnabled`). The profile has no account name and no password,
unless you make it for one account.

1. Run `ansible-playbook playbooks/vpn-profile.yml`. For a profile that has
   the name and the password of one account, add
   `-e vpn_profile_user=<account>`.
2. Send `~/linds-vpn.mobileconfig` (or `~/linds-vpn-<account>.mobileconfig`)
   to the device (AirDrop, or a file share).

**CAUTION:** The file holds the key. Do not put it in a repository, and do
not send it by e-mail.

3. On the device, open the file and install the profile in Settings.
4. Type the account name and the password if the device asks.
5. Connect, and run `sudo swanctl --list-sas --ike LINDS_MOBILE_PQ` on the
   router. The proposal of the session must end with `/PPK`.

### When every device has the profile

A device with an older profile uses the connection `LINDS_MOBILE`.

1. Make sure that `swanctl --list-sas --ike LINDS_MOBILE` shows no session.
   Do this for some days.
2. In `files/jd/etc/swanctl/swanctl.conf`, move the settings of
   `LINDS_MOBILE` into `LINDS_MOBILE_PQ` and remove `LINDS_MOBILE`. Keep the
   proposal, the `ppk_id` and the certificates of `LINDS_MOBILE_PQ`, and set
   `ppk_required = yes`.
3. Remove `LINDS_MOBILE` from `router_ipsec_connections` in
   `inventory/group_vars/jd_router.yml`.
4. Run `ansible-playbook playbooks/router.yml --limit jd-router-01 --tags ipsec`.

### Change the key

1. Make a key: `openssl rand -base64 32 | tr -d '\n' | ansible-vault encrypt_string --stdin-name ipsec_mobile_ppk`.
2. Replace `ipsec_mobile_ppk` in `inventory/group_vars/router/secrets.yml`.
3. Run `ansible-playbook playbooks/router.yml --limit jd-router-01 --tags ipsec`.

**CAUTION:** From this step, a device with the old key cannot connect.

4. Make the profile again and install it on every device.

## IPsec certificate rotation

Three credentials live under `/etc/swanctl/`, all issued by the AD CS CA
`linds-CA` on linds-dc. `swanctl --list-certs | grep -E 'subject|not after'`
shows what is loaded and when it expires.

| File | Vault var(s) | Subject | Used by | Expires |
|---|---|---|---|---|
| `x509ca/LINDS-CA.pem` | `files/linds-ca.cer` (vault-encrypted file) | `CN=linds-CA` | both connections verify peers against it; every host trusts it via `roles/common` | 2029-12-01 |
| `x509/IPSEC.pem` + `private/IPSEC.pem` | `pub_key`, `priv_key` | `C=AU, ST=Victoria, L=Langwarrin, O=LINDS-IPSEC, CN=LINDS-IPSEC` | `LINDS` site-to-site. **One cert, both ends**: both routers take it from the same vault values | 2053-08-26 |
| `x509/ipsec_remote.pem` + `private/ipsec_remote.pem` | `ipsec_remote_pub`, `ipsec_remote_priv` | `CN=jd-pfsense.linds.com.au`, SAN `jd-pfsense.linds.com.au`, `thezneaks.duckdns.org` | `LINDS_MOBILE` road warriors | **2027-08-21** |
| `x509ca/LINDS-CA-G2.pem` | `windows-state/ca/linds-CA-G2/linds-CA-G2.cer` | `CN=linds-CA-G2` | `jd-router-01` only: charon needs it to select `ipsec_remote_g2` | 2036-11-22 |
| `x509/ipsec_remote_g2.pem` + `private/ipsec_remote_g2.pem` | `ipsec_remote_g2_pub`, `ipsec_remote_g2_priv` | `CN=jd-pfsense.linds.com.au`, SAN `jd-pfsense.linds.com.au`, ECDSA P-384, from `linds-CA-G2` | `LINDS_MOBILE` road warriors with the VPN profile | **2028-12-04** |

The vault values are VyOS PKI blobs (bare base64 DER, one line). `to_pem`
also accepts PEM verbatim, so either shape works in the vault.

**Rotating a server cert** (`ipsec_remote` shown; `IPSEC` is the same with
its own subject):

1. Key + CSR, on the router or anywhere with openssl. The SAN list must keep
   every name clients use as the remote identifier; `serverAuth` is what
   iOS checks, the IKE-intermediate EKU is what Windows checks:

       openssl req -new -newkey rsa:3072 -nodes \
         -keyout ipsec_remote.key -out ipsec_remote.csr \
         -subj '/C=AU/ST=VIC/L=Moorabbin/O=LINDS/CN=jd-pfsense.linds.com.au' \
         -addext 'subjectAltName=DNS:jd-pfsense.linds.com.au,DNS:thezneaks.duckdns.org' \
         -addext 'extendedKeyUsage=serverAuth,1.3.6.1.5.5.8.2.2'

2. Sign it with `linds-CA`. From a domain member:
   `certreq -submit -attrib "CertificateTemplate:WebServer" ipsec_remote.csr ipsec_remote.cer`
   (any template that takes the subject from the request works), or the CA
   web enrollment page. `openssl x509 -in ipsec_remote.cer -noout -text`
   to confirm the SAN and EKU survived the template.
3. Into the vault, in the shape the role inherits:

       openssl x509 -in ipsec_remote.cer -outform DER | base64 -w0   # -> ipsec_remote_pub
       openssl pkey -in ipsec_remote.key -outform DER | base64 -w0   # -> ipsec_remote_priv
       ansible-vault encrypt_string --name ipsec_remote_pub "$(...)"

   Replace the values in `inventory/router.yml` (`router` group vars).
4. `ansible-playbook playbooks/router.yml`. The role writes the PEMs, prunes
   anything else in the credential directories, and the handler runs
   `swanctl --load-all --clear` so the old key is gone from charon.
5. Established SAs keep the cert they authenticated with (rekeying does not
   re-authenticate). To put the new one to work now: road warriors
   `swanctl --terminate --ike LINDS_MOBILE` and `--ike LINDS_MOBILE_PQ` (they reconnect); site-to-site
   `swanctl --terminate --ike LINDS` then `swanctl --initiate --child LINDS`.
6. Check: `swanctl --list-certs` shows the new serial and `not after`, a
   phone connects, `journalctl -u strongswan --since -10min` is quiet.

**The two certificates of the remote access.** Each connection has its own:
`LINDS_MOBILE_PQ` has `ipsec_remote_g2` (ECDSA P-384), and `LINDS_MOBILE`
has `ipsec_remote` (RSA). The proposal of the device decides the connection.
An Apple device with the VPN profile sends no certificate request, so charon
cannot select the certificate from the CA that the device trusts.
`LINDS_MOBILE_PQ` also has `ipsec_remote` as its second certificate, for a
device that asks for `linds-CA`.

**Rotating `ipsec_remote_g2`.** `linds-CA-G2` issues it with the template
`WebServerEC` (`inventory/host_vars/jd-dc-01.linds.com.au/ca.yml`). You need
a Kerberos ticket of an administrator of the domain.

1. Make the key and the request:

       openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-384 -out ipsec_remote_g2.key
       openssl req -new -key ipsec_remote_g2.key -sha384 -out ipsec_remote_g2.csr \
         -subj '/C=AU/ST=VIC/L=Moorabbin/O=LINDS/CN=jd-pfsense.linds.com.au' \
         -addext 'subjectAltName=DNS:jd-pfsense.linds.com.au'

2. Copy the request to `jd-dc-01` and submit it there:
   `certreq -q -f -submit -config "JD-DC-01.linds.com.au\linds-CA-G2" -attrib "CertificateTemplate:WebServerEC" ipsec_remote_g2.csr ipsec_remote_g2.cer`
3. Copy `ipsec_remote_g2.cer` back. Make sure that
   `openssl verify -CAfile windows-state/ca/linds-CA-G2/linds-CA-G2.cer ipsec_remote_g2.cer`
   says OK.
4. Put the two values into the vault:

       openssl x509 -in ipsec_remote_g2.cer -outform DER | base64 -w0   # -> ipsec_remote_g2_pub
       openssl pkey -in ipsec_remote_g2.key -outform DER | base64 -w0   # -> ipsec_remote_g2_priv

5. Run `ansible-playbook playbooks/router.yml --limit jd-router-01 --tags ipsec`.
6. Remove the key file. The devices keep their profile: it names the CA,
   not the certificate.

**Site-to-site specifics.** `remote.id` on both ends pins the DN, so the
subject must not change. Authentication is "signed by LINDS-CA with that DN",
not "this exact cert", so the two ends can rotate one at a time: run the
playbook with `--limit` for one router, and the other keeps presenting the
old (still valid) cert until its own run.

**CA rotation (2029).** A new CA breaks every client that only trusts the old
one, so order matters: install the new CA everywhere first (client profiles,
`roles/common` `files/LINDS-CA.enc`, this role's `files/linds-ca.cer`), run
both CAs side by side in `x509ca/` for the overlap (add the second file to
the "LINDS CA" task and to the prune `excludes` in `tasks/ipsec.yml`), then
re-issue the two server certs under the new CA, then drop the old one.
Renewing the AD CS CA with the *same* key pair avoids all of that: existing
certs stay valid and only the CA file needs replacing.

## Site-to-site: the post-quantum key

The connection `LINDS` has a post-quantum preshared key (PPK, RFC 8784) at
the two ends. The routers mix the key into the keys of the tunnel. A
recording of the tunnel cannot be decrypted later with a quantum computer.
strongSwan 6.0.1 has no ML-KEM key exchange, and the PPK does not need one.

| Item | Where |
|---|---|
| The key, 32 random bytes in base64 | `ipsec_site_ppk` in `inventory/group_vars/router/secrets.yml` |
| The identity of the key | `router_ipsec_site_ppk_id`, and `ppk_id` in each site's `swanctl.conf` |
| The key on a router | `/etc/swanctl/conf.d/site-secrets.conf` |

`sudo swanctl --list-sas --ike LINDS` shows `/PPK` at the end of the
proposal when the tunnel uses the key.

**NOTE:** A change to the connection `LINDS` makes the router dial again
when it loads the file. The tunnel stops for about one second, and the BGP
session to the other site starts again.

### Require the key

With `ppk_required = no`, an end that has the key accepts an end that does
not have it.

1. Make sure that `swanctl --list-sas --ike LINDS` shows `/PPK` on the two
   routers.
2. Set `ppk_required = yes` in `files/jd/etc/swanctl/swanctl.conf` and in
   `files/linds/etc/swanctl/swanctl.conf`.
3. Run `ansible-playbook playbooks/router.yml --limit jd-router-01 --tags ipsec`.
4. Run `ansible-playbook playbooks/router.yml --limit linds-router-01 --tags ipsec`.

### Change the key

**WARNING:** If the two routers have different keys, the tunnel does not
come up, and Ansible cannot reach `linds-router-01` through the tunnel. Set
`ppk_required = no` at the two ends and remove `ppk_id` from the two files
first. Then change the key, and put `ppk_id` back.

1. Make a key: `openssl rand -base64 32 | tr -d '\n' | ansible-vault encrypt_string --stdin-name ipsec_site_ppk`.
2. Replace `ipsec_site_ppk` in `inventory/group_vars/router/secrets.yml`.
3. Run the playbook for one router, then for the other router.

## Troubleshooting

Start with `router`: one screen with the WAN, the tunnels, BGP, DHCP, DNS,
the IDS, conntrack and failed services. The same summary is the login
banner. `router --help` lists the other commands. They only read, except
`router trace`, which adds the table `inet router_trace` while it runs and
deletes it at the end.

| Symptom | Command | What to look at |
| --- | --- | --- |
| The internet is down or slow | `router wan` | Which WAN is active, the lease, the failover events. The Router dashboard has the latency and loss history (smokeping, one ping a second to 1.1.1.1, 9.9.9.9 and the other site) |
| One device has no internet | `router host NAME` (or an address or MAC) | Its lease, DNS name, neighbour entry, flows, UPnP mappings and recent alerts. Then `router trace ADDRESS` shows which firewall rules its packets go through |
| A name does not resolve | `router dns NAME` | The answers of this router, Quad9 and the DC side by side; [Stale Answer] marks one from an expired record. A wrong cached answer: `unbound-control flush NAME` |
| LINDS cannot be reached | `router vpn`, `router bgp` | The `LINDS` SA and its CHILD_SA, BGP to 10.255.0.2. To dial at once: `swanctl --initiate --child LINDS` |
| Cluster services cannot be reached | `router bgp` | Five cluster peers, about 75 prefixes each |
| A device gets no address | `router leases TEXT`, `router logs dhcp` | Its lease; full pools show in `router` |
| A game or the torrent client has no open port | `router host ADDRESS` | Its UPnP mappings. Only hosts in the `allow` lines of `miniupnpd.conf` can map ports |
| A published Kubernetes Service cannot be reached from the internet | `router forwards` | Its forward and count of new connections, or the reason the router refuses it. Then the Service's network policy (`hubble observe --namespace NS --verdict DROPPED`) |
| AirPlay or Cast does not find a device on another VLAN | `router logs mdns`, `tcpdump -ni lan0.52 udp port 5353` | The device's network must be in `allow-interfaces` in `avahi-daemon.conf`; the capture shows the device's answers and the router's repeats (from 10.0.52.1, on VLAN 58 from 10.0.58.1) |
| Questions about the IDS | `router ids` | Drops, alerts, suppressions; the Suricata dashboard |
| A page does not load, or a published service refuses one client | `router blocked TEXT`, `router unblock THING`, `router ips off 10` | The blocks for that device, name or address; see "Suricata blocks" |
| Throughput through the router | `iperf3` between two hosts on different networks | On the router at the same time: `htop`, `perf top`, `dropwatch -l kas` |
| Anything else | `router logs AREA -f` | Areas: wan, vpn, bgp, dhcp, dns, ids, upnp, mdns, firewall, forwards |

The router reports to the cluster's Prometheus: node-exporter (with the
`router_*` metrics that `router metrics` writes every 30 s, Unbound's
counters among them), and the FRR and smokeping exporters. They listen on the cluster
network only (input rule 16). Prometheus runs at JD, so linds-router-01
also lets in JD's node network through the tunnel (rule 16a): Cilium
masquerades the scrapes to the node address. node-exporter has only the collectors that
the dashboard and the alerts use (`files/<site>/etc/default/prometheus-node-exporter`).
The smokeping prober and Unbound start after `wan-online.service`, which
waits at most 30 s for the WAN default routes. A prober that starts before
the lease never pings its internet targets.
The Router dashboard in Grafana (folder Network) shows the data. These
alerts go to Discord (LINDS-Kubernetes `monitoring/core/router-metrics.yaml`):

* 10 minutes on the backup WAN, or a backup WAN that fails its health checks.
* The site tunnel down, a BGP peer down, or no WireGuard handshake for
  15 minutes.
* A DHCP pool over 90% used, conntrack over 80% full, a failed systemd unit.
* Package updates that wait for 7 days, or a newer kernel that does not run
  for 7 days.
* DNS SERVFAILs, Unbound not answering, Suricata silent or dropping packets.
* The blocking Suricata off its queue for 10 minutes, or off for an hour.
* The `router_*` metrics missing or older than 5 minutes.
* The smokeping prober that sends no ping to a target for 10 minutes.
* `k8s-port-forward` unable to list Services, refusing a request, or not
  running.

The cluster's general node alerts (memory, disk, CPU) apply to the router
too.

## Commands, by their VyOS op-mode name

Most of these answers are a `router` command now (see Troubleshooting).

`vtysh` is the interactive equivalent of VyOS op-mode for anything routing
(`show ip route`, `show bgp …`); everything else is the daemon's own tool.
The "commit" is `ansible-playbook playbooks/router.yml`.

| VyOS | Here |
|---|---|
| `show interfaces` | `networkctl list`, `networkctl status wan0`, `ip -br addr` |
| `show interfaces ethernet eth2 … dhcpv6` | `networkctl status wan0` (DHCPv4 + DHCPv6 lease, DUID), `ip -6 addr` |
| `show interfaces wireguard` | `wg show`; `systemctl list-timers 'wg-reresolve*'` |
| `show ip route` / `show ipv6 route` | `ip route`, `ip -6 route` (or `vtysh -c 'show ip route'` for FRR's view) |
| `show ip route table 1001` | `ip route show table 1001` (wan0 check), `table 1002` (lan0.99), `table 90`/`100` (WireGuard) |
| failover state | `ip route` (metric 1 = primary, 10 = backup), `journalctl -fu wan-failover` |
| `show ip bgp summary` | `vtysh -c 'show bgp summary'` |
| `show ip bgp neighbors X received-routes` | `vtysh -c 'show ip bgp neighbors X routes'` (accepted routes; `received-routes` needs soft-reconfiguration inbound) |
| `show ip bgp neighbors X advertised-routes` | `vtysh -c 'show ip bgp neighbors X advertised-routes'` |
| `reset ip bgp X soft` | `vtysh -c 'clear ip bgp X soft'` (`*` for all) |
| `show vpn ike sa` / `show vpn ipsec sa` | `swanctl --list-sas` (add `--ike LINDS`) |
| `show vpn ipsec remote-access` | `swanctl --list-sas --ike LINDS_MOBILE_PQ`; `swanctl --list-sas --ike LINDS_MOBILE`; `swanctl --list-pools --leases` |
| `show vpn ipsec connections` | `swanctl --list-conns` |
| `show vpn ipsec policy` / `state` | `ip xfrm policy`, `ip xfrm state` |
| `show vpn ipsec … certificate` | `swanctl --list-certs` |
| `reset vpn ipsec site-to-site peer LINDS` | `swanctl --terminate --ike LINDS; swanctl --initiate --child LINDS` |
| `show dhcp server leases` | `echo '{"command":"lease4-get-all","service":["dhcp4"]}' \| socat - UNIX-CONNECT:/var/run/kea/kea4-ctrl-socket \| jq -r '.arguments.leases[] \| [."ip-address", ."hw-address", .hostname] \| @tsv'` |
| `show dhcp server statistics` | same socket, `"command":"statistic-get-all"` |
| `show dns forwarding statistics` | `unbound-control stats_noreset` |
| `reset dns forwarding cache` | `unbound-control flush_zone .` (everything) or `flush_zone linds.com.au` |
| `show firewall` | `nft list ruleset`; one chain: `nft list chain inet router input` |
| `show nat source rules` | `nft list chain inet router postrouting_nat` (`prerouting_nat` for port forwards) |
| UPnP / NAT-PMP mappings | `nft list table inet miniupnpd`; `cat /var/lib/miniupnpd/upnp.leases`; `journalctl -u miniupnpd` |
| mDNS reflector | `journalctl -u avahi-daemon`; `tcpdump -ni lan0.58 udp port 5353` (the router's repeats come from 10.0.58.1, on VLAN 52 from 10.0.52.1) |
| flowtable fast path | `conntrack -L \| grep -c OFFLOAD`; `nft list flowtable inet router ft` |
| live traffic (TUI) | `iftop -i wan0 -nP` (top flows), `bmon -p wan0,lan0` (per-NIC graphs), `iptraf-ng` (LAN stations, protocol breakdown), `vnstat -l -i wan0` live and `vnstat -d` history |
| `show conntrack table ipv4` | `conntrack -L`; count `conntrack -C`; NATed only `conntrack -L --src-nat` |
| `show ntp` | `chronyc tracking`, `chronyc sources` |
| `show lldp neighbors` | `lldpcli show neighbors` |
| `show log` | `journalctl -f`; per daemon `journalctl -u strongswan -u frr -u isc-kea-dhcp4-server -u wan-failover --since -1h` |
| `monitor traffic interface wan0` | `tcpdump -ni wan0` |
| IDS | `suricatasc -c uptime /var/run/suricata/suricata-command.socket`, `-c 'iface-stat wan0'`, `tail -f /var/log/suricata/eve.json \| jq -c 'select(.event_type=="alert")'` |
| `show system uptime` / `show version` | `uptime`, `uname -r`, `hostnamectl` |
| `restart dhcp server` etc. | `systemctl restart isc-kea-dhcp4-server` / `unbound` / `frr` / `strongswan` / `suricata` |
| `show configuration` | the files under `/etc` are the config; the role's `files/etc/` mirrors them |
