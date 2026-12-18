# windows_logs

The role installs Grafana Alloy on a Windows server. Alloy sends the event logs
of the server to Loki, and Grafana shows them.

## What it does

1. It finds which logs of `windows_logs_channels` the server has.
2. If the installed Alloy is not `windows_logs_alloy_version`, it downloads the
   installer from GitHub, checks its SHA-256 and runs it.
3. It sets the arguments of the `Alloy` service. Alloy sends no usage reports
   to Grafana Labs and has no profiling endpoint.
4. It writes `C:\Program Files\GrafanaLabs\Alloy\config.alloy`. Alloy reads
   each log and sends each event as one JSON line to `windows_logs_push_url`.
5. It starts the `Alloy` service and sets it to start at boot (delayed start).
6. It adds the event source `LINDS-Heartbeat` to the Application log, and
   makes the scheduled task `log-heartbeat`. The task writes one event every
   `windows_logs_heartbeat_minutes` minutes. See "The heartbeat".

7. It makes the scheduled task `log-watchdog`. The task restarts the `Alloy`
   service when Alloy cannot read an event log. See "The watchdog".

If the version, the arguments or the configuration change, the role restarts
the service.

## Where the logs go

The Alloy in the cluster receives the events on `172.16.1.23` port 3100 and
sends them to Loki (LINDS-Kubernetes `applications/monitoring-loki.yaml`).
Each event has these labels:

| Label | Value |
| --- | --- |
| `job` | `windows` |
| `hostname` | The short name of the server, for example `jd-dc-01`. |
| `channel` | The log, for example `System` or `Directory Service`. |
| `level` | `critical`, `error`, `warning`, `info` or `debug`. |

The provider (`source`) and the event ID (`event_id`) are structured metadata.

To see the events, open the Grafana dashboard **Logs / Windows** (folder
Logs). In Explore, use queries like these:

- `{job="windows", level=~"critical|error"}`
- `{job="windows", hostname="linds-dc"} | event_id="4625"`

## The heartbeat

The alert `LogSourceSilent` (LINDS-Kubernetes
`monitoring/security/rules.yaml`) fires when a server sends no line for
2 hours. Then the alerts on its logs cannot fire. A quiet server can have no
events for longer than 2 hours, so the role gives each server a heartbeat:

- The scheduled task `log-heartbeat` runs as SYSTEM every
  `windows_logs_heartbeat_minutes` minutes.
- It writes event 1 of source `LINDS-Heartbeat` to the Application log.
- Alloy sends the event to Loki like all other events.

To see the heartbeats of a server:
`{job="windows", hostname="jd-fs-01", channel="Application"} | source="LINDS-Heartbeat"`

If the heartbeats stop, look at these items on the server, in this sequence:

1. The task: `Get-ScheduledTaskInfo -TaskName log-heartbeat`.
2. The event: `Get-WinEvent -FilterHashtable @{LogName='Application'; ProviderName='LINDS-Heartbeat'} -MaxEvents 1`.
3. The `Alloy` service.

## The watchdog

An update of the Defender platform (KB4052623) registers the log
`Microsoft-Windows-Windows Defender/Operational` again. Alloy then holds a
handle that is not valid. It writes this error to the Application log each
3 seconds, and it sends no event of that log until the service restarts:

`component_id=loki.source.windowsevent.microsoft_windows_windows_defender_operational err="The specified channel could not be found."`

This occurred on all four servers on 2026-12-14 and 2026-12-15. The alert
`WindowsLogChannelUnreadable` (LINDS-Kubernetes
`monitoring/security/rules.yaml`) fires after 10 minutes of these errors.

The scheduled task `log-watchdog` repairs this condition:

- It runs as SYSTEM every `windows_logs_watchdog_minutes` minutes.
- It counts the errors of source `Alloy` that name `loki.source.windowsevent`
  in the last 10 minutes.
- If there are 20 or more, it restarts the `Alloy` service and writes event 2
  of source `LINDS-Heartbeat` (a warning) to the Application log.
- It restarts the service one time in 6 hours at most. If the errors continue
  after a restart, the alert fires, and a person must find the cause.

To see the restarts of a server:
`{job="windows", hostname="jd-fs-01", channel="Application"} | source="LINDS-Heartbeat" | event_id="2"`

**NOTE:** Alloy sends the events of a log from the time when it opens the
log. The events that Defender wrote between the update and the restart stay
only on the server.

## Requirements

- The server can connect to `github.com` with HTTPS.
- The server can connect to `172.16.1.23` port 3100.

## Variables

| Variable | Default | Description |
| --- | --- | --- |
| `windows_logs_alloy_version` | `v1.21.2` | The Alloy release, as its GitHub tag. |
| `windows_logs_alloy_installer_sha256` | (the digest of the release) | The SHA-256 of `alloy-installer-windows-amd64.exe`. |
| `windows_logs_push_url` | `http://172.16.1.23:3100/loki/api/v1/push` | The Loki push API of the Alloy in the cluster. |
| `windows_logs_channels` | See `defaults/main.yml` | The logs to send. `query` is an XPath filter. Without it, Alloy sends every event of the log. |
| `windows_logs_heartbeat_minutes` | `30` | The interval of the heartbeat event, in minutes. Keep it much shorter than 2 hours. |
| `windows_logs_watchdog_minutes` | `5` | The interval of the watchdog task, in minutes. Keep it shorter than 10 minutes. |

The role sends all events of these logs: `Application`, `System`,
`Directory Service`, `DNS Server`, `DFS Replication` and
`Active Directory Web Services`. From `Security` it sends only the failures
and the changes to accounts, groups, the audit policy and the log. It also
sends the events that the alert rules on attacks read (LINDS-Kubernetes
`monitoring/core/windows-security-alerts.yaml`): Kerberos tickets without
pre-authentication (4768) or in RC4 or DES (4769), and the use of an extended
right on a directory object (4662, access mask `0x100`), which includes
replication. If you change the query, keep these events in it, or the rules
cannot see the attacks. From the Defender log it sends only errors, warnings
and the actions on threats.

## How to use it

`playbooks/windows.yml` applies the role to each server in `windows_managed`
(tag `logs`):

```shell
ansible-playbook playbooks/windows.yml --tags logs
```

To upgrade Alloy, do these steps:

1. Get the digest of the installer of the new release:

   ```shell
   gh api repos/grafana/alloy/releases/tags/<tag> --jq '.assets[] | select(.name == "alloy-installer-windows-amd64.exe") | .digest'
   ```

2. Set `windows_logs_alloy_version` and `windows_logs_alloy_installer_sha256`
   together.
3. Run the playbook.

## Safety

**NOTE:** Alloy sends only the events that occur after it starts. The events
from before the installation stay only on the server.

**NOTE:** If the cluster does not receive the events, Alloy tries again until
it does. When its queue is full, it stops reading. The events then wait in the
event log, which keeps several days of events.

**NOTE:** Alloy writes its own warnings and errors to the `Application` log,
with the source `Alloy`.

## Known problems

- If you add a log to `windows_logs_channels`, Alloy sends the events of that
  log from the next restart of Alloy only.
