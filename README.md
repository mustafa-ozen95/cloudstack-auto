# cloudstack-auto

Single-host Apache CloudStack 4.23 installer for AlmaLinux 10: management server + KVM agent + NFS
(primary/secondary) + MariaDB on one machine, Advanced zone with security groups. It asks a few
questions (Turkish or English), installs the host and then applies a whole CloudStack configuration
(zone, networks, offerings, settings, security groups, roles, accounts, templates) from one JSON file.
`topla.sh` exports that JSON from a running CloudStack, so an existing system can be rebuilt elsewhere.

**Status:** the configuration export/apply was verified against a live system (`--dry-run`: 0
differences). `kur.sh` has passed syntax checks and partial tests only; it has NOT yet been run end to
end on an empty machine. Read it before you trust it with a server.

## Quick start (new machine, as root)
    curl -LO https://raw.githubusercontent.com/mustafa-ozen95/cloudstack-auto/main/cloudstack-kur.sh
    tmux                               # the network step can drop your SSH session
    bash cloudstack-kur.sh all         # asks language + settings, then installs

or `git clone` the repository and run `./kur.sh all`.

    ./kur.sh setup                # ask the settings again (only writes config.env)
    ./kur.sh preflight base ...   # single steps
    ./kur.sh --lang en verify     # language for one run

Steps: `preflight base network database nfs cmk zone host storage config resources hostfiles verify`.
Every step can be re-run (existing things are skipped). Log: `/var/log/cs-kur.log`.

The wizard asks: language, physical interface (numbered list), management IP, prefix, gateway,
optional second address, DNS, NFS clients, time zone, swap, CPU speed, watchdog. Enter accepts the
value in brackets (detected from the machine), `-` leaves a field empty. Answers go to `config.env`.
Unattended: `cp config.env.example config.env`, edit, `./kur.sh all`.

## Your configuration
Without a `site/` directory the EXAMPLE data `cs/data.example.json` is used (documentation addresses
192.0.2.x) - edit it, or better export your own:

    ./topla.sh root@<management host>      # read-only, writes site/data.json
    python3 cs/apply.py --data site/data.json --dry-run all     # on the target: what would change

`site/` is git-ignored: keep it in a private repository. Optional parts:
- `site/data.json` - the configuration to apply.
- `site/files/` - extra files copied to `/` (own scripts, systemd units).
- `site/site.env` - `SRC_MGMT_IP`, `SRC_MGMT_IP2`, `SRC_MGMT_CIDR`, `SRC_NIC` (replaced with the new
  values inside site files), `SITE_NFS_EXTRA`, `SITE_SOURCE_HOST`.
- `site/hostfiles.sh` - sourced at the end of the `hostfiles` step.

`./paketle.sh` rebuilds the single file `cloudstack-kur.sh`; `./paketle.sh --site` builds
`site/cloudstack-kur-site.sh` with your overlay embedded (keep it private).

## Passwords
None in the repository. Generated ones are stored on the new machine in
`/root/cloudstack-credentials.txt` (600): MariaDB root, cloud DB, CloudStack admin, created accounts.
The `host` step asks for the root password of the machine (or `HOST_ROOT_PW=... ./kur.sh host`); it is
not stored.

## What the host gets
- Bridge `cloudbr0` on the chosen interface, with an automatic rollback if the gateway stops answering.
- Monolithic libvirtd, repaired after `cloudstack-setup-agent` (which breaks qemu.conf, masks units and
  adds `--listen` on every run).
- `cs-vm-autostart`: starts the VMs that were running before a host reboot (CloudStack does not).
- libvirt hook for L2 port isolation between guest VMs, KSM tuning, sysctl, nested KVM off, a liveness
  log, repair of inconsistent backup bitmaps, optional IPMI hardware watchdog.

## Not exported
VMs, volumes, backups, passwords, API keys, SSH key pairs, templates without a public URL
(listed under `not_portable` in the export).

## Known pitfalls (handled)
- The zone parameter is the SINGULAR `securitygroupenabled`; the plural is silently ignored.
- A fresh MariaDB has root on `unix_socket`; it is switched to a native password before setup-databases.
- The management server is restarted after global settings change.

---

## Türkçe
AlmaLinux 10 üzerine tek makinede CloudStack 4.23 (management + KVM + NFS + MariaDB) kurar. Birkaç
soru sorar (Türkçe/İngilizce), hostu kurar, ardından tek bir JSON dosyasındaki bütün CloudStack
yapılandırmasını uygular. `topla.sh` çalışan bir CloudStack'ten bu JSON'u salt-okur olarak çıkarır.

    bash cloudstack-kur.sh all      # tek dosya; dili ve ayarları sorar, sonra kurar
    ./kur.sh setup                  # ayarları yeniden sor

Kendi yapılandırmanız `site/` klasöründe durur (git dışı, özel depoda tutun); yoksa örnek veri
(`cs/data.example.json`, 192.0.2.x) kullanılır. Parola depoda yoktur; üretilenler yeni makinede
`/root/cloudstack-credentials.txt` içindedir.

**Durum:** dışa aktarma/uygulama canlı sistemde doğrulandı; `kur.sh` boş makinede uçtan uca
denenmedi.
