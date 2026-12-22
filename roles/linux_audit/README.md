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
4. Gives the records to syslog. See "Where the records go".
5. Sets the size of the audit log on the host in `/etc/audit/auditd.conf`.
6. If `linux_audit_log_commands` is true: adds the rules that record each
   program that a login session starts, and installs
   `/usr/local/sbin/linds-audit-commands` as a plugin of `auditd`
   (`/etc/audit/plugins.d/linds-commands.conf`). See "The commands".
7. Starts `auditd` and enables `auditd` and `audit-rules` at boot.
8. If `linux_audit_load_again_after` has the name of a service: installs and
   enables `linds-audit-rules.service`. See "Watched files that appear late".

The role does not change the rules of the package in
`/etc/audit/rules.d/audit.rules`. In `/etc/audit/auditd.conf` it changes only
`max_log_file` and `num_logs`.

### Where the records go

```
 kernel ── auditd ── /var/log/audit/audit.log   (on the host, all records)
              │
              │  plugin linds-audit-commands
              │    ├─ a record of a program start: not to syslog
              │    ├─ a command that a person typed: one line, "audit-commands"
              │    └─ all other records: to the plugin audisp-syslog
              ▼
           syslog ── the journal of the host
              │
           rsyslog ── Alloy in the cluster ── Loki
                        {job="syslog", appname="audisp-syslog"}    the records
                        {job="syslog", appname="audit-commands"}   the commands
```

Without `linux_audit_log_commands`, `auditd` starts `audisp-syslog` directly
(`active = yes` in `/etc/audit/plugins.d/syslog.conf`), and the host has no
`linds-audit-commands`.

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

### Watched files that appear late

At boot, `audit-rules.service` loads the rules before most services start.
`auditd` requires it: if the load fails, `auditd` does not start. By default
the load fails if one watched path has no directory yet.

On a Proxmox host, `pve-cluster.service` mounts `/etc/pve` later in the boot.
`linux_audit_load_again_after` has the name of this service. With it, the role
does two things:

- It writes `-i` in the rules file. The load then continues after a rule that
  the kernel refuses, and `auditd` starts with the other rules.
- It installs `linds-audit-rules.service`. This unit loads all the rules again
  after each start of the service. It fails if a rule is still not there.

The kernel removes the rules of a file system that goes away. A restart of
`pve-cluster` does this too. The unit then loads the rules again.

### The commands

With `linux_audit_log_commands`, the kernel records each program that a
login session starts. A login session is an SSH login, a console login, and
all that starts from it, also through `sudo`. Ansible logs in too. A daemon,
a systemd timer and the kernel have no login session, and their programs
make no record.

Almost all these records are not commands of a person. One Ansible run
starts thousands of programs, and one `apt upgrade` that a person typed
starts thousands more. Thus the records stay in `/var/log/audit/audit.log`
on the host, and syslog gets one line for each command that a person typed:

```
audit-commands: user=admin as=root tty=pts0 ses=12 pid=4711 cmd=systemctl restart frr
```

| Field | What it tells |
| --- | --- |
| `user` | The user that logged in. It stays the same through `sudo` and `su`. |
| `as` | The user that the command runs as |
| `tty` | The terminal |
| `ses` | The number of the login session |
| `pid` | The process |
| `cmd` | The command line. An argument with a space or a special character is in quotes. |

`linds-audit-commands` writes a line if the two conditions that follow are
true:

- The program has a terminal.
- Its parent is a shell that reads its commands from the terminal (`-bash`,
  `bash -i`), or its parent is the SSH server or `login`. A program that a
  script, `sh -c` or a different program starts makes no line.

The lines do not show all that a person does:

- A command that is a part of the shell (`cd`, `echo`, `export`) starts no
  program and makes no line.
- A pipeline makes one line for each program. An alias shows as the command
  that it starts (`ls --color=auto`).
- A command without a terminal (`ssh host command`, Ansible, a cron job)
  makes no line.
- A shell runs its startup files when it starts. The program writes no line
  for what a shell starts in its first half second.
- The kernel rule records only a program that started (`success=1`).

**CAUTION:** Someone who knows these limits can keep a command out of the
lines. The audit log on the host has each program start, with its arguments:
`sudo ausearch -k exec -i`. The log has `linux_audit_max_log_file_mb` ×
`linux_audit_num_logs` MB (256 MB), and `auditd` removes the oldest file. On
the jump host this is approximately one day of records.

In the audit log, each program start has a `SYSCALL` record with
`key="exec"` (who, the terminal, the session, the process and its parent),
an `EXECVE` record (the arguments) and `PATH` records. auditd does not keep
the `PROCTITLE` record on these hosts: the `EXECVE` record has the same
command, in more detail.

The Grafana dashboard "Commands" (folder Security) shows the lines:
LINDS-Kubernetes `monitoring/security/`.

**CAUTION:** The command lines go to Loki, which keeps them for 30 days. Do
not give a password or a token as an argument of a command.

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
| `exec` | With `linux_audit_log_commands`: a login session started a program. These records stay on the host. |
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
| `linux_audit_load_again_after` | `""` | The systemd service that mounts a directory with watched files, if `auditd` starts before it at boot. `inventory/group_vars/hypervisors.yml` sets `pve-cluster.service`. |
| `linux_audit_log_commands` | `true` | Record each program that a login session of a user (UID 1000 and up) starts, and write a syslog line for each command that a person typed. To stop it for one host, set it to `false` in `inventory/host_vars/<host>/`. |
| `linux_audit_log_root_commands` | `false` | Record the login sessions of `root` too. For a host where `root` logs in directly: `inventory/group_vars/hypervisors.yml` sets it for the Proxmox hosts. cron gives its jobs a login session of `root` there, so the jobs of the cron of `root` make records too. |
| `linux_audit_commands_key` | `exec` | The key of the rules on program starts. |
| `linux_audit_max_log_file_mb` | 8, or 32 with commands | The size of one file of the audit log on the host, in MB. |
| `linux_audit_num_logs` | 5, or 8 with commands | The number of files. auditd removes the oldest one. With the defaults the log is 40 MB at most, or 256 MB with commands. |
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
sudo ausearch -ts today -k exec -i   # each program start, with its arguments
sudo journalctl -t audit-commands   # the commands that a person typed
```

To see them in Loki:

```logql
{job="syslog", appname="audisp-syslog"} |= `key="sudoers"`
{job="syslog", appname="audit-commands"}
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

- `ausearch` and `aureport` read the standard input if it is not a terminal.
  Over SSH without a terminal, add `--input-logs`, or the command waits.
- `linds-audit-commands` gives the records to `audisp-syslog`. If one of
  the two programs ends, the other ends too, and `auditd` starts them again
  (`max_restarts` in `/etc/audit/auditd.conf`: 10 times). After that, no
  record gets to syslog until `auditd` restarts.
- The role does not use the filter of the package (`audisp-filter`). In
  audit 4.0.2 (Debian 13), it writes the last record of an event in the
  place of each record of the event.
- When `auditd` runs, the kernel gives the AppArmor messages to `auditd`
  and not to the kernel log. They get to Loki through the plugin, as
  `type=AVC` lines with `appname="audisp-syslog"`.
- The TrueNAS host has its own `auditd` configuration. The Talos nodes have
  no package manager. The role is not for them.
- A container (LXC) cannot have its own rules. The rules of the Proxmox host
  record the kernel modules, but not the files in the container.
