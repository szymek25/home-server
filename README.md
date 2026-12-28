# Home photo server

## Prepare Disk A

The inventory identifies the VM. `host_vars/vm.yml` contains its Disk A
connection path and expected size range. The path identifies a VirtualBox
connection slot, not the disk itself: recheck it whenever the VM's disks
or connections change. Use the appropriate identifier and size for bare metal.

`prepare_disk_a.yml` creates one GPT partition and an ext4 filesystem, then
prints its UUID. It does not mount the filesystem or edit `/etc/fstab`.
It refuses unexpected layouts and signatures, and does not reformat an
existing ext4 filesystem. Formatting destroys data; verify the target disk
before every run. Disk A and Disk B use the shared tasks in
`tasks/prepare_disk.yml`.

On the VM, inspect the disks and the configured connection path:

```sh
lsblk -o NAME,SIZE,TYPE,FSTYPE,UUID,MOUNTPOINTS
ls -l /dev/disk/by-path/
```

On the Mac, check the playbook syntax without changing the VM:

```sh
ansible-playbook -i inventory.yml prepare_disk_a.yml --limit vm --syntax-check
```

After confirming the target and reviewing the playbook, run it from this
directory. Ansible will ask for the VM user's sudo password:

```sh
ansible-playbook -i inventory.yml prepare_disk_a.yml --limit vm --ask-become-pass -e disk_a_confirm_changes=true
```

Finally, on the VM, inspect the resulting filesystem and UUID:

```sh
lsblk -f
```

## Mount Disk A

Set `disk_a_uuid` in the host's `host_vars` file to the verified ext4
filesystem UUID. The shared mount point is set in `group_vars/photo_servers.yml`.
`mount_disk_a.yml` checks the filesystem and mount point, adds a UUID-based
entry to `/etc/fstab`, and mounts it.

The `nofail` option allows normal boot to continue if the disk is unavailable.
Until a service is explicitly configured to require this mount, it must not
write to the mount point: otherwise files could be written to the OS disk when
Disk A is absent. Add and test those safeguards before deploying services.

On the Mac, check the playbook syntax:

```sh
ansible-playbook -i inventory.yml mount_disk_a.yml --limit vm --syntax-check
```

After reviewing the playbook, apply it to the VM:

```sh
ansible-playbook -i inventory.yml mount_disk_a.yml --limit vm --ask-become-pass
```

On the VM, verify the mounted filesystem and its `/etc/fstab` entry:

```sh
findmnt --mountpoint /mnt/disk_a
findmnt --fstab --mountpoint /mnt/disk_a
```

## Create photo directories

`create_photo_directories.yml` verifies that the expected Disk A filesystem
is mounted, then creates the incoming Takeout, photo vault, and Immich
directories. Subdirectories under `photo_vault/external` can be added later.
New directories are root-owned with mode `0755`; existing permissions are preserved.
Samba and Immich access permissions will be configured when those services
are set up.

On the Mac, check syntax and apply the playbook:

```sh
ansible-playbook -i inventory.yml create_photo_directories.yml --limit vm --syntax-check
ansible-playbook -i inventory.yml create_photo_directories.yml --limit vm --ask-become-pass
```

On the VM, inspect the directories:

```sh
sudo find /mnt/disk_a -maxdepth 3 -type d
```

## Configure the firewall

`configure_firewall.yml` allows inbound SSH (TCP 22) and SMB (TCP 445)
from the configured local IPv4 subnet on the LAN interface and through
`tailscale0`. Other incoming traffic is denied. The LAN settings are in
`host_vars/vm.yml`; verify them for each host. The Tailscale rules can be
added before Tailscale is installed, but won't provide access until it is
connected. LAN IPv6 access is not included.

Enabling a firewall can interrupt remote access. Before applying the
playbook, confirm that your current SSH client is in the configured LAN
subnet, that the interface and SSH port are correct, and that VM or
physical console access is available. If additional incoming services
already exist, allow them first.

On the Mac:

```sh
ansible-playbook -i inventory.yml configure_firewall.yml --limit vm --syntax-check
ansible-playbook -i inventory.yml configure_firewall.yml --limit vm --ask-become-pass
```

Keep the existing SSH session open, then establish a new SSH session and
inspect the rules on the VM:

```sh
sudo ufw status verbose
```

## Configure Samba

First configure and review the firewall. `configure_samba.yml` requires an
active UFW firewall with a default deny-incoming policy, but this check does
not detect overly broad allow rules. Review the full UFW rule list.

The playbook configures three authenticated shares:

* `incoming_takeout`: writable.
* `external`: writable and points to `photo_vault/external`.
* `photo_vault`: read-only, including the `external` folder. Files in that
  folder are still writable through the separate `external` share.

It replaces `/etc/samba/smb.conf` with the managed configuration (saving a
backup when changed). The account in the host's `samba_user` variable must
already exist on Linux. Access is granted to the roots of the two writable
shares; existing files may have more restrictive permissions and need
separate review.

The service checks Disk A's UUID and filesystem type before starting and
whenever a client connects to a share. It is also bound to the Disk A mount
unit so it stops when that mount is stopped. Test these safeguards before
relying on them. If Disk A is absent at boot, the host may boot but Samba
will not start; after mounting Disk A, rerun the playbook to start it.

On the Mac, check syntax and apply the configuration:

```sh
ansible-playbook -i inventory.yml configure_samba.yml --limit vm --syntax-check
ansible-playbook -i inventory.yml configure_samba.yml --limit vm --ask-become-pass
```

On first setup, Samba remains stopped until the account has a Samba password.
On the VM, set it interactively (use the configured username):

```sh
sudo smbpasswd -a pawel
```

Do not put the password in inventory or share it in chat. Then rerun the
playbook on the Mac; it enables and starts Samba. On a client, connect to
`smb://192.168.0.250/` using that username and Samba password. The address
is specific to the VM.

### Test the missing-mount safeguard

This test temporarily makes Disk A and its shares unavailable. Close
clients and ensure no processes are using Disk A first. On the VM, leave
the mount directory, stop the mount, and check that Samba stopped:

```sh
cd ~
sudo systemctl stop mnt-disk_a.mount
findmnt --mountpoint /mnt/disk_a
systemctl is-active smbd
```

The last two commands should show no mount and an inactive service. If the
mount cannot be stopped, do not force it; identify what is using it first.
The unit name above assumes the default `/mnt/disk_a` mount point.

Temporarily mask the mount unit to simulate an unavailable mount. The
verification script and service start should fail, and the final two
commands should still show an inactive service and no mount:

```sh
sudo systemctl mask --runtime mnt-disk_a.mount
sudo /usr/local/sbin/home-photo-check-disk-a
sudo systemctl start smbd
systemctl is-active smbd
findmnt --mountpoint /mnt/disk_a
```

Restore the mount and service, then verify both:

```sh
sudo systemctl unmask --runtime mnt-disk_a.mount
sudo mount /mnt/disk_a
sudo systemctl start smbd
findmnt --mountpoint /mnt/disk_a
systemctl is-active smbd
```

This simulates an unavailable mount; it does not replace a separate test
of booting with the disk physically disconnected.

## Connect Tailscale

`configure_tailscale.yml` installs the official Ubuntu package and runs
Tailscale as a host service. It does not configure an exit node, subnet
routes, or Tailscale SSH. Existing OpenSSH remains in use. On first login
it disables accepting Tailscale DNS settings to avoid changing server DNS.

Create a one-off, non-ephemeral auth key in the Tailscale admin console.
Do not post it in chat or type it as a shell argument. On the Mac, create
an encrypted file, for example:

```sh
EDITOR=nano ansible-vault create tailscale_vm.vault.yml
```

Choose a strong Vault password and store it separately. In the editor,
enter the following YAML, replacing the placeholder with your auth key,
then save and exit:

```yaml
vault_tailscale_auth_key: "YOUR_AUTH_KEY"
```

On the Mac, check syntax and run the playbook:

```sh
ansible-playbook -i inventory.yml configure_tailscale.yml --limit vm --syntax-check
ansible-playbook -i inventory.yml configure_tailscale.yml --limit vm --ask-become-pass --ask-vault-pass -e @tailscale_vm.vault.yml
```

The key is only used when login is needed. The playbook temporarily places
it in a root-only file under `/run`, then removes that file; an interrupted
run may leave it there until cleanup or reboot. One-off keys cannot be used
again: create a new key and update the Vault file if a fresh login is
required. Auth-key expiry and device-key expiry are separate.

On the VM, check connectivity:

```sh
tailscale status
tailscale ip -4
```

Install Tailscale on the client and sign in to the same tailnet. Review
tailnet access policies: Tailscale also manages firewall rules, so don't
rely on UFW alone to restrict which tailnet devices can access the server.

## Prepare Disk B

Disk B's device path and size range are set in `host_vars/vm.yml`. Its USB
path identifies a connection port, not the disk: recheck it whenever the
connection changes. Verify that the selected disk contains no data you need.

On the VM, inspect the disks and USB path:

```sh
lsblk -o NAME,SIZE,TYPE,FSTYPE,UUID,MOUNTPOINTS
ls -l /dev/disk/by-path/
```

On the Mac, check syntax and, after reviewing the target, prepare Disk B:

```sh
ansible-playbook -i inventory.yml prepare_disk_b.yml --limit vm --syntax-check
ansible-playbook -i inventory.yml prepare_disk_b.yml --limit vm --ask-become-pass -e disk_b_confirm_changes=true
```

On the VM, use `lsblk -f` to verify the filesystem and record its UUID.
Preparing Disk B does not mount it or add an `/etc/fstab` entry.

## Configure Disk B for cold storage

Set `disk_b_uuid` in the host's `host_vars` file to the verified Disk B
filesystem UUID. `configure_disk_b.yml` configures `/mnt/disk_b` in
`/etc/fstab` using `noauto,nofail`, without mounting or unmounting it.
Disk B may be disconnected when the playbook runs; in that case, the
playbook reports that it could not verify the filesystem.

On the Mac, check syntax and apply the configuration:

```sh
ansible-playbook -i inventory.yml configure_disk_b.yml --limit vm --syntax-check
ansible-playbook -i inventory.yml configure_disk_b.yml --limit vm --ask-become-pass
```

On the VM, verify the entry and check whether it is mounted:

```sh
findmnt --fstab --mountpoint /mnt/disk_b
findmnt --mountpoint /mnt/disk_b
```

The second command produces no output and returns exit status 1 when Disk B
is not mounted. Mount it manually when needed and unmount it before disconnecting.
