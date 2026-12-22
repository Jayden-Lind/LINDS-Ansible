# Rebuild the jump host

Use this page if `jd-jump-01` is lost. It is the VM 1112 on `jd-proxmox-02`,
and it runs the deploys of LINDS-Ansible and LINDS-Terraform.

Proxmox makes no backup of its disk. Terraform makes the VM again, and this
repository configures it. Only the files in the next section come from
nowhere else.

## Files to keep at a second place

Git ignores these files. Keep a copy of each one outside the jump host, for
example in a password manager.

| File | What uses it | If you do not have a copy |
| --- | --- | --- |
| `~/LINDS-Ansible/vault_password` | Ansible, for all vault files | Nobody can read the vault files. Make each secret again. |
| `~/.ssh/id_rsa` | SSH to the hosts. The cloud-init of the jump host and of the routers accepts this key. | Make a new key, and add it on the console of each host. |
| `~/LINDS-Terraform/proxmox/terraform.tfvars` | Terraform: the Proxmox account and the other secrets | Fill in `terraform.tfvars.example`. |
| `~/LINDS-Terraform/proxmox/backend.conf` | Terraform: the key for the state on `jd-s3-01` | Make a new key. See `bootstrap/README.md` of LINDS-Terraform. |
| `~/LINDS-Terraform/packer/packer_jd.pkrvars.hcl` | Packer, for a new template | Fill in `packer_jd.pkrvars.hcl.example`. |

The procedure makes all other files again: the `kubeconfig` and the
`talosconfig` (from the Terraform state), the keytab for the Windows servers,
the registration of the runner, and the state folders of the deploys.

**NOTE:** The timer `git-sync-repos` and its script in `~/.local/bin` are in
no repository. They only keep the clones in `~` current. No deploy uses them.

## Before you start

- You need a different computer that can reach `jd-proxmox-02` and
  `jd-s3-01`, with `git`, `terraform` and the files of the table.
- That computer must trust the internal CA, because Terraform checks the
  certificates of the Proxmox hosts. The certificate is
  `windows-state/ca/linds-CA.cer`.
- Until the runner is back, no merge deploys. After that, a run of
  LINDS-Deploy does the deploys that are late.

## Procedure

### Make the VM

1. If the old disk can still be read, copy the files of the table from it.
2. On the other computer, clone LINDS-Terraform. Put `terraform.tfvars` and
   `backend.conf` in `proxmox/`.
3. Make the VM again:

   **WARNING:** This command deletes the old VM and its disk.

   ```shell
   cd LINDS-Terraform/proxmox
   terraform init -backend-config=backend.conf
   terraform apply -target=proxmox_virtual_environment_vm.jd_jump \
     -replace=proxmox_virtual_environment_file.jump_cloud_config \
     -replace=proxmox_virtual_environment_vm.jd_jump
   ```

   The plan must replace these two resources and change nothing else.
4. Log in with `ssh -i <the key> jayden@jd-jump-01`. The VM gets its address
   from DHCP. If the name does not resolve, read the address in the Proxmox
   web interface (VM 1112, "Summary").
5. Run `cloud-init status --wait`. The cloud-init installs `git`, `jq`,
   `k9s` and Claude Code.

### Install the tools

6. Add the package sources of HashiCorp and Kubernetes. Use the minor
   version of the cluster in the second one:

   ```shell
   . /etc/os-release
   curl -fsSL https://apt.releases.hashicorp.com/gpg |
     sudo gpg --dearmor -o /etc/apt/keyrings/hashicorp.gpg
   echo "deb [signed-by=/etc/apt/keyrings/hashicorp.gpg] https://apt.releases.hashicorp.com $VERSION_CODENAME main" |
     sudo tee /etc/apt/sources.list.d/hashicorp.list
   curl -fsSL https://pkgs.k8s.io/core:/stable:/v1.37/deb/Release.key |
     sudo gpg --dearmor -o /etc/apt/keyrings/kubernetes.gpg
   echo "deb [signed-by=/etc/apt/keyrings/kubernetes.gpg] https://pkgs.k8s.io/core:/stable:/v1.37/deb/ /" |
     sudo tee /etc/apt/sources.list.d/kubernetes.list
   ```

7. Install the packages. The Windows playbooks need the Kerberos packages and
   the compiler, for `pykerberos`:

   ```shell
   sudo apt-get update
   sudo apt-get install -y terraform packer kubectl gh ansible ansible-lint \
     python3-venv python3-dev gcc krb5-user libkrb5-dev xorriso
   ```

   If the package asks for the Kerberos realm, type `LINDS.COM.AU`.

### Put the files and the clones back

8. Put `id_rsa` in `~/.ssh/` and give it the mode `0600`.
9. Log in to GitHub: `gh auth login`, then `gh auth setup-git`.
10. Clone the repositories:

    ```shell
    for r in LINDS-Ansible LINDS-Terraform LINDS-Kubernetes LINDS-Deploy; do
      gh repo clone "Jayden-Lind/$r" ~/"$r"
    done
    ```

11. Put the other files of the table in their places, with the mode `0600`.

### Configure the host

12. Apply the playbook of the jump host:

    ```shell
    cd ~/LINDS-Ansible
    ansible-galaxy collection install -r requirements.yml
    ansible-playbook playbooks/jump.yml
    ```

    It adds the internal CA, the hardening, the log forwarding and the audit
    rules. See [jump.md](../playbooks/jump.md).
13. Get the credentials of the cluster:

    ```shell
    cd ~/LINDS-Terraform/proxmox
    terraform init -backend-config=backend.conf
    umask 077 && mkdir -p ~/.kube ~/.talos
    terraform output -raw kubeconfig > ~/.kube/config
    terraform output -raw talosconfig > ~/.talos/config
    ```

### Start the deploys

14. Do the section "Install" of [deploy/README.md](../deploy/README.md), and
    the same section in `deploy/README.md` of LINDS-Terraform. Do not install
    the runner yet.
15. Make the keytab for the Windows servers. See "Windows" in
    [deploy/README.md](../deploy/README.md).
16. Do the section "Install the runner" of the README of LINDS-Deploy. In
    the settings of LINDS-Deploy, remove the old runner if it is still there.

The secret `DEPLOY_TOKEN` is at GitHub. Do not make it again.

### Start Claude Code

17. Run `claude`, then `/login`. Then run `claude-rc start`.

## What to check after

- `linds-ansible-deploy --dry-run` and `linds-tf-deploy --dry-run` find no
  change. The commands are in the `deploy/` folder of each clone in
  `~/.local/state/`.
- `kubectl get nodes` shows all nodes.
- `gh workflow run deploy.yaml -R Jayden-Lind/LINDS-Deploy -f repository=LINDS-Ansible`
  starts a run, and the run ends without an error.
- The logs of the host arrive in Loki: `{hostname="jd-jump-01"}`.
