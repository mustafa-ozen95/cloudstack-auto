# cloudstack-auto

Single-host Apache CloudStack 4.23 installer for AlmaLinux 10: management server + KVM agent + NFS
(primary/secondary) + MariaDB on one machine, Advanced zone with security groups, one or two
interfaces (management / VM traffic). It asks a few
questions (Turkish or English), installs the host and then applies a whole CloudStack configuration
(zone, networks, offerings, settings, security groups, roles, accounts, templates) from one JSON file.
`topla.sh` exports that JSON from a running CloudStack, so an existing system can be rebuilt elsewhere.

**Status:** the configuration export/apply was verified against a live system (`--dry-run`: 0
differences). `kur.sh` ran end to end on an empty AlmaLinux 10 minimal install (2026-12-05, two
interfaces, no public block yet); the problems found there are fixed, but that run needed restarts of
single steps, so the fixed version has not had a clean single pass yet. Read it before you trust it
with a server.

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

The wizard asks: language, management interface (numbered list), management IP, prefix, gateway,
optional second address, optional second interface for the VM traffic, DNS, NFS clients, time zone,
swap, CPU speed, watchdog. Enter accepts the value in brackets (detected from the machine), `-` leaves
a field empty. Answers go to `config.env`. Unattended: `cp config.env.example config.env`, edit,
`./kur.sh all`.

Without an own `site/data.json` the wizard also asks a free range in the management network for the
system VMs and the public IP blocks of the VMs (optional, any number, each with its own gateway,
untagged), and writes `site/data.json` from the example data with these addresses. Blocks added later:
`./kur.sh setup && ./kur.sh resources`, or in the UI under Network > shared-1 > IP ranges. The system
VMs (console proxy, secondary storage) are only created once the shared network has a public range.

Two interfaces: management/UI/NFS on `cloudbr0` (e.g. the local port), VM traffic (Guest + Public) on
`cloudbr1` without an address on the host (e.g. the uplink with the public blocks).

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
`/root/cloudstack-credentials.txt` (600): `CS_ADMIN_PW` (UI user `admin`), `MYSQL_ROOT_PW`
(MariaDB root), `CLOUD_DB_PW` (CloudStack's database user `cloud`), created accounts. The `host` step
asks for the root password of the machine (or `HOST_ROOT_PW=... ./kur.sh host`), checks it over SSH
and does not store it. UI: `http://<management IP>:8080/client`, user `admin`, domain empty (= ROOT).

## Differences from a standard installation
A standard installation (CloudStack docs) is: add the repository, install the packages, run
`cloudstack-setup-databases` / `cloudstack-setup-management`, then add zone and host in the UI. This
tool does that unattended and on top of it:

**Fixes for problems the docs do not mention**
- libvirt: `cloudstack-setup-agent` breaks it on EL10 (glued qemu.conf lines, masked units, `--listen`
  on every run). The monolithic libvirtd is used and repaired, in a loop during addHost because the
  agent setup runs again there.
- MariaDB: a fresh install has root on `unix_socket`; it is switched to a native password before
  `setup-databases`.
- The zone parameter is the SINGULAR `securitygroupenabled`; the plural is silently ignored.
- 4.23: `internetprotocol` is rejected for Shared network offerings (sent only for Isolated);
  `updateCluster cpuovercommitratio=...` is accepted and ignored, so the ratios are written as the
  cluster settings `cpu/mem.overprovisioning.factor`.
- A fresh cmk config already logs in as admin/password; the admin password is changed and an API key
  registered before cmk counts as set up.
- The management server is restarted after global settings that need it.

**Host settings**
- SELinux permissive, firewalld off (security groups use iptables/ebtables).
- Memory: `vm.min_free_kbytes` 1.5 GB, low dirty ratios, so a memory spike does not freeze the host.
- KSM on and tuned (identical pages shared between VMs).
- Nested KVM off; VMs get `host-passthrough` CPUs with `vmx` hidden.
- MariaDB listens on 127.0.0.1 only; higher connection and lock wait limits, binary log.
- 8 GB extra swap file (`/swapfile2`, configurable).
- SSH password login for root (addHost needs it).

**Extra services and scripts**
- `cs-vm-autostart`: starts the VMs that were running before a host reboot (CloudStack does not); the
  list is saved every 30 minutes.
- L2 isolation hook (`/etc/libvirt/hooks/qemu.d/10-ms-izolasyon`): guest ports on the bridge are
  isolated from each other. Security groups block ping between VMs but not ARP; without this a tenant
  can see the other VMs' MAC addresses and scan the subnet.
- `yedek-bitmap-onar`: after a host crash the qcow2 dirty bitmaps stay inconsistent and the
  incremental NAS backups fail silently every night; the broken bitmaps are removed so the next
  backup is a full one.
- `canlilik`: writes the host state to disk every 5 s, to see when exactly an unexplained reset
  happened.
- IPMI hardware watchdog (when a BMC exists): resets the machine if the system hangs completely.
- `/root/ga.sh`: run a command inside a VM through the QEMU guest agent.

**Ready configuration (example data)**
- Advanced zone with security groups, network offering `SharedSG-ConfigDrive`.
- Service offerings 2 cores / 2 GB and 4 cores / 8 GB (HA).
- Global settings: NAS backup on, `force.ha`, dynamic scaling of running VMs, overcommit CPU 4 /
  RAM 1.25, offering limits 32 cores / 64 GB.
- Templates and ISOs: AlmaLinux, Rocky, Ubuntu, Debian, Windows Server 2022 ISO.

**One machine, one or two interfaces**
Management server, KVM, NFS storage and database on the same host; management on `cloudbr0`, VM traffic
optionally on `cloudbr1` without a host address. The docs usually describe these as separate machines.

## Not exported
VMs, volumes, backups, passwords, API keys, SSH key pairs, templates without a public URL
(listed under `not_portable` in the export).

---

## Türkçe
AlmaLinux 10 üzerine tek makinede CloudStack 4.23 (management + KVM + NFS + MariaDB) kurar. Birkaç
soru sorar (Türkçe/İngilizce), hostu kurar, ardından tek bir JSON dosyasındaki bütün CloudStack
yapılandırmasını uygular. `topla.sh` çalışan bir CloudStack'ten bu JSON'u salt-okur olarak çıkarır.

    bash cloudstack-kur.sh all      # tek dosya; dili ve ayarları sorar, sonra kurar
    ./kur.sh setup                  # ayarları yeniden sor
    ./kur.sh setup && ./kur.sh resources    # sonradan public IP bloğu ekle

İki arayüz: yönetim/panel/NFS `cloudbr0` (yerel port), sanal makine trafiği `cloudbr1` (public
blokların geldiği port, hostta IP yok). Kendi `site/data.json` yoksa sihirbaz sistem VM aralığını ve
public IP bloklarını (isteğe bağlı, istenen sayıda, her biri kendi ağ geçidiyle) sorar; sonradan
panelden de eklenir. Sistem VM'leri (konsol, depolama) ancak paylaşımlı ağda public aralık olunca
oluşur.

Kendi yapılandırmanız `site/` klasöründe durur (git dışı, özel depoda tutun); yoksa örnek veri
(`cs/data.example.json`, 192.0.2.x) kullanılır. Parola depoda yoktur; üretilenler yeni makinede
`/root/cloudstack-credentials.txt` içindedir: `CS_ADMIN_PW` (panel `admin`), `MYSQL_ROOT_PW`,
`CLOUD_DB_PW`. Hostun root parolası kaydedilmez. Panel: `http://<yönetim IP>:8080/client`.

### Standart kurulumdan farklar
Standart kurulum (CloudStack belgeleri): depo eklenir, paketler kurulur, `setup-databases` /
`setup-management` çalıştırılır, zone ve host panelden eklenir. Bu betik bunu sorusuz yapar, ayrıca:

**Belgelerde olmayan hata düzeltmeleri**
- libvirt: `cloudstack-setup-agent` EL10'da libvirt'i bozar (qemu.conf satırları yapışır, servisler
  maskelenir, `--listen` eklenir). Monolitik libvirtd kullanılır ve onarılır; addHost sırasında döngüyle.
- MariaDB: yeni kurulumda root yalnız soketle girer; `setup-databases` öncesi parolalı girişe çevrilir.
- Zone parametresi TEKİL `securitygroupenabled`; çoğulu sessizce yok sayılır.
- 4.23: Shared ağ offering'inde `internetprotocol` reddedilir (yalnız Isolated'da gönderilir);
  `updateCluster` overcommit oranlarını sessizce yok sayar, oranlar cluster ayarı olarak yazılır.
- Yeni cmk ayarı admin/password ile zaten giriş yapar; cmk ancak admin parolası değişip API anahtarı
  alınınca kurulmuş sayılır.
- Gereken genel ayarlardan sonra management yeniden başlatılır.

**Host ayarları**
- SELinux permissive, firewalld kapalı (güvenlik grupları iptables/ebtables kullanır).
- Bellek: `vm.min_free_kbytes` 1,5 GB, düşük dirty oranları; ani bellek sıkışmasında host donmaz.
- KSM açık ve ayarlı (VM'ler arasında aynı bellek sayfaları paylaşılır).
- Nested KVM kapalı; VM'lere `host-passthrough` CPU, `vmx` gizli.
- MariaDB yalnız 127.0.0.1'i dinler; bağlantı ve kilit bekleme limitleri yüksek, binlog açık.
- 8 GB ek swap dosyası (`/swapfile2`, ayarlanabilir).
- root için SSH parola girişi açık (addHost için gerekli).

**Ek servisler ve betikler**
- `cs-vm-autostart`: host yeniden başlayınca önceden çalışan VM'leri açar (CloudStack açmaz); liste
  30 dakikada bir kaydedilir.
- L2 izolasyon kancası: köprüdeki VM portları birbirinden yalıtılır. Güvenlik grupları VM'ler arası
  ping'i keser ama ARP'yi kesmez; bu olmadan bir müşteri diğerlerinin MAC'ini görüp ağı tarayabilir.
- `yedek-bitmap-onar`: host çökünce qcow2 dirty bitmap'leri bozuk kalır ve artırımlı NAS yedekleri
  her gece sessizce düşer; bozuk bitmap silinir, sonraki yedek tam alınır.
- `canlilik`: 5 saniyede bir host durumunu diske yazar; açıklanamayan resetin zamanı görülür.
- IPMI donanım watchdog'u (BMC varsa): sistem tamamen donarsa makineyi yeniden başlatır.
- `/root/ga.sh`: QEMU guest agent ile VM içinde komut çalıştırır.

**Hazır yapılandırma (örnek veri)**
- Advanced zone + güvenlik grupları, `SharedSG-ConfigDrive` ağ offering'i.
- Hizmet paketleri 2 çekirdek / 2 GB ve 4 çekirdek / 8 GB (HA).
- Genel ayarlar: NAS yedekleme, `force.ha`, çalışan VM'i büyütme, overcommit CPU 4 / RAM 1,25,
  paket sınırı 32 çekirdek / 64 GB.
- Şablon ve ISO'lar: AlmaLinux, Rocky, Ubuntu, Debian, Windows Server 2022 ISO.

**Tek makine, bir veya iki arayüz**
Management, KVM, NFS ve veritabanı aynı hostta; yönetim `cloudbr0`, VM trafiği isteğe bağlı IP'siz
`cloudbr1`. Belgeler bunları genelde ayrı makineler olarak anlatır.

**Durum:** dışa aktarma/uygulama canlı sistemde doğrulandı. `kur.sh` boş bir AlmaLinux 10 minimal
kurulumunda uçtan uca çalıştı (2026-12-05, iki arayüz, public blok yok); bulunan hatalar düzeltildi,
düzeltilmiş sürüm henüz tek seferde baştan sona denenmedi.
