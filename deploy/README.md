# deploy

Merging to `main` applies the playbooks in [`playbooks`](playbooks) to their
hosts. The workflow [`Deploy`](../.github/workflows/deploy.yaml) starts
[`linds-ansible-deploy`](linds-ansible-deploy) on `jd-jump-01`, through the
runner of the private repository LINDS-Deploy.

Before you merge, each pull request shows what the merge does: the same
workflow runs the same checks on the pull request and writes the result on
it. See [Previews of pull requests](#previews-of-pull-requests).

## What it does

For a new commit on `main`, the deploy does these steps for each entry in
`playbooks`, in order:

1. It finds the files that changed since the commit that it last applied to
   the hosts of the entry. If the playbook uses none of these files, it goes
   to the next entry.
2. It runs the playbook with `--check --diff`. If the check shows no change,
   it records the commit and goes to the next entry.
3. If the check shows that a task would reboot a host, it stops.
4. It runs the check again, from the commit that it applied last. If this
   check shows a change, the hosts do not agree with the last deploy: a
   person changed them outside the repository, or a service stopped. The
   deploy stops, so that it does not undo a change of a person.
5. It applies the playbook.

After each entry, it sets the commit status `deploy/<name>` on GitHub. If an
entry stops or fails, Alertmanager sends the alert `LindsAnsibleDeployFailed`
to Discord. A later success of the entry resolves the alert. If a commit
changes no file that a playbook uses, the status is `deploy/ansible`.

These are the files that a playbook uses:

- The playbook, the files of its roles, and the files of the roles that
  those roles use.
- The inventory files of its hosts and of the groups of its hosts.
- `ansible.cfg`, `requirements.yml` and `requirements.txt`.
- Any other file that the playbook or its roles name, for example
  `windows-state/`.

Markdown files, `docs/` and `deploy/` change no host.

The deploy installs Ansible and the collections that `requirements.txt` and
`requirements.yml` of the commit pin. It keeps them in its state folder. A
merged Renovate update is used from the next deploy.

## What it does not do

- **Reboot a host.** Apply a change that reboots by hand, for example a
  changed `.link` file on the router.
- **Undo a change that a person made on a host.** If a host has a change from
  outside the repository, the deploy stops for each merge that changes that
  playbook. When the change is merged, the hosts match again and the deploy
  continues.
- **Run the other playbooks.** The playbooks in `playbooks/windows/` make or
  remove servers, or ask for input. A renewal by `certificates.yml` looks like
  drift to the deploy. Run them by hand.
- **Run during a Talos deploy.** If `linds-tf-deploy` runs, the deploy
  waits. The workflow of LINDS-Deploy tries again each minute, for one hour.
- **Run at the same time as a playbook that a person runs.** If an
  `ansible-playbook` process runs on `jd-jump-01`, the deploy waits in the
  same way.

**CAUTION:** The deploy cannot see a playbook that runs on a different
computer, or a job that is between two playbooks. Before you build, replace
or retire a Windows server, pause the entry `windows`:

```shell
touch ~/.local/state/linds-ansible-deploy/paused.windows
```

When you are done, remove the file and run `linds-ansible-deploy --retry`.
For work on other hosts, pause their entry the same way, or pause all entries
with the file `paused`.

## Windows

`windows.yml` uses Kerberos. The deploy gets a ticket in one of two ways:

- If the file `~/.local/state/linds-ansible-deploy/windows.keytab` exists, the
  deploy gets a ticket of its own with it, for each run. This is the usual
  way. The ticket does not go away after a restart of `jd-jump-01`.
- If not, it uses the ticket of the person on `jd-jump-01`
  (`kinit -f Administrator@LINDS.COM.AU`). It renews that ticket if it can.
  That ticket stops after 10 hours, and a restart removes it.

If there is no ticket, the deploy does not apply `windows.yml`, and it sets
the status to failure. When a ticket exists again, the next run tries again.

### The account of the deploy

The keytab holds the key of the domain account `svc-ansible-deploy`. The role
`windows_directory` makes the account from
`inventory/group_vars/windows/directory.vault.yml`:

- It is in the same administrator groups as `Administrator`, because
  `windows.yml` changes the domain and the forest.
- It is in the group `Service Accounts`, so it can only log on over the
  network.
- Its password does not expire. The password is in
  `windows_directory_initial_passwords` in the same file.

**WARNING:** The keytab is the key of a domain administrator. Keep its mode
at `0600`. Do not copy it to a different computer.

To make the keytab:

1. Run `ktutil`.
2. Type
   `addent -password -p svc-ansible-deploy@LINDS.COM.AU -k 1 -e aes256-cts-hmac-sha1-96 -f`.
3. Type the password of the account.
4. Type `wkt /home/jayden/.local/state/linds-ansible-deploy/windows.keytab`,
   then `quit`.
5. Run `chmod 600 ~/.local/state/linds-ansible-deploy/windows.keytab`.
6. Run `linds-ansible-deploy --retry`.

To change the password:

1. Set the new password of the account in the domain.
2. Put the new password in `windows_directory_initial_passwords`.
3. Remove the keytab, then make it again.

To stop the access of the deploy, disable the account in the domain and
remove the keytab.

**NOTE:** A check of `windows.yml` takes about 20 minutes. A merge that
changes nothing on the servers needs one check. A merge that changes
something takes about 70 minutes: two checks, then the apply, which does one
server at a time and takes about 30 minutes.

## Why the runner is in a private repository

The playbooks must run inside the network. The hosts are only reachable from
the LAN. So the deploy runs on a GitHub Actions runner on `jd-jump-01`.

This repository is public. On a public repository, a pull request from a fork
can ask for a self-hosted runner, and each job log is public. So the runner
belongs to the private repository LINDS-Deploy, and the workflow `Deploy` of
this repository only starts a workflow there. The token for that is a secret
of the environment `deploy`, which only the branch `main` can use. The
workflow of LINDS-Deploy always deploys `main`. The SSH keys, the vault
password and the keytab stay on `jd-jump-01`. See the README of LINDS-Deploy.

LINDS-Deploy also starts a run by itself a few times each day. That run does
a deploy that an earlier run did not do. GitHub can start it some hours late.

## Previews of pull requests

When a pull request or `main` changes, `linds-ansible-deploy --previews` looks
at the open pull requests. It previews a pull request from a branch of this repository. It
never previews a pull request from a fork.

For each pull request, it does these steps:

1. It gets the commit that GitHub makes for a merge into `main`. If the pull
   request has a conflict with `main`, it sets the status
   `preview/ansible` to error and stops.
2. It finds the entries of `deploy/playbooks` whose files the pull request
   changes, with the same rules as the deploy.
3. It runs the playbook of each of these entries with `--check --diff`, on
   the merge commit.
4. It sets the commit status `preview/<name>` for each entry: what a merge
   applies, "No change", or why the deploy would stop.
5. It writes one comment on the pull request with a table of the entries. A
   later preview changes the same comment.

The preview runs again when the pull request or `main` changes. It names
hosts and tasks only. The repository is public, and the output of `--diff`
can hold secrets, so that output stays in `logs/` on `jd-jump-01`.

A pull request that changes `windows.yml` needs a Kerberos ticket, as the
deploy does. If there is no ticket, the status of `windows` is pending. When
a ticket exists, the next run checks it.

**NOTE:** A preview runs the code of the pull request in check mode. A task
with `check_mode: false` runs for real. Previews run only for branches of
this repository, so only code that you or Renovate push runs.

## Install

1. Install the runner. See the README of LINDS-Deploy.
2. On `jd-jump-01`, as `jayden`, make the clone and install the two units:

   ```shell
   git clone https://github.com/Jayden-Lind/LINDS-Ansible.git ~/.local/state/linds-ansible-deploy/repo
   mkdir -p ~/.config/systemd/user
   cp ~/.local/state/linds-ansible-deploy/repo/deploy/systemd/linds-ansible-{deploy,preview}.service ~/.config/systemd/user/
   systemctl --user daemon-reload
   ```

3. Read what a deploy would do:
   `~/.local/state/linds-ansible-deploy/repo/deploy/linds-ansible-deploy --dry-run`
4. Put the secret `DEPLOY_TOKEN` in the environment `deploy` of this
   repository. See the README of LINDS-Deploy.

The deploy and the previews use the same lock. One waits while the other
runs.

The vault password comes from `~/LINDS-Ansible/vault_password`. To use a
different file, set `LINDS_ANSIBLE_DEPLOY_VAULT_PASSWORD` in the service.

The first deploy records each entry whose hosts match `main`. For an entry
whose hosts do not match, the status is failure. Apply that playbook by hand,
then run `linds-ansible-deploy --retry`.

## Use it

The commands are in `~/.local/state/linds-ansible-deploy/repo/deploy/`.

| To | Do this |
| --- | --- |
| Deploy now | `gh workflow run deploy.yaml -R Jayden-Lind/LINDS-Deploy -f repository=LINDS-Ansible`, or `systemctl --user start linds-ansible-deploy.service` on `jd-jump-01` |
| See what a deploy would do | `linds-ansible-deploy --dry-run`. It changes nothing. |
| See what a branch would do | `linds-ansible-deploy --dry-run --ref <branch>` |
| Try a failed entry again | `linds-ansible-deploy --retry`, optionally with `--only <name>` |
| Pause the deploy | `touch ~/.local/state/linds-ansible-deploy/paused`. Remove the file to continue. |
| Pause one entry, for example `windows` | `touch ~/.local/state/linds-ansible-deploy/paused.windows`. Its commit status is pending. Remove the file, then run `--retry`. |
| Preview the pull requests now | `systemctl --user start linds-ansible-preview.service` |
| Preview all pull requests again | `linds-ansible-deploy --previews --retry` |
| Read the log | `journalctl --user -t linds-ansible-deploy` |
| Read the log of the previews | `journalctl --user -t linds-ansible-preview` |
| Read the output of a run | `~/.local/state/linds-ansible-deploy/logs/`, kept for 30 days |

## The state folder

`~/.local/state/linds-ansible-deploy/` contains:

| File | Contents |
| --- | --- |
| `repo/` | The clone. Each run starts the script from it. |
| `previous/` | A worktree for the check from the commit that the deploy applied last |
| `dry-run/` | A worktree for `--dry-run` |
| `preview/` | A worktree for the previews of pull requests |
| `previews.json` | For each open pull request: the merge commit that it previewed, and the result |
| `env/` | The Ansible environments, one for each set of requirements |
| `logs/` | The output of each run of a playbook, and its summary |
| `seen.json` | The last commit of `main` that the deploy did |
| `deployed.json` | For each entry: the commit that its hosts match |
| `failed.json` | For each entry that stopped or failed: the commit and why |
| `lock` | The lock that the deploy and the previews share |
| `paused` | If it exists, the deploy does nothing |
| `paused.<name>` | If it exists, the deploy does not apply that entry |
| `windows.keytab` | The keytab of `svc-ansible-deploy` for the Windows playbooks. See [Windows](#windows). |
| `krb5cc` | The Kerberos ticket that the deploy gets with the keytab |

## If it fails

- **"differ from ..., and there is no earlier deploy"**: the hosts did not
  match `main` when the deploy saw the entry first. Apply the playbook by
  hand, then run `--retry`.
- **"have changes that are not in ..."**: the hosts in the message do not
  agree with the last deploy. Usually a person changed them outside the
  repository: merge that change, or apply `main` by hand. A service that
  stopped by itself gives the same message for its start task: find the
  cause, then start the service. Then run `--retry`.
- **"the change reboots ..."**: apply the playbook by hand at a good time.
  Then run `--retry`.
- **"no Kerberos ticket"**: the keytab is not there. Make it again (see
  [Windows](#windows)), or run `kinit -f Administrator@LINDS.COM.AU` on
  `jd-jump-01`. The next run tries again.
- **"kinit -f -k failed"**: the keytab does not match the account. Make sure
  that the account is enabled, then make the keytab again and run `--retry`.
- **"ansible-galaxy ... failed"** or **"pip install ... failed"**: a download
  for the Ansible environment failed. The deploy tries each download four
  times, and the next run tries again. To try now, run `--retry`.
- **"cannot connect to ..."**: the host does not answer. If it stops in the
  middle of a run, the run stops about 5 minutes later, and the deploy of the
  other hosts continues. When the host is back, run `--retry`.
- **"the apply failed"**: read the output in `logs/`. Fix the cause, then run
  `--retry`.
