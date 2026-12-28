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
New directories are root-owned; the playbook sets their mode to `0755`.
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
