ontext: Home Photo Server (Ansible)

This repository contains Ansible automation to provision and maintain a headless home photo backup and gallery server. The configuration is initially developed and tested on a local Virtual Machine (VM) before being deployed to a dedicated bare-metal Mini-PC (Intel x86 Tiny/Micro form factor) running inside a home rack.

Target Architecture & Stack

Operating System: Ubuntu Server 26.10 LTS (headless, no GUI).

Network & Remote Access: Tailscale (WireGuard mesh VPN). No public port forwarding. Firewall (UFW) restricts SSH, SMB, and Immich access to the local LAN and tailscale0 interface.

Security: SSH key-only authentication (PasswordAuthentication no). Maintain local sudo user access for emergency console recovery.

Storage Layout:

NVMe (OS Disk): OS, Docker engine, application configs, and databases.

Disk A (/mnt/disk_a, live/persistent): Mounted permanently via UUID in /etc/fstab. Stores incoming_takeout/, photo_vault/ (google_initial/, external/), and Immich data.

Disk A uses nofail so the server can boot without it. Before enabling services or scripts that use Disk A, ensure they verify the expected filesystem is mounted and refuse to operate otherwise, including on Docker automatic restarts. Test these safeguards to prevent writes to the unmounted directory on the OS disk.

Disk B (/mnt/disk_b, cold storage): Offline USB HDD mounted manually only during monthly backups. Configured in /etc/fstab with noauto,nofail.

Services:

Samba (SMB): Local/Tailscale file shares for uploading Google Takeout .zip archives (incoming_takeout) and external photos (photo_vault).

Docker & Docker Compose: Runs Immich (self-hosted photo server) with PostgreSQL.

Backup & Import Workflows:

import_takeout.sh: Extracts .zip files from incoming_takeout/ and syncs new files to photo_vault/google_initial/ without duplicates (rsync --ignore-existing).

cold_backup.sh: Verifies /mnt/disk_b is mounted, dumps the Immich PostgreSQL database (.sql.gz), performs an incremental rsync from Disk A to Disk B using --backup --backup-dir=/mnt/disk_b/_deleted/$(date +%F), runs sync, and leaves /mnt/disk_b mounted with a reminder to run unmount_backup.

Development & VM Testing Guidelines

Environment Parity: Write playbooks and roles so they work seamlessly on both a testing VM and the production Mini-PC. Parameterize hardware-specific values (e.g., disk UUIDs, mount paths, LAN interface names, Tailscale flags) in group_vars/ or host_vars/ so the VM can use virtual disks/loop devices without altering role logic.

Idempotency: Every Ansible task and shell script must be idempotent and safe to re-run.

Secrets Management: Never hardcode passwords, API keys, or Tailscale auth keys. Use Ansible Vault or .env templates with clear placeholder variables.

Code Style: Use FQCN (Fully Qualified Collection Names, e.g., ansible.builtin.apt, community.general.ufw), clean YAML formatting, and concise comments explaining non-obvious steps.

Command Execution: The user runs all commands themselves, both locally and on the server, so they can learn and repeat the steps on bare metal. Provide commands and explain their purpose; do not execute them on the user's behalf.
