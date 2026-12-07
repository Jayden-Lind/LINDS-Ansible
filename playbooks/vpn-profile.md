# vpn-profile.yml

The playbook makes the VPN profile for Apple devices: one file,
`~/linds-vpn.mobileconfig`, on the computer that runs it. A person installs
the file on an iPhone, an iPad or a Mac to use the remote access at JD
(`LINDS_MOBILE_PQ` on `jd-router-01`).

## Before you start

- Run the command from the repository root. The vault password must be in
  `vault_password`.
- The device needs iOS 18, macOS 15, or later.

## Procedure

1. Run `ansible-playbook playbooks/vpn-profile.yml`.
2. To write the file to a different path, add `-e vpn_profile_dest=<path>`.
3. Send the file to the device and install it. See "Remote access: the
   post-quantum key and the VPN profile" in
   [roles/router/README.md](../roles/router/README.md).

## What it changes

- It writes the file. It does not connect to the router and changes nothing
  there.
- The values come from the role `router`: the server name and the profile
  name in `defaults/main.yml`, the CA certificates in
  `router_vpn_profile_cas` (`linds-CA` and `linds-CA-G2`), and the key
  `ipsec_mobile_ppk` in the vault.

## Safety

**CAUTION:** The file holds the post-quantum preshared key of the remote
access. Only the owner can read the file. Do not put it in a repository.

**NOTE:** The profile has no account name and no password. The device asks
for them when a person installs the profile.
