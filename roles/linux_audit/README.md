# linux_audit

The role installs `auditd` on a Debian or Ubuntu host and records each
change to the files that control logins, root access and automatic starts.

## What it does

1. Installs the package `auditd`.
2. Writes `/etc/audit/rules.d/linds.rules` and loads it with
   `augenrules --load`. The file has three parts:
   - The record types that `auditd` does not keep
     (`linux_audit_excluded_types`).
   - One watch for each file and directory in `linux_audit_watches` and
     `linux_audit_extra_watches`. A watch records a write and a change of
     attributes.
   - One rule that records a kernel module that a logged-in user loads or
     removes.
3. Adds a watch for `authorized_keys` and `authorized_keys2` of `root` and
   of each user below `/home` that has a `.ssh` directory.
4. Sets `active = yes` in `/etc/audit/plugins.d/syslog.conf` and restarts
   `auditd`. The plugin gives each record to syslog.
5. Starts `auditd` and enables `auditd` and `audit-rules` at boot.

The role does not change the rules of the package in
`/etc/audit/rules.d/audit.rules`, and it does not change
`/etc/audit/auditd.conf`.

### Where the records go

```
 kernel ── auditd ── /var/log/audit/audit.log   (on the host, 5 files of 8 MB)
              │   plugin audisp-syslog
              ▼
           rsyslog ── Alloy in the cluster ── Loki
                        {job="syslog", appname="audisp-syslog"}
```

Each change makes three or more lines with the same number in
`msg=audit(<time>:<number>)`:

| Line | What it tells |
| --- | --- |
| `type=SYSCALL` | The key of the rule (`key="sudoers"`), the program (`exe=`), the user (`uid=`) and the user that logged in (`auid=`, `AUID=`) |
| `type=PATH` | The file (`name=`) |
| `type=PROCTITLE` | The command line, in hexadecimal |

`auid` is the user that started the login session. It stays the same through
`sudo`. A daemon, for example the package manager of an automatic upgrade,
has no login session: `auid=4294967295` and `AUID="unset"`.

### The keys

| Key | What changed |
| --- | --- |
| `identity` | `/etc/passwd`, `/etc/shadow`, `/etc/group`, `/etc/gshadow` |
| `sudoers` | `/etc/sudoers`, `/etc/sudoers.d` |
| `ssh-keys` | An `authorized_keys` file |
| `sshd-config` | `/etc/ssh/sshd_config`, `/etc/ssh/sshd_config.d` |
| `pam` | `/etc/pam.d` |
| `cron` | `/etc/crontab`, the `/etc/cron.*` directories, `/var/spool/cron` |
| `systemd-units` | `/etc/systemd/system` |
| `audit-config` | `/etc/audit` |
| `log-forwarding` | `/etc/rsyslog.conf`, `/etc/rsyslog.d` |
| `kernel-modules` | A logged-in user loaded or removed a kernel module |
| `pve-access` | Proxmox hosts only: the users, passwords, API tokens and second factors in `/etc/pve` |

The alerts that read the keys are in LINDS-Kubernetes,
`monitoring/security/rules.yaml`. If you add a key here, add it there.

## Requirements

- Debian 13 or Ubuntu 26.04, with `apt`.
- The host sends its syslog to Alloy: `tasks/syslog.yml` of the role
  `common`, the role `proxmox_base` or the role `router`. Without it, the
  records stay on the host.
- The play uses `become: true`, or connects as `root`.

## Variables

| Variable | Default | Description |
| --- | --- | --- |
| `linux_audit_excluded_types` | 24 record types | The record types that `auditd` does not keep. See `defaults/main.yml` for the reason. |
| `linux_audit_watches` | See `defaults/main.yml` | The watches of all hosts. Each item has a `key` and a list of `paths`. |
| `linux_audit_extra_watches` | `[]` | More watches for one host or one group, in the same form. `inventory/group_vars/hypervisors.yml` sets the files of Proxmox. |
| `linux_audit_ssh_keys_key` | `ssh-keys` | The key of the watches on the `authorized_keys` files. |
| `linux_audit_kernel_modules_key` | `kernel-modules` | The key of the rule on kernel modules. |

The role makes the rule from the path:

- A directory gets a watch on all that is below it.
- A file gets a watch on the file.
- A path that does not exist gets the watch of a file, if its directory
  exists. The watch records the moment that someone makes the path.
- If the directory does not exist, the role leaves the path out.

## How to use it

These playbooks apply the role:

| Playbook | Hosts | Tag |
| --- | --- | --- |
| [hypervisor](../../playbooks/hypervisor.md) | The Proxmox hosts | `linux_audit` |
| [router](../../playbooks/router.md) | The routers | `linux_audit` |
| [media](../../playbooks/media.md) | The Plex host and the qBittorrent hosts | None |
| [jump](../../playbooks/jump.md) | The jump host | `audit` |

To see the records on a host:

```shell
sudo auditctl -l                    # the rules that the kernel has
sudo ausearch -k sudoers -i         # the records of one key
sudo ausearch -ts today -k ssh-keys -i
```

To see them in Loki:

```logql
{job="syslog", appname="audisp-syslog"} |= `key="sudoers"`
```

## Safety

**NOTE:** The role does not make the rules immutable (`-e 2`). A change to
the rules applies immediately, without a restart of the host. A change to
`/etc/audit` makes a record with the key `audit-config`.

**NOTE:** A run that changes the rules makes one `CONFIG_CHANGE` record for
each rule. This is usual after a merge that changes the role.

**CAUTION:** Do not add a rule on a system call that all programs use
(`execve`, `open`, `connect`) without a filter. On a router, each record
costs CPU time in the path of the packets, and the logs go to Loki.

## Known problems

- When `auditd` runs, the kernel gives the AppArmor messages to `auditd`
  and not to the kernel log. They get to Loki through the plugin, as
  `type=AVC` lines with `appname="audisp-syslog"`.
- The TrueNAS host has its own `auditd` configuration. The Talos nodes have
  no package manager. The role is not for them.
- A container (LXC) cannot have its own rules. The rules of the Proxmox host
  record the kernel modules, but not the files in the container.
