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

1. Run `ansible-playbook playbooks/vpn-profile.yml`. The file is
   `~/linds-vpn.mobileconfig`. The device asks for the account name and the
   password when a person installs it.
2. To put an account into the profile, add `-e vpn_profile_user=<account>`.
   The account is one of `ipsec_users` in the vault. The file is
   `~/linds-vpn-<account>.mobileconfig`, and the device does not ask for the
   name or the password.
3. To write the file to a different path, add `-e vpn_profile_dest=<path>`.
4. Send the file to the device and install it. See "Remote access: the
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

**CAUTION:** A file for one account (`vpn_profile_user`) also holds the
password of that account. Give it only to the person who has the account,
and remove the file after the device has the profile.
