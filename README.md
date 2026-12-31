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
is mounted, then creates the external and Immich directories.
Subdirectories under `external` can be added later.
New directories are root-owned with mode `0755`; existing permissions are preserved.
Samba access is configured separately; existing files may need permission review
before Immich can read them.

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

The playbook configures two authenticated shares:

* `external`: writable and points to Disk A's `external` directory.
* `immich_library`: read-only access to `immich/library` once Immich has
  created it. This exposes readable library files for all Immich users to the
  configured Samba user, not just one Immich account. It is separate from
  `external`; do not modify Immich-managed files outside Immich.

Once `disk_b_uuid` is set, it also adds a read-only `backup` share; see
[Browse the backup](#browse-the-backup). After configuring Disk B, rerun this
playbook to add it.

It replaces `/etc/samba/smb.conf` with the managed configuration (saving a
backup when changed). The account in the host's `samba_user` variable must
already exist on Linux. Access is granted to the writable share root;
existing files may have more restrictive permissions and need
separate review. The Immich share does not change filesystem permissions, so
some files may not be readable by the Samba user.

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

## Install Docker Engine

`install_docker.yml` installs Docker Engine and the Compose plugin from
Docker's official Ubuntu repository. It supports the VM's `arm64` and the
Mini-PC's `amd64` architecture. It stops if conflicting container packages
are already installed rather than removing them. Docker is not tied to Disk A:
the later Immich service must enforce that dependency itself.

Docker's published container ports can bypass UFW. Do not publish Immich or
other services until their network access has been configured and tested;
installing Docker alone does not publish an application port. Docker access
is effectively root access, so this playbook does not add users to the
`docker` group.

On the Mac, check syntax and install:

```sh
ansible-playbook -i inventory.yml install_docker.yml --limit vm --syntax-check
ansible-playbook -i inventory.yml install_docker.yml --limit vm --ask-become-pass
```

If connecting over Tailscale, add `-e ansible_host=TAILSCALE_IP` to the
playbook command, replacing the placeholder with the VM's address. Keep an
existing SSH session open and verify a new SSH and Samba connection after
installation.

## Configure the shared Nginx proxy

`configure_nginx.yml` deploys a separate Nginx container for services that
need a reverse proxy. It uses host networking so host firewall rules apply,
and does not depend on Disk A. Its configuration is stored in
`/opt/home-proxy`; individual applications add site files under `conf.d`.
It starts with no sites or listening ports. The container runs without
privileged capabilities; ports below 1024 require a separate configuration
decision if needed later.

On the Mac:

```sh
ansible-playbook -i inventory.yml configure_nginx.yml --limit vm --syntax-check
ansible-playbook -i inventory.yml configure_nginx.yml --limit vm --ask-become-pass
```

Add `-e ansible_host=TAILSCALE_IP` if using the VM's Tailscale address.

## Configure Immich

`configure_immich.yml` deploys the pinned Immich version from
`group_vars/photo_servers.yml` and its PostgreSQL and Valkey containers.
Configure the shared Nginx proxy first. Uploads go to Disk A's `immich` directory;
PostgreSQL and caches live under `/var/lib/immich` on the OS filesystem.
Disk A's `external` directory is mounted read-only at `/external` in the
Immich server container. The playbook does not import photos or create an
external library in Immich.

The Immich containers use no Docker restart policy. `immich.service` runs the
stack, verifies Disk A's UUID and filesystem before startup, and stops when
its mount is stopped. Docker and unrelated containers do not depend on Disk A.
Manage this stack with systemd rather than starting containers directly.
Test the missing-disk and restart safeguards before storing important data.

Immich itself is published only on `127.0.0.1:2284`; its separate proxy site
listens on port 2283. The playbook allows that port from
the configured LAN and Tailscale interfaces. Review UFW rules and Tailscale
access policies: the proxy uses the host network, and Tailscale also manages
firewall rules. LAN connections use unencrypted HTTP; Tailscale encrypts
traffic between its devices.

Create a separate encrypted file for the database password on the Mac:

```sh
EDITOR=nano ansible-vault create immich_vm.vault.yml
```

In the editor, add `vault_immich_db_password` with a randomly generated
password of at least 24 ASCII letters and digits, then save and exit. Never
post the password in chat. The playbook also installs it as a root-readable
environment file on the server for Docker. Keep the Vault password separate.
Changing the Vault value does not rotate an existing PostgreSQL password; the
playbook refuses a mismatch until a deliberate rotation procedure is used.

On the Mac, check syntax and deploy:

```sh
ansible-playbook -i inventory.yml configure_immich.yml --limit vm --syntax-check
ansible-playbook -i inventory.yml configure_immich.yml --limit vm --ask-become-pass --ask-vault-pass -e @immich_vm.vault.yml
```

Add `-e ansible_host=TAILSCALE_IP` when connecting to the VM over Tailscale.
The first run downloads several images and may take a while. Once complete,
visit `http://SERVER_ADDRESS:2283` on the LAN or tailnet and create the
initial administrator account promptly.

### Set up the external library

Upload photos to the writable `external` Samba share. In Immich, sign in as
an administrator, open **Administration > External Libraries**, create a
library for the desired user, and add `/external` as its folder. Select
**Scan New Library Files** from the library's menu. See the
[Immich external library guide](https://docs.immich.app/guides/external-library/).
Immich cannot delete these originals or write XMP sidecars to the read-only
mount. Existing files and directories must also be readable and traversable by
the Immich container; Samba access alone does not guarantee this.

On the VM, verify the mount:

```sh
sudo docker inspect immich_server --format '{{range .Mounts}}{{println .Source .Destination .RW}}{{end}}'
```

The line for `/external` should show the Disk A `external` directory as its
source and `false` for write access. Check that the library scan finds a
sample photo; review file and directory permissions if it does not.

### Create albums from external folders

The [Immich Folder Album Creator](https://github.com/Salvoxia/immich-folder-album-creator)
can create albums from photos already scanned into Immich. Version `3.0.0`
supports Immich v4. The following runs it manually; it does not install a
service or schedule automatic runs.

1. Complete the external library scan first. Back up the Immich database and
   media before making bulk changes. In the Immich account that owns the
   external library, create an API key; review the
   [upstream permission guidance](https://github.com/Salvoxia/immich-folder-album-creator/tree/3.0.0#creating-an-api-key)
   and avoid permissions for operations you do not intend to use.
2. On the Mac, save only the key value in a private file outside this
   repository:

   ```sh
   umask 077
   nano "$HOME/.immich-album-api-key"
   chmod 600 "$HOME/.immich-album-api-key"
   ```

   Save and exit; use no quotes or `API_KEY=` prefix. Do not share the key
   or put it in a command. If the key is stored elsewhere, adjust the source
   path in the command below.
3. Preview the proposed albums. On a Mac with Podman, replace
   `SERVER_ADDRESS` with the Immich server's reachable IP address:

   ```sh
   podman run --rm \
     --user "$(id -u):$(id -g)" \
     --mount "type=bind,src=$HOME/.immich-album-api-key,dst=/run/secrets/immich-api-key,readonly" \
     -e API_KEY_FILE=/run/secrets/immich-api-key \
     -e API_URL=http://SERVER_ADDRESS:2283/api \
     -e ROOT_PATH=/external \
     -e ALBUM_LEVELS=2 \
     -e 'ALBUM_SEPARATOR= - ' \
     -e FIND_ASSETS_IN_ALBUMS=1 \
     -e UNATTENDED=0 \
     salvoxia/immich-folder-album-creator:3.0.0
   ```

   HTTP exposes the API key to the network. Prefer the server's Tailscale IP
   when it is reachable from Podman, so traffic is encrypted between devices.
   The Podman container uses its own network, not `immich_default`.

   With two levels, `/external/Dom - instalacje/Heating` becomes the flat
   album `Dom - instalacje - Heating`. Photos directly in
   `/external/komunia` become an album named `komunia`. Deeper folders are
   grouped under their second-level album, and photos directly in a parent
   folder can form a separate parent album. Empty folders create no albums.
   The preview includes assets already in albums; matching existing album
   names may be reused. Review it before proceeding.
4. To create the previewed albums, repeat the command with
   `-e UNATTENDED=1` instead of `-e UNATTENDED=0`. Check the results in Immich.
   Repeat the scan and command when new photos are added. This create-only
   configuration does not synchronize folder removals or delete albums.
   Revoke the API key when it is no longer needed.

The creator accesses Immich's API, so it does not need the photo directory
mounted into its own container. Immich's `/external` mount remains read-only.

### Import a Google Photos Takeout

This procedure uploads from the Mac into Immich-managed storage, not
`external`. Immich stores originals under its own upload directory; the
read-only `immich_library` Samba share can be used to inspect library files.
Do not modify those files outside Immich.

1. Keep all Takeout ZIPs and phone originals. Check available space on the Mac
   and server, confirm Disk A is mounted, and make and test a backup of any
   existing Immich database and media before importing. If a VM host restarted
   unexpectedly, investigate and resolve the cause before a large import.
2. Install [immich-go](https://github.com/simulot/immich-go) on the Mac and
   check `immich-go --version`. We tested v0.32.0 with Immich v4.0.1, but
   upstream advertises v2/v3 compatibility, not v4. Check compatibility again
   after upgrades and test with a small export first.
3. In the Immich account that should own the photos, create a temporary API
   key. See the [immich-go permissions documentation](https://github.com/simulot/immich-go/blob/main/docs/installation.md#api-permissions).
   Some permissions are powerful; review them and revoke the key after import.
4. On the Mac, create a private config **outside this repository**:

   ```sh
   umask 077
   nano "$HOME/immich-import.yaml"
   ```

   Enter the following, replacing the placeholders locally. Use the VM's
   Tailscale address when connecting over Tailscale:

   ```yaml
   upload:
     server: "http://SERVER_ADDRESS:2283"
     api-key: "YOUR_TEMPORARY_API_KEY"
   ```

   Save and exit. Never put the key in Git, a command argument, or chat. LAN
   HTTP is unencrypted; Tailscale encrypts traffic between its devices. If an
   older importer config exists inside the repository, keep it out of Git and
   revoke any key that may have been exposed.
5. First simulate the import, replacing the path with the Takeout ZIP:

   ```sh
   immich-go --config "$HOME/immich-import.yaml" upload from-google-photos \
     --dry-run --pause-immich-jobs=false --no-ui --on-errors=stop \
     "$HOME/Downloads/takeout-example.zip"
   ```

   Supply all ZIPs from the same Takeout export as separate quoted arguments.
   Review the asset, sidecar, discarded, and error counts. Dry-run output may
   say "uploaded", but the run is simulated. Review unmatched files and
   importer options; do not assume every file was included.
6. If the results are acceptable, run the same command without simulation:

   ```sh
   immich-go --config "$HOME/immich-import.yaml" upload from-google-photos \
     --dry-run=false --pause-immich-jobs=false --no-ui --on-errors=stop \
     "$HOME/Downloads/takeout-example.zip"
   ```

   Again supply all ZIPs in the export. This keeps Immich jobs running and
   stops the importer on errors. If interrupted or errors occur, inspect the
   report and logs before deciding how to resume; protect logs that may contain
   private filenames or metadata.
7. Check the report and sample photos, videos, dates, and albums in Immich.
   Thumbnail generation may take time; check **Administration > Jobs** for
   pending or failed work. Test restoring the database and media together
   before removing any originals. Revoke the temporary API key and securely
   remove the local config when no longer needed.

Before full phone backup, test one photo present both on the phone and in the
same Immich account: back up only a test album containing that photo, then
check the web timeline for a second copy. A successful one-photo test does not
guarantee every duplicate will be caught: edited or re-encoded versions can
have different file contents.

To migrate an existing library from the VM to bare metal, back up and restore
the Immich database and its media files together, following the Immich restore
guide for compatible versions. Do not rely on copying the live PostgreSQL
data directory between the ARM VM and x86 Mini-PC. Verify a restore before
deleting original data.

### Test Immich's Disk A safeguard

This test interrupts Immich and Samba. Restarting Docker also interrupts the
shared proxy and any other Docker containers. Finish uploads, disconnect
clients, and close every shell working inside Disk A first. The commands
below assume the default `/mnt/disk_a` mount point.

On the VM, stop the mount and verify Immich stops but Docker remains active:

```sh
cd ~
sudo systemctl stop mnt-disk_a.mount
findmnt --mountpoint /mnt/disk_a
systemctl is-active immich
systemctl is-active docker
sudo docker ps -a --filter label=com.docker.compose.project=immich
```

The mount should be absent, Immich inactive, Docker active, and all Immich
containers stopped. If the mount cannot be stopped, do not force it.

Mask the mount to simulate it being unavailable, restart Docker, and check
that Immich remains stopped and nothing is written to the empty mount point:

```sh
sudo systemctl mask --runtime mnt-disk_a.mount
sudo systemctl restart docker
systemctl is-active immich
sudo docker ps -a --filter label=com.docker.compose.project=immich
findmnt --mountpoint /mnt/disk_a
sudo ls -la /mnt/disk_a
sudo systemctl start immich
```

The manual start should fail while the mount is masked. Restore and verify
the services:

```sh
sudo systemctl unmask --runtime mnt-disk_a.mount
sudo mount /mnt/disk_a
sudo systemctl start smbd
sudo systemctl start immich
findmnt --mountpoint /mnt/disk_a
systemctl is-active docker immich smbd home-proxy
```

Check that Immich opens afterward. This simulates a missing mount and Docker
restart; it does not replace a separate boot test with Disk A disconnected.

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

## Cold backup

After configuring Disk B and starting Immich, install the backup scripts:

```sh
bash tests/cold_backup_safety.sh
bash tests/restore_safety.sh
ansible-playbook -i inventory.yml configure_cold_backup.yml --limit vm --syntax-check
ansible-playbook -i inventory.yml configure_cold_backup.yml --limit vm --ask-become-pass
```

The first two commands run isolated backup and restore safety tests; they do
not stop services, mount or write to either disk. Also test the actual
workflow on the VM.

The playbook installs `mount_backup`, `cold_backup`, `unmount_backup`,
`restore_files` and `restore_database` in
`/usr/local/bin` and adds a short list of scripts to
`~/HOME_PHOTO_SCRIPTS.txt` for the inventory login user. It does not mount a
disk or run a backup. After mounting Disk B for browsing or restoration, use
`sudo unmount_backup` before disconnecting it. It verifies the disk, flushes
pending writes and unmounts it; it also succeeds if the disk is already
unmounted.

Before the first backup, with Disk B unmounted, check that `sudo cold_backup`
fails and does not create backup files in the unmounted mount point. Then
connect Disk B and run:

```sh
sudo mount_backup
findmnt --mountpoint /mnt/disk_b
sudo cold_backup
systemctl is-active immich smbd
sudo unmount_backup
```

Check that the service states match their states before the backup; Immich
may take additional time to become ready.

Both scripts verify Disk B's configured UUID and ext4 filesystem. The backup
also verifies Disk A's UUID and expected directories. Immich must be running
before the backup starts. The script stops Samba if it was running, stops the
Immich service and all its containers, starts only PostgreSQL for the database
dump, and copies Disk A to `/mnt/disk_b/files/` with rsync. It preserves
Linux metadata. Replaced and deleted files and the previous database dump are
retained under a unique `/mnt/disk_b/_deleted/DATE-.../` directory for each
run; these directories are not complete snapshots and are not pruned
automatically. Each run directory is readable by other users, like
`files/`; the files inside keep their original permissions. The database
dumps are readable only by root. Monitor Disk B's free space. The latest database dump is
`/mnt/disk_b/immich-database.sql.gz`.

Immich and Samba remain unavailable during the copy. Do not start them
manually or modify Disk A through other processes until the backup finishes.
Stopping Samba interrupts active file transfers. The database dump precedes
the file copy.

On success, the script flushes pending writes but leaves Disk B mounted so
you can inspect the backup; it prints a reminder to run `sudo unmount_backup`
before disconnecting. It attempts to restore
Immich and any previously running Samba service on success, error, or
interrupt. It reports restart failures, but cannot recover services after a
power loss or forced termination. Check their status if the process is
interrupted. If a backup step fails, Disk B remains mounted and the rsync
mirror may be partially updated; resolve the error and rerun, or run
`sudo unmount_backup` before disconnecting. Regularly test recovery of both photos and
the database on a separate system; do not test database restoration against
your live instance. The backup is unencrypted, and macOS requires additional
software to read the ext4 disk directly.

### Browse the backup

From a Mac or Windows computer, browse Disk B through the read-only `backup`
Samba share. On the VM, with Disk B connected:

```sh
sudo mount_backup
```

Then connect with the Samba credentials to `smb://192.168.0.250/backup` on
macOS or `\\192.168.0.250\backup` on Windows. Every connection first checks
that Disk B is mounted with the configured UUID, so the share is unavailable
otherwise. Files keep their Linux permissions; some may not be readable by
the Samba user. When finished, run `sudo unmount_backup`; it disconnects
clients from the share first. If Disk B is still busy, close the clients and
run it again.

With Disk B unmounted, check that connecting to the share fails.

## Restore from cold backup

Practise this on the VM first by attaching a blank virtual disk as a new
Disk A. Two scripts do the restore; the playbooks still handle disk and
service setup:

- `restore_files` copies `/mnt/disk_b/files/` onto Disk A. It only writes to
  a newly prepared Disk A (empty apart from `lost+found`). While it runs, it
  keeps a `.home-photo-restore-incomplete` marker on Disk A. If interrupted,
  run it again to resume; `cold_backup` and `restore_database` refuse to run
  while the marker exists.
- `restore_database` replaces the Immich database with a dump from Disk B,
  by default `/mnt/disk_b/immich-database.sql.gz`. To use an older dump, pass
  its path, for example one kept in a `_deleted` directory. It asks you to
  type `RESTORE`, then moves the current database to
  `/var/lib/immich/postgres.before-restore-DATE` instead of deleting it.
  PostgreSQL initializes a new empty database and the dump is restored in a
  single transaction. If anything fails, the script puts the previous
  database back.

Both scripts verify both disks and refuse to run while Immich, Samba or the
Immich containers are running.

**Restore the database together with the files.** The database lives on the
OS disk, so after losing only Disk A it is newer than the restored files. It
would reference photos uploaded since the last backup that no longer exist,
and the phone app would not upload them again. Restoring the matching dump
makes the files and database consistent: changes since the backup are lost,
but the phone app can upload photos still on the phone again. Keep
`immich_version` the same as when the backup was made, or newer; Immich
migrates an older database on startup, but cannot use a newer one.

### Replace a failed Disk A

1. Stop the services. They cannot start without the old disk anyway, but
   stopping them ends their retry loop:

   ```sh
   sudo systemctl stop immich smbd
   ```

2. Update `disk_a_device` and its size range in `host_vars`, then prepare the
   new disk as in [Prepare Disk A](#prepare-disk-a). Set `disk_a_uuid` to the
   new UUID and run `mount_disk_a.yml`. Do not run
   `create_photo_directories.yml`; the restore creates the directories.
3. Install the scripts with the new UUID:

   ```sh
   ansible-playbook -i inventory.yml configure_cold_backup.yml --limit vm --ask-become-pass
   ```

4. Connect Disk B and restore the files, then the database:

   ```sh
   sudo mount_backup
   sudo restore_files
   sudo restore_database
   ```

5. Install the new UUID in the Samba and Immich startup checks; this also
   starts both services:

   ```sh
   ansible-playbook -i inventory.yml configure_samba.yml --limit vm --ask-become-pass
   ansible-playbook -i inventory.yml configure_immich.yml --limit vm --ask-become-pass --ask-vault-pass -e @immich_vm.vault.yml
   ```

6. Check Immich: sign in, open recent and old photos and videos, and check
   albums. Then run `sudo unmount_backup`. Once satisfied, delete the old
   database directory reported by `restore_database`.

### Rebuild after losing the OS disk

Reinstall Ubuntu, then run the playbooks in this order:

1. If Disk A was also lost, prepare it. Then mount it with `mount_disk_a.yml`.
2. Run `configure_disk_b.yml` and `configure_cold_backup.yml`.
3. If Disk A was lost, run `sudo mount_backup` and `sudo restore_files`.
   Skip `create_photo_directories.yml`.
4. Run the remaining playbooks in the order of this README, through
   `configure_immich.yml`. This starts Immich with a new, empty database.
5. Stop the services, restore the database and start them again:

   ```sh
   sudo systemctl stop immich smbd
   sudo mount_backup
   sudo restore_database
   sudo systemctl start immich smbd
   ```

6. Check Immich as above, then run `sudo unmount_backup`.

If Disk A survived, photos uploaded after the backup are still on it, but
the restored database does not know about them and Immich will not show
them. Upload them again from the phone app.

### Recover individual files

Deleted or replaced files are under `/mnt/disk_b/files/` or a
`/mnt/disk_b/_deleted/` directory. Do not copy photos back into Disk A's
`immich` directory: Immich does not scan it, so they would not appear.
Upload them through Immich instead. Files in `external` can be copied back,
then picked up by scanning the external library.
