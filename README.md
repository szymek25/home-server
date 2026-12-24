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
before every run.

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
