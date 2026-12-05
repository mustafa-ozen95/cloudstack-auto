#!/bin/bash
# CloudStack all-in-one installer (management + KVM agent + NFS + MariaDB) for AlmaLinux 10.
# Builds a single-host CloudStack from the configuration in site/data.json (your own system, see
# topla.sh) or, without it, cs/data.example.json. Every step can be re-run.
#
#   ./kur.sh all            every step in order (asks the settings first if config.env is missing)
#   ./kur.sh setup          ask the settings again (language, interface, addresses ...)
#   ./kur.sh <step> [...]   preflight base network database nfs cmk zone host storage
#                           config resources hostfiles verify
#   ./kur.sh --lang tr|en ...   message language for this run (default: the one chosen in setup)
#
# Passwords are generated and stored in /root/cloudstack-credentials.txt (600); the host root
# password (for addHost) comes from HOST_ROOT_PW or is asked for.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
STEPS="preflight base network database nfs cmk zone host storage config resources hostfiles verify"
CONFIG="$HERE/config.env"
CREDS=/root/cloudstack-credentials.txt
LOG=/var/log/cs-kur.log
BRIDGE=cloudbr0          # management, storage (and VM traffic when there is no second interface)
GUEST_BRIDGE=cloudbr1    # VM (Guest + Public) traffic on GUEST_NIC, without an address on the host
# Optional private overlay: site/data.json, site/files/, site/site.env, site/hostfiles.sh
SITE="$HERE/site"
SRC_MGMT_IP=""; SRC_MGMT_IP2=""; SRC_MGMT_CIDR=""; SRC_NIC=""; SITE_NFS_EXTRA=""; IPV6_ENV=""
# shellcheck disable=SC1091
[ -f "$SITE/site.env" ] && . "$SITE/site.env"
DATA="$HERE/cs/data.example.json"
[ -f "$SITE/data.json" ] && DATA="$SITE/data.json"

UI_LANG="${KUR_LANG:-}"
LANG_FORCED=""
if [ "${1:-}" = --lang ]; then
    case "${2:-}" in tr|en) UI_LANG="$2"; LANG_FORCED="$2"; shift 2 ;; *) echo "--lang tr|en"; exit 1 ;; esac
fi

# Every message is given twice: Turkish first, English second.
T()    { if [ "$UI_LANG" = en ]; then printf '%s' "${2:-$1}"; else printf '%s' "$1"; fi; }
say()  { printf '\n=== %s\n' "$(T "$@")"; }
info() { printf '  %s\n' "$(T "$@")"; }
die()  { printf '%s: %s\n' "$(T HATA ERROR)" "$(T "$@")" >&2; exit 1; }
jget() { python3 -c 'import json,sys
d=json.load(sys.stdin)
for k in sys.argv[1].split("."):
    d=d[int(k)] if isinstance(d,list) else d[k]
print(d)' "$1"; }
apply() { python3 "$HERE/cs/apply.py" --data "$DATA" --mgmt-ip "$MGMT_IP" --mgmt-cidr "$MGMT_CIDR" --creds "$CREDS" \
              ${GUEST_NIC:+--guest-label "$GUEST_BRIDGE"} "$@"; }
vm_bridge() { if [ -n "${GUEST_NIC:-}" ]; then printf '%s' "$GUEST_BRIDGE"; else printf '%s' "$BRIDGE"; fi; }

# ----------------------------------------------------------------------------- setup wizard
valid() {  # valid <kind> <value>
    case "$1" in
        ip)     python3 -c 'import ipaddress,sys; ipaddress.IPv4Address(sys.argv[1])' "$2" 2>/dev/null ;;
        ipopt)  [ -z "$2" ] || valid ip "$2" ;;
        prefix) [[ "$2" =~ ^[0-9]+$ ]] && [ "$2" -ge 8 ] && [ "$2" -le 30 ] ;;
        nic)    [[ "$2" =~ ^[A-Za-z0-9_.-]+$ ]] && ip link show "$2" >/dev/null 2>&1 ;;
        dns)    [[ "$2" =~ ^[0-9.]+(,[0-9.]+)*$ ]] ;;
        cidrs)  [[ "$2" =~ ^[0-9./\ ]+$ ]] ;;
        tz)     [ -f "/usr/share/zoneinfo/$2" ] ;;
        num)    [[ "$2" =~ ^[0-9]+$ ]] ;;
        numopt) [[ "$2" =~ ^[0-9]*$ ]] ;;
        tri)    case "$2" in auto|yes|no) true ;; *) false ;; esac ;;
        range)  python3 -c 'import ipaddress as a,sys; s,e=sys.argv[1].split("-"); assert a.IPv4Address(s)<=a.IPv4Address(e)' "$2" 2>/dev/null ;;
        net)    [[ "$2" == */* ]] && python3 -c 'import ipaddress,sys; ipaddress.IPv4Network(sys.argv[1])' "$2" 2>/dev/null ;;
        netopt) [ -z "$2" ] || valid net "$2" ;;
    esac
}

net_info() {  # net_info <cidr> -> "first-usable last-usable netmask"
    python3 -c 'import ipaddress,sys; n=ipaddress.IPv4Network(sys.argv[1]); h=list(n.hosts()) or [n.network_address]
print(h[0], h[-1], n.netmask)' "$1"
}

in_net() {  # in_net <ip> <cidr>
    python3 -c 'import ipaddress as a,sys; sys.exit(0 if a.IPv4Address(sys.argv[1]) in a.IPv4Network(sys.argv[2], strict=False) else 1)' "$1" "$2"
}

ask_blocks() {  # asks the public IP blocks of the VMs -> PUBLIC_BLOCKS="cidr,gateway,start-end ..."
    local i=1 old=() net gw first last mask range blocks=""
    read -r -a old <<< "${PUBLIC_BLOCKS:-}"
    info "Sanal makinelerin public IP bloklari (Enter = bitti / hic yok; sonradan panelden eklenir):" \
         "Public IP blocks of the VMs (Enter = done / none; can be added later in the UI):"
    while :; do
        local d="${old[$((i - 1))]:-}"
        ask net netopt "${d%%,*}" "  Blok $i (ornek 203.0.113.0/27)" "  Block $i (e.g. 203.0.113.0/27)"
        [ -z "$net" ] && break
        read -r first last mask <<< "$(net_info "$net")"
        [ "${d%%,*}" = "$net" ] && { gw=$(cut -d, -f2 <<< "$d"); range=$(cut -d, -f3 <<< "$d"); } || { gw=""; range=""; }
        while :; do
            ask gw ip "${gw:-$first}" "    ag gecidi (yukari yondeki router)" "    gateway (the upstream router)"
            in_net "$gw" "$net" && break
            info "    $gw, $net icinde degil" "    $gw is not inside $net"
        done
        [ -z "$range" ] && range="$(python3 -c 'import ipaddress,sys; n=ipaddress.IPv4Network(sys.argv[1]); g=ipaddress.IPv4Address(sys.argv[2])
h=[x for x in n.hosts() if x!=g]; print("%s-%s" % (h[0], h[-1]))' "$net" "$gw")"
        while :; do
            ask range range "$range" "    VM'lere dagitilacak aralik (bas-son)" "    range given to the VMs (start-end)"
            in_net "${range%-*}" "$net" && in_net "${range#*-}" "$net" && break
            info "    aralik $net disina tasiyor" "    the range goes outside $net"
        done
        blocks="$blocks${blocks:+ }$net,$gw,$range"
        i=$((i + 1))
    done
    PUBLIC_BLOCKS="$blocks"
}

ask() {  # ask VAR <kind> <default> <tr> <en>  -> sets VAR
    local var="$1" kind="$2" default="$3" answer
    while :; do
        printf '  %s [%s]: ' "$(T "$4" "$5")" "$default" > /dev/tty
        IFS= read -r answer < /dev/tty || exit 1
        [ "$answer" = - ] && answer="" || answer="${answer:-$default}"
        if valid "$kind" "$answer"; then printf -v "$var" '%s' "$answer"; return 0; fi
        printf '    %s\n' "$(T "gecersiz deger, yeniden girin" "invalid value, try again")" > /dev/tty
    done
}

ask_nic() {  # ask_nic VAR <default> <optional 0|1> <excluded nic> <tr> <en>; numbered menu of the physical interfaces
    local var="$1" default="$2" optional="$3" skip="$4" answer i n=0 d_num="" names=() states=() name state
    while read -r name state _; do
        name="${name%%@*}"
        [ -e "/sys/class/net/$name/device" ] || continue      # real hardware only: no VLAN, bridge, vnet
        [ "$name" = "$skip" ] && continue
        names+=("$name"); states+=("$state")
    done < <(ip -br link | sort -V)
    [ "${#names[@]}" -gt 0 ] || die "fiziksel arayuz bulunamadi" "no physical interface found"
    info "$5" "$6"
    for i in "${!names[@]}"; do
        n=$((i + 1))
        [ "${names[$i]}" = "$default" ] && d_num=$n
        printf '    %d) %-12s %-8s %s\n' "$n" "${names[$i]}" "${states[$i]}" \
            "$(ip -4 -o addr show "${names[$i]}" 2>/dev/null | awk '{printf "%s ", $4}')" > /dev/tty
    done
    [ "$optional" = 1 ] && [ -z "$d_num" ] && d_num=-
    while :; do
        printf '  %s%s [%s]: ' "$(T "Numara" "Number")" "$([ "$optional" = 1 ] && T " ('-' = yok)" " ('-' = none)")" \
            "$d_num" > /dev/tty
        IFS= read -r answer < /dev/tty || exit 1
        answer="${answer:-$d_num}"
        if [ "$optional" = 1 ] && [ "$answer" = - ]; then printf -v "$var" '%s' ""; return 0; fi
        if [[ "$answer" =~ ^[0-9]+$ ]] && [ "$answer" -ge 1 ] && [ "$answer" -le "${#names[@]}" ]; then
            printf -v "$var" '%s' "${names[$((answer - 1))]}"; return 0
        fi
        for name in "${names[@]}"; do          # the name itself is accepted too
            if [ "$name" = "$answer" ]; then printf -v "$var" '%s' "$name"; return 0; fi
        done
        printf '    %s\n' "$(T "gecersiz secim, yeniden girin" "invalid choice, try again")" > /dev/tty
    done
}

step_setup() {
    [ -r /dev/tty ] || die "config.env yok ve terminal yok: config.env.example'i kopyalayip duzenleyin" \
                           "config.env is missing and there is no terminal: copy and edit config.env.example"
    local answer d_nic d_ip d_prefix d_gw d_mhz d_guest cidr
    if [ -z "$LANG_FORCED" ]; then
        printf '\nDil / Language:  1) Turkce   2) English   [%s]: ' "$([ "$UI_LANG" = en ] && echo 2 || echo 1)" > /dev/tty
        IFS= read -r answer < /dev/tty || exit 1
        case "$answer" in 2|en|EN|e|E) UI_LANG=en ;; 1|tr|TR|t|T) UI_LANG=tr ;; *) UI_LANG="${UI_LANG:-tr}" ;; esac
    fi
    # shellcheck disable=SC1090
    [ -f "$CONFIG" ] && . "$CONFIG"

    # Defaults: existing config.env, otherwise what this machine uses right now.
    d_nic=$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}')
    if [ "$d_nic" = "$BRIDGE" ]; then
        cidr=$(ip -4 -o addr show "$BRIDGE" | awk '{print $4; exit}')
        d_nic=$(ip -o link show master "$BRIDGE" 2>/dev/null | awk -F': ' '$2 !~ /^(vnet|cloud)/ {print $2; exit}')
    else
        cidr=$(ip -4 -o addr show "${d_nic:-lo}" 2>/dev/null | awk '{print $4; exit}')
    fi
    d_ip="${cidr%/*}"; d_prefix="${cidr#*/}"
    d_gw=$(ip -4 route show default 2>/dev/null | awk '{print $3; exit}')
    d_mhz=$(lscpu 2>/dev/null | awk -F: '/CPU max MHz/ {printf "%d", $2}')
    d_guest=$(ip -o link show master "$GUEST_BRIDGE" 2>/dev/null | awk -F': ' '$2 !~ /^(vnet|cloud)/ {print $2; exit}' || true)

    say "Kurulum ayarlari (Enter = koseli parantezdeki deger, '-' = bos birak)" \
        "Installation settings (Enter = value in brackets, '-' = leave empty)"
    ask_nic NIC "${NIC:-$d_nic}" 0 "" \
        "Yonetim arayuzu ($BRIDGE: panel, NFS, host; yerel ag):" "Management interface ($BRIDGE: UI, NFS, host; local network):"
    ask MGMT_IP ip "${MGMT_IP:-$d_ip}" "Yonetim IP adresi" "Management IP address"
    ask PREFIX prefix "${PREFIX:-${d_prefix:-24}}" "Ag on eki (ornek 24)" "Network prefix length (e.g. 24)"
    ask GW ip "${GW:-$d_gw}" "Ag gecidi" "Gateway"
    ask MGMT_IP2 ipopt "${MGMT_IP2:-}" "Ikinci yonetim adresi (istege bagli)" "Second management address (optional)"
    ask_nic GUEST_NIC "${GUEST_NIC:-$d_guest}" 1 "$NIC" \
        "Sanal makinelerin public trafigi icin ayri arayuz ($GUEST_BRIDGE, hosta IP verilmez; yoksa '-' = hepsi $BRIDGE):" \
        "Separate interface for the VM public traffic ($GUEST_BRIDGE, no host address; none '-' = all on $BRIDGE):"
    if site_data_generated; then
        while :; do
            ask SYSVM_RANGE range "${SYSVM_RANGE:-$(sysvm_default)}" \
                "Sistem VM'leri icin yonetim aginda BOS aralik (bas-son)" "FREE range in the management network for the system VMs (start-end)"
            in_net "${SYSVM_RANGE%-*}" "$MGMT_IP/$PREFIX" && in_net "${SYSVM_RANGE#*-}" "$MGMT_IP/$PREFIX" && break
            info "aralik yonetim aginin disinda" "the range is outside the management network"
        done
        ask_blocks
    fi
    ask DNS dns "${DNS:-1.1.1.1,8.8.8.8}" "DNS sunuculari (virgullu)" "DNS servers (comma separated)"
    ask NFS_CLIENTS cidrs "$(nfs_default)" \
        "NFS'e izinli kaynaklar (host + sistem VM araligi)" "Sources allowed to mount NFS (host + system VM range)"
    ask TIMEZONE tz "${TIMEZONE:-Asia/Istanbul}" "Saat dilimi" "Time zone"
    ask SWAPFILE_GB num "${SWAPFILE_GB:-8}" "Ek swap dosyasi GB (0 = yok)" "Extra swap file in GB (0 = none)"
    ask HOST_CPU_SPEED_MHZ numopt "${HOST_CPU_SPEED_MHZ:-${d_mhz:-3700}}" \
        "CloudStack'e bildirilecek CPU hizi MHz (kaynak: 3700)" "CPU speed reported to CloudStack in MHz (source: 3700)"
    ENABLE_HOST_FIREWALL="${ENABLE_HOST_FIREWALL:-auto}"
    [ -f "$SITE/hostfiles.sh" ] && ask ENABLE_HOST_FIREWALL tri "$ENABLE_HOST_FIREWALL" \
        "Yonetim korumasi iptables (auto/yes/no)" "Management firewall, iptables (auto/yes/no)"
    ask ENABLE_WATCHDOG tri "${ENABLE_WATCHDOG:-auto}" \
        "IPMI donanim watchdog'u (auto/yes/no)" "IPMI hardware watchdog (auto/yes/no)"

    printf '\n' > /dev/tty
    info "Ozet: $NIC -> $BRIDGE  $MGMT_IP/$PREFIX${MGMT_IP2:+ + $MGMT_IP2}  gw $GW  dns $DNS" \
         "Summary: $NIC -> $BRIDGE  $MGMT_IP/$PREFIX${MGMT_IP2:+ + $MGMT_IP2}  gw $GW  dns $DNS"
    if [ -n "$GUEST_NIC" ]; then
        info "      $GUEST_NIC -> $GUEST_BRIDGE  (VM trafigi, IP'siz)" "         $GUEST_NIC -> $GUEST_BRIDGE  (VM traffic, no address)"
    fi
    [ -n "${SYSVM_RANGE:-}" ] && info "      sistem VM: $SYSVM_RANGE" "         system VMs: $SYSVM_RANGE"
    for answer in ${PUBLIC_BLOCKS:-}; do
        info "      public: ${answer//,/  }" "         public: ${answer//,/  }"
    done
    printf '  %s ' "$(T "Kaydedilsin mi? [E/h]:" "Save? [Y/n]:")" > /dev/tty
    IFS= read -r answer < /dev/tty || exit 1
    case "$answer" in h|H|n|N) die "iptal edildi" "cancelled" ;; esac

    [ -f "$CONFIG" ] && cp -p "$CONFIG" "$CONFIG.bak"
    cat > "$CONFIG" <<EOF
# kur.sh setup tarafindan yazildi / written by kur.sh setup ($(date '+%F %T'))
UI_LANG=$UI_LANG
NIC=$NIC
MGMT_IP=$MGMT_IP
MGMT_IP2=$MGMT_IP2
GUEST_NIC=$GUEST_NIC
SYSVM_RANGE=${SYSVM_RANGE:-}
PUBLIC_BLOCKS="${PUBLIC_BLOCKS:-}"
PREFIX=$PREFIX
GW=$GW
DNS="$DNS"
NFS_CLIENTS="$NFS_CLIENTS"
TIMEZONE=$TIMEZONE
SWAPFILE_GB=$SWAPFILE_GB
HOST_CPU_SPEED_MHZ=$HOST_CPU_SPEED_MHZ
ENABLE_HOST_FIREWALL=$ENABLE_HOST_FIREWALL
ENABLE_WATCHDOG=$ENABLE_WATCHDOG
CS_REPO_VERSION=${CS_REPO_VERSION:-4.23}
EOF
    info "kaydedildi: $CONFIG" "saved: $CONFIG"
}

nfs_default() {  # management network + loopback (+ the site's system VM range)
    local net
    net=$(python3 -c 'import ipaddress,sys; print(ipaddress.ip_interface(sys.argv[1]).network)' "$MGMT_IP/$PREFIX")
    printf '%s' "$net 127.0.0.1${SITE_NFS_EXTRA:+ $SITE_NFS_EXTRA}"
}

load_config() {
    # shellcheck disable=SC1090
    . "$CONFIG"
    [ -n "$LANG_FORCED" ] && UI_LANG="$LANG_FORCED"
    : "${UI_LANG:=tr}" "${NIC:?}" "${MGMT_IP:?}" "${PREFIX:=24}" "${GW:?}" "${DNS:=1.1.1.1,8.8.8.8}" "${MGMT_IP2:=}"
    : "${TIMEZONE:=Asia/Istanbul}" "${SWAPFILE_GB:=8}" "${HOST_CPU_SPEED_MHZ:=}" "${CS_REPO_VERSION:=4.23}"
    : "${ENABLE_HOST_FIREWALL:=auto}" "${ENABLE_WATCHDOG:=auto}"
    : "${NFS_CLIENTS:=$(nfs_default)}" "${GUEST_NIC:=}" "${SYSVM_RANGE:=}" "${PUBLIC_BLOCKS:=}"
    MGMT_CIDR=$(python3 -c 'import ipaddress,sys; print(ipaddress.ip_interface(sys.argv[1]).network)' "$MGMT_IP/$PREFIX")
    if [ -n "$SYSVM_RANGE" ] && site_data_generated; then make_site_data; DATA="$SITE/data.json"; fi
}

site_data_generated() {  # true when there is no own site/data.json (or only the one setup generates)
    [ -f "$SITE/data.json" ] || return 0
    python3 -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1]))["meta"].get("collected") == "kur.sh setup" else 1)' \
        "$SITE/data.json" 2>/dev/null
}

sysvm_default() {  # 20 addresses near the end of the management network
    python3 -c 'import ipaddress,sys; h=list(ipaddress.ip_interface(sys.argv[1]).network.hosts())
a,b=(h[-30],h[-11]) if len(h)>=40 else (h[len(h)//2],h[-2]); print("%s-%s" % (a,b))' "$MGMT_IP/$PREFIX"
}

make_site_data() {  # site/data.json = example configuration + this machine's addresses (setup answers)
    mkdir -p "$SITE"
    python3 - "$HERE/cs/data.example.json" "$SITE/data.json" "$GW" "$PREFIX" "$SYSVM_RANGE" "$DNS" $PUBLIC_BLOCKS <<'PY'
import ipaddress, json, os, sys
src, dst, gw, prefix, sysvm, dns, blocks = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5], sys.argv[6], sys.argv[7:]
d = json.load(open(src))
d["meta"]["collected"] = "kur.sh setup"      # management_ip stays: apply.py swaps it for --mgmt-ip
dns = (dns.split(",") + [""])[:2]
d["zone"].update(dns1=dns[0], dns2=dns[1] or None, internaldns1=dns[0])
pod = d["pods"][0]
start, end = sysvm.split("-")
pod.update(gateway=gw, netmask=str(ipaddress.IPv4Network("0.0.0.0/" + prefix).netmask),
           ipranges=[{"startip": start, "endip": end}])
ranges = []
for block in blocks:
    net, bgw, rng = block.split(",")
    start, end = rng.split("-")
    ranges.append({"startip": start, "endip": end, "gateway": bgw,
                   "netmask": str(ipaddress.IPv4Network(net).netmask)})
if ranges:
    n = d["networks"][0]
    n.update(gateway=ranges[0]["gateway"], netmask=ranges[0]["netmask"], ipranges=ranges, dns1=dns[0], dns2=dns[1] or None)
else:
    d["networks"] = []    # no public block yet: the shared network is created later in the UI
tmp = dst + ".tmp"
with open(tmp, "w") as f:
    json.dump(d, f, indent=1, sort_keys=True)
os.replace(tmp, dst)
PY
}

# ----------------------------------------------------------------------------- helpers
cred() {  # cred NAME -> prints the stored value, generates and stores it when missing
    local value
    touch "$CREDS"; chmod 600 "$CREDS"
    value=$(sed -n "s/^$1=//p" "$CREDS" | tail -1)
    if [ -z "$value" ]; then
        value=$(python3 -c 'import secrets; print(secrets.token_urlsafe(24))')
        printf '%s=%s\n' "$1" "$value" >> "$CREDS"
    fi
    printf '%s' "$value"
}

install_tree() {  # install_tree <root> <sub path...> : copies files under / and adapts the addresses
    local root="$1" sub file dest mode subst=(-e 's/^//'); shift
    # addresses of the source system (site.env) -> this machine
    [ -n "$SRC_MGMT_CIDR" ] && subst+=(-e "s#\b${SRC_MGMT_CIDR//./\\.}#${MGMT_CIDR}#g")
    [ -n "$SRC_MGMT_IP" ]   && subst+=(-e "s#\b${SRC_MGMT_IP//./\\.}\b#${MGMT_IP}#g")
    [ -n "$SRC_MGMT_IP2" ]  && subst+=(-e "s#\b${SRC_MGMT_IP2//./\\.}\b#${MGMT_IP2:-$MGMT_IP}#g")
    [ -n "$SRC_NIC" ]       && subst+=(-e "s#\b${SRC_NIC}\b#${NIC}#g")
    for sub in "$@"; do
        [ -e "$root/$sub" ] || continue
        while IFS= read -r file; do
            dest="/${file#"$root"/}"
            mkdir -p "$(dirname "$dest")"
            case "$dest" in /usr/local/sbin/*|/root/*.sh|/etc/libvirt/hooks/*) mode=755 ;; *) mode=644 ;; esac
            sed -E "${subst[@]}" "$file" > "$dest.cs-kur"
            chmod "$mode" "$dest.cs-kur"; mv -f "$dest.cs-kur" "$dest"
        done < <(find "$root/$sub" -type f)
    done
}

api_wait() {  # waits for the management API (first start can take 3-10 minutes)
    local i code
    for i in $(seq 1 120); do
        code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:8080/client/api?command=listCapabilities" || true)
        case "$code" in 200|401|432) info "API hazir ($((i * 10)) sn icinde)" "API is up (within $((i * 10)) s)"; return 0 ;; esac
        sleep 10
    done
    die "management API 20 dakikada acilmadi: journalctl -u cloudstack-management" \
        "management API did not come up in 20 minutes: journalctl -u cloudstack-management"
}

# ----------------------------------------------------------------------------- steps
step_preflight() {
    say "on kontrol" "preflight"
    [ "$(id -u)" = 0 ] || die "root olarak calistirin" "run as root"
    grep -qE '^(ID|ID_LIKE)=.*(almalinux|rhel|rocky)' /etc/os-release || die "EL tabanli dagitim bekleniyor" "an EL based distribution is expected"
    grep -q 'VERSION_ID="10' /etc/os-release || info "UYARI: AlmaLinux 10 disinda denenmedi" "WARNING: only tried on AlmaLinux 10"
    grep -qE 'vmx|svm' /proc/cpuinfo || die "CPU sanallastirma (VT-x/AMD-V) kapali" "CPU virtualisation (VT-x/AMD-V) is off"
    ip link show "$NIC" >/dev/null 2>&1 || die "arayuz yok: $NIC" "no such interface: $NIC"
    local f
    for f in cs/apply.py files/etc/yum.repos.d/cloudstack.repo; do
        [ -f "$HERE/$f" ] || die "eksik: $f" "missing: $f"
    done
    python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$DATA" || die "bozuk: $DATA" "broken: $DATA"
    if [ "$DATA" = "$SITE/data.json" ]; then
        info "yapilandirma: site/data.json" "configuration: site/data.json"
    else
        info "UYARI: site/data.json yok; ORNEK veri (cs/data.example.json, 192.0.2.x) kullanilacak - once duzenleyin"              "WARNING: no site/data.json; the EXAMPLE data (cs/data.example.json, 192.0.2.x) is used - edit it first"
    fi
    local ram disk
    ram=$(awk '/MemTotal/{printf "%d GB", $2/1048576}' /proc/meminfo); disk=$(df -h --output=avail / | tail -1 | tr -d ' ')
    info "CPU $(nproc) cekirdek, RAM $ram, / bos $disk" "CPU $(nproc) cores, RAM $ram, / free $disk"
    info "yonetim $MGMT_IP/$PREFIX ($MGMT_CIDR) gw $GW arayuz $NIC -> $BRIDGE" \
         "management $MGMT_IP/$PREFIX ($MGMT_CIDR) gw $GW interface $NIC -> $BRIDGE"
    if [ -n "$GUEST_NIC" ]; then
        [ "$GUEST_NIC" != "$NIC" ] || die "VM arayuzu yonetim arayuzuyle ayni: $NIC" "the VM interface is the management one: $NIC"
        ip link show "$GUEST_NIC" >/dev/null 2>&1 || die "arayuz yok: $GUEST_NIC" "no such interface: $GUEST_NIC"
        info "VM trafigi $GUEST_NIC -> $GUEST_BRIDGE (Guest + Public)" "VM traffic $GUEST_NIC -> $GUEST_BRIDGE (Guest + Public)"
        [ "$(cat "/sys/class/net/$GUEST_NIC/carrier" 2>/dev/null)" = 1 ] \
            || info "UYARI: $GUEST_NIC kablosu/baglantisi yok" "WARNING: $GUEST_NIC has no link"
    fi
    [ "$DATA" = "$SITE/data.json" ] && site_data_generated && \
        info "sistem VM $SYSVM_RANGE, public: ${PUBLIC_BLOCKS:-yok (sonra panelden)}" \
             "system VMs $SYSVM_RANGE, public: ${PUBLIC_BLOCKS:-none (later in the UI)}"
    if [ -n "${SSH_CONNECTION:-}" ] && [ -z "${TMUX:-}${STY:-}" ]; then
        info "UYARI: SSH oturumu; ag adiminda baglanti kopabilir (tmux/konsol onerilir)" \
             "WARNING: SSH session; the network step may drop it (tmux/console recommended)"
    fi
}

step_base() {
    say "taban sistem (depo, paketler, cekirdek ayarlari)" "base system (repo, packages, kernel settings)"
    sed "s#/el/10/[0-9.]*/#/el/10/${CS_REPO_VERSION}/#" "$HERE/files/etc/yum.repos.d/cloudstack.repo" > /etc/yum.repos.d/cloudstack.repo
    dnf -y install epel-release
    dnf -y install bridge-utils chrony conntrack-tools guestfs-tools kernel-modules-extra ksmtuned libvirt \
        mariadb-server nfs-utils qemu-kvm sshpass virt-v2v python3 tar curl iptables-nft ipset dmidecode
    # setup-agent corrupts qemu.conf; keep an untouched copy NOW for the repair.
    [ -f /etc/libvirt/qemu.conf.pristine ] || cp -p /etc/libvirt/qemu.conf /etc/libvirt/qemu.conf.pristine

    setenforce 0 2>/dev/null || true
    sed -i 's/^SELINUX=enforcing/SELINUX=permissive/' /etc/selinux/config
    systemctl disable --now firewalld 2>/dev/null || true

    install_tree "$HERE/files" etc/sysctl.d etc/modprobe.d etc/ksmtuned.conf
    sysctl --system >/dev/null
    timedatectl set-timezone "$TIMEZONE"
    systemctl enable --now chronyd ksm ksmtuned

    # addHost makes the management server SSH into this host with the root password.
    printf 'PermitRootLogin yes\n' > /etc/ssh/sshd_config.d/01-permitrootlogin.conf
    systemctl reload sshd

    if [ "$SWAPFILE_GB" -gt 0 ] && ! grep -q '^/swapfile2 ' /etc/fstab; then
        dd if=/dev/zero of=/swapfile2 bs=1M count=$((SWAPFILE_GB * 1024)) status=none
        chmod 600 /swapfile2; mkswap /swapfile2 >/dev/null; swapon /swapfile2
        echo '/swapfile2 none swap defaults 0 0' >> /etc/fstab
        info "/swapfile2 ${SWAPFILE_GB}G eklendi" "/swapfile2 ${SWAPFILE_GB}G added"
    fi

    local watchdog="$ENABLE_WATCHDOG"
    if [ "$watchdog" = auto ]; then
        if dmidecode -t 38 2>/dev/null | grep -q 'IPMI Device'; then watchdog=yes; else watchdog=no; fi
    fi
    if [ "$watchdog" = yes ]; then
        install_tree "$HERE/files-watchdog" etc
        info "donanim watchdog dosyalari kuruldu (yeniden baslatinca etkin)" "hardware watchdog files installed (active after a reboot)"
    else
        info "watchdog atlandi (BMC yok ya da ENABLE_WATCHDOG=no)" "watchdog skipped (no BMC or ENABLE_WATCHDOG=no)"
    fi
}

step_network() {
    mgmt_bridge
    guest_bridge
}

guest_bridge() {  # cloudbr1 on GUEST_NIC: VM traffic only, the host gets no address on it
    [ -n "$GUEST_NIC" ] || return 0
    say "kopru $GUEST_BRIDGE ($GUEST_NIC, VM trafigi)" "bridge $GUEST_BRIDGE ($GUEST_NIC, VM traffic)"
    local old
    if nmcli -t -f NAME connection show | grep -qx "$GUEST_BRIDGE"; then
        info "$GUEST_BRIDGE zaten var (atlandi)" "$GUEST_BRIDGE already exists (skipped)"
    else
        nmcli -t -f GENERAL.TYPE device show "$GUEST_NIC" | grep -q 'ethernet' \
            || die "$GUEST_NIC duz ethernet degil; kopruyu elle kurun" "$GUEST_NIC is not plain ethernet; build the bridge by hand"
        # whatever NetworkManager had on that port (DHCP profile etc.) must not come back
        while IFS=: read -r old _; do
            [ -n "$old" ] || continue
            nmcli connection modify "$old" connection.autoconnect no
            nmcli connection down "$old" >/dev/null 2>&1 || true
        done < <(nmcli -t -f NAME,DEVICE connection show --active | awk -F: -v n="$GUEST_NIC" '$2==n')
        nmcli connection add type bridge con-name "$GUEST_BRIDGE" ifname "$GUEST_BRIDGE" ipv4.method disabled \
            ipv6.method disabled bridge.stp no connection.autoconnect yes >/dev/null
        nmcli connection add type ethernet con-name "$GUEST_BRIDGE-port1" ifname "$GUEST_NIC" master "$GUEST_BRIDGE" \
            slave-type bridge >/dev/null
    fi
    nmcli connection up "$GUEST_BRIDGE" >/dev/null 2>&1 || true
    nmcli connection up "$GUEST_BRIDGE-port1" >/dev/null 2>&1 || true
    ip -o link show master "$GUEST_BRIDGE" | grep -q ": $GUEST_NIC[:@]" \
        || die "$GUEST_NIC, $GUEST_BRIDGE koprusune baglanamadi" "$GUEST_NIC could not be attached to $GUEST_BRIDGE"
    info "$GUEST_NIC -> $GUEST_BRIDGE tamam (baglanti: $(cat "/sys/class/net/$GUEST_NIC/operstate"))" \
         "$GUEST_NIC -> $GUEST_BRIDGE done (link: $(cat "/sys/class/net/$GUEST_NIC/operstate"))"
}

mgmt_bridge() {
    say "kopru $BRIDGE" "bridge $BRIDGE"
    local addresses="$MGMT_IP/$PREFIX" old current i
    [ -n "$MGMT_IP2" ] && addresses="$addresses,$MGMT_IP2/$PREFIX"
    if nmcli -t -f NAME connection show | grep -qx "$BRIDGE"; then
        current=$(ip -4 -br addr show "$BRIDGE" | awk '{print $3, $4}')
        info "$BRIDGE zaten var (atlandi): $current" "$BRIDGE already exists (skipped): $current"
        return 0
    fi
    old=$(nmcli -t -f NAME,DEVICE connection show --active | awk -F: -v n="$NIC" '$2==n {print $1}' | head -1)
    nmcli -t -f GENERAL.TYPE device show "$NIC" | grep -q 'ethernet' \
        || die "$NIC duz ethernet degil; kopruyu elle kurun" "$NIC is not plain ethernet; build the bridge by hand"

    nmcli connection add type bridge con-name "$BRIDGE" ifname "$BRIDGE" ipv4.method manual \
        ipv4.addresses "$addresses" ipv4.gateway "$GW" ipv4.dns "$DNS" bridge.stp no connection.autoconnect yes >/dev/null
    nmcli connection add type ethernet con-name "$BRIDGE-port1" ifname "$NIC" master "$BRIDGE" slave-type bridge >/dev/null

    # ROLLBACK: if the gateway is not reachable within 3 minutes the old connection comes back by itself.
    cat > /run/cs-kur-net-rollback.sh <<EOF
#!/bin/sh
nmcli connection down "$BRIDGE-port1"; nmcli connection down "$BRIDGE"
nmcli connection delete "$BRIDGE-port1" "$BRIDGE"
[ -n "$old" ] && { nmcli connection modify "$old" connection.autoconnect yes; nmcli connection up "$old"; }
EOF
    chmod 700 /run/cs-kur-net-rollback.sh
    systemctl reset-failed cs-kur-net-rollback.timer cs-kur-net-rollback.service 2>/dev/null || true
    systemd-run --quiet --unit=cs-kur-net-rollback --on-active=180 /run/cs-kur-net-rollback.sh
    info "geri alma zamanlayicisi kuruldu (180 sn)" "rollback timer armed (180 s)"

    [ -n "$old" ] && nmcli connection modify "$old" connection.autoconnect no
    nmcli connection up "$BRIDGE-port1" >/dev/null 2>&1 || true
    nmcli connection up "$BRIDGE" >/dev/null 2>&1 || true
    for i in $(seq 1 20); do
        if ping -c1 -W2 "$GW" >/dev/null 2>&1; then
            systemctl stop cs-kur-net-rollback.timer
            rm -f /run/cs-kur-net-rollback.sh
            info "$BRIDGE calisiyor, ag gecidi cevap veriyor; geri alma iptal edildi" \
                 "$BRIDGE is up, the gateway answers; rollback cancelled"
            return 0
        fi
        sleep 5
    done
    die "ag gecidi $GW cevap vermiyor; eski baglanti 180. saniyede geri yuklenecek" \
        "gateway $GW does not answer; the old connection is restored at second 180"
}

step_database() {
    say "MariaDB + cloudstack-management"
    local root_pw cloud_pw
    root_pw=$(cred MYSQL_ROOT_PW); cloud_pw=$(cred CLOUD_DB_PW)
    install_tree "$HERE/files" etc/my.cnf.d
    systemctl enable mariadb
    systemctl restart mariadb
    # A fresh MariaDB has root on unix_socket; setup-databases connects with a password (ERROR 1698).
    if mysql -u root -e 'SELECT 1' >/dev/null 2>&1; then
        mysql -u root -e "ALTER USER 'root'@'localhost' IDENTIFIED VIA mysql_native_password USING PASSWORD('${root_pw}'); FLUSH PRIVILEGES;"
        info "root -> mysql_native_password"
    fi
    MYSQL_PWD="$root_pw" mysql -u root -e 'SELECT 1' >/dev/null \
        || die "MariaDB root parolasi $CREDS ile uyusmuyor" "MariaDB root password does not match $CREDS"

    dnf -y install cloudstack-management
    install_tree "$HERE/files" etc/systemd/system/cloudstack-management.service.d
    systemctl daemon-reload
    if MYSQL_PWD="$root_pw" mysql -u root -e 'USE cloud' >/dev/null 2>&1; then
        info "cloud veritabani zaten var (atlandi)" "cloud database already exists (skipped)"
    else
        cloudstack-setup-databases "cloud:${cloud_pw}@localhost" --deploy-as="root:${root_pw}" -i "$MGMT_IP"
        cloudstack-setup-management
    fi
    systemctl start cloudstack-management
    api_wait
}

step_nfs() {
    say "NFS (primary + secondary)"
    local path client line
    mkdir -p /export/primary /export/secondary
    touch /etc/exports
    for path in /export/primary /export/secondary; do
        line="$path"
        for client in $NFS_CLIENTS; do line="$line $client(rw,async,no_root_squash,no_subtree_check)"; done
        sed -i "\#^$path #d" /etc/exports
        echo "$line" >> /etc/exports
    done
    systemctl enable --now rpcbind nfs-server
    exportfs -ra
    exportfs -v | sed 's/^/  /' | head -8
}

step_cmk() {
    say "cmk (CloudMonkey) + yonetici parolasi" "cmk (CloudMonkey) + admin password"
    command -v cmk >/dev/null || die "cmk yok (cloudstack-management paketiyle gelir)" "cmk not found (ships with cloudstack-management)"
    api_wait
    cmk set url http://127.0.0.1:8080/client/api >/dev/null
    cmk set output json >/dev/null; cmk set asyncblock true >/dev/null; cmk set timeout 1800 >/dev/null
    # A fresh cmk config already holds admin/password, so "list zones" works before the password was
    # changed: only an API key set by this step counts as done.
    if [ -n "$(awk -F' *= *' '$1=="apikey" && $2!="" {print "y"; exit}' ~/.cmk/config 2>/dev/null)" ] \
       && grep -q '^CS_ADMIN_PW=' "$CREDS" 2>/dev/null && cmk -o json list zones >/dev/null 2>&1; then
        cmk sync >/dev/null 2>&1 || true     # without the API cache every call prints a warning
        info "cmk zaten yetkili (atlandi)" "cmk is already authorised (skipped)"
        return 0
    fi
    local admin_pw uid keys
    admin_pw=$(cred CS_ADMIN_PW)
    cmk set username admin >/dev/null; cmk set domain / >/dev/null
    cmk set password password >/dev/null            # default of a fresh installation
    cmk sync >/dev/null 2>&1 || true
    if ! uid=$(cmk -o json list users username=admin | jget user.0.id 2>/dev/null); then
        cmk set password "$admin_pw" >/dev/null     # password was changed by an earlier run
        uid=$(cmk -o json list users username=admin | jget user.0.id) || die "admin ile oturum acilamadi" "could not log in as admin"
    else
        cmk update user id="$uid" password="$admin_pw" currentpassword=password >/dev/null
        cmk set password "$admin_pw" >/dev/null
        info "admin parolasi degistirildi (CS_ADMIN_PW, $CREDS)" "admin password changed (CS_ADMIN_PW, $CREDS)"
    fi
    keys=$(cmk -o json register userkeys id="$uid")
    cmk set apikey "$(jget userkeys.apikey <<<"$keys")" >/dev/null
    cmk set secretkey "$(jget userkeys.secretkey <<<"$keys")" >/dev/null
    chmod 600 ~/.cmk/config
    cmk sync >/dev/null 2>&1 || true
    cmk -o json list zones >/dev/null || die "cmk API anahtariyla calismadi" "cmk does not work with the API key"
    info "cmk API anahtariyla calisiyor" "cmk works with the API key"
}

step_zone() {
    say "zone / fiziksel ag / pod / cluster" "zone / physical network / pod / cluster"
    apply zone
}

# --- libvirt: every setup-agent run breaks it (glued qemu.conf lines, masked units, --listen) -----
agent_props() {  # custom agent.properties settings; returns 0 when something was changed
    local file=/etc/cloudstack/agent/agent.properties changed=1 key value
    [ -f "$file" ] || return 1
    for key in guest.cpu.mode=host-passthrough guest.cpu.features=-vmx vm.migrate.wait=3600 \
               ${HOST_CPU_SPEED_MHZ:+host.cpu.manual.speed.mhz=$HOST_CPU_SPEED_MHZ}; do
        value="${key#*=}"; key="${key%%=*}"
        grep -qxF "$key=$value" "$file" && continue
        sed -i "/^${key//./\\.}=/d" "$file"
        tail -c1 "$file" | od -c | grep -q '\\n' || printf '\n' >> "$file"
        echo "$key=$value" >> "$file"
        changed=0
    done
    return $changed
}

libvirt_ok() {
    grep -qx 'LIBVIRTD_ARGS=""' /etc/sysconfig/libvirtd 2>/dev/null || return 1
    grep -qx 'security_driver="none"' /etc/libvirt/qemu.conf || return 1
    # glued line (vnc_listen="0.0.0.0"vnc_tls=1): look at NON-comment lines only
    grep -vE '^[[:space:]]*#' /etc/libvirt/qemu.conf | grep -qE '"[a-z_][a-z0-9_]* *=|= *[0-9]+[a-z_]' && return 1
    ! systemctl list-unit-files 'virt*' 'libvirtd*' 2>/dev/null | grep -q masked || return 1
    timeout 10 virsh -c qemu:///system list --all >/dev/null 2>&1
}

libvirt_repair() {
    local masked
    printf '# --listen is FORBIDDEN with socket activation (status=6/NOTCONFIGURED)\nLIBVIRTD_ARGS=""\n' > /etc/sysconfig/libvirtd
    masked=$(systemctl list-unit-files 'virt*' 'libvirtd*' 2>/dev/null | awk '/masked/ {print $1}')
    # shellcheck disable=SC2086
    [ -n "$masked" ] && systemctl unmask $masked >/dev/null 2>&1
    # The monolithic libvirtd is used; the modular daemons clash with it.
    systemctl disable --now virtqemud.socket virtqemud-ro.socket virtqemud-admin.socket virtstoraged.socket \
        virtnetworkd.socket virtnodedevd.socket virtproxyd.socket virtqemud.service virtstoraged.service \
        virtnetworkd.service virtnodedevd.service virtproxyd.service >/dev/null 2>&1 || true
    cp -f /etc/libvirt/qemu.conf.pristine /etc/libvirt/qemu.conf
    cat >> /etc/libvirt/qemu.conf <<'EOF'

# --- CloudStack (kur.sh) --- one setting per line, file ends with a newline
vnc_listen="0.0.0.0"
security_driver="none"
user="root"
group="root"
EOF
    install_tree "$HERE/files" etc/tmpfiles.d
    systemctl enable libvirtd.service >/dev/null 2>&1 || true
    systemctl reset-failed libvirtd.service 2>/dev/null || true
    systemctl restart libvirtd.service
    sleep 3
    systemd-tmpfiles --create /etc/tmpfiles.d/cloudstack-libvirt.conf
    timeout 10 virsh -c qemu:///system list --all >/dev/null 2>&1
}

host_state() { cmk -o json list hosts type=Routing 2>/dev/null | jget host.0.state 2>/dev/null || echo none; }

step_host() {
    say "KVM ajan + addHost" "KVM agent + addHost"
    dnf -y install cloudstack-agent
    if [ "$(host_state)" = Up ]; then
        info "host zaten Up" "host is already Up"
    else
        local guid zid pid cid pw addhost i state=none
        guid=$(dmidecode -s system-uuid | tr 'A-Z' 'a-z')
        zid=$(cmk -o json list zones | jget zone.0.id) || die "zone yok: once ./kur.sh zone" "no zone: run ./kur.sh zone first"
        pid=$(cmk -o json list pods zoneid="$zid" | jget pod.0.id)
        cid=$(cmk -o json list clusters zoneid="$zid" | jget cluster.0.id)
        pw="${HOST_ROOT_PW:-}"
        # addHost only reports a wrong password after minutes: try it over SSH first, ask again.
        for i in 1 2 3 4; do
            if [ -z "$pw" ]; then
                [ "$i" -le 3 ] || die "root parolasi 3 kez yanlis" "root password wrong 3 times"
                read -r -s -p "  $(T "bu hostun root parolasi (addHost icin, kaydedilmez): " "root password of this host (for addHost, not stored): ")" pw < /dev/tty
                echo
                [ -n "$pw" ] || continue
            fi
            if SSHPASS="$pw" timeout 20 sshpass -e ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
                    -o PubkeyAuthentication=no -o PreferredAuthentications=password -o LogLevel=ERROR \
                    "root@$MGMT_IP" true; then
                info "root parolasi SSH ile dogrulandi" "root password verified over SSH"
                break
            fi
            [ -n "${HOST_ROOT_PW:-}" ] && die "HOST_ROOT_PW ile root@$MGMT_IP SSH girisi olmadi" \
                                              "SSH login root@$MGMT_IP with HOST_ROOT_PW failed"
            info "parola yanlis ya da SSH parola girisine kapali, yeniden girin" \
                 "wrong password or SSH refuses password login, try again"
            pw=""
        done

        cloudstack-setup-agent -m "$MGMT_IP" -z 1 -p 1 -c 1 -t kvm -g "$guid" \
            --pubNic="$(vm_bridge)" --prvNic="$BRIDGE" --guestNic="$(vm_bridge)" -a >/dev/null 2>&1 || true
        agent_props || true
        libvirt_repair || die "libvirt baslatilamadi: journalctl -u libvirtd" "libvirt did not start: journalctl -u libvirtd"

        # addHost runs setup-agent AGAIN on the host (libvirt breaks again) and waits ~5 minutes for
        # the agent to connect. The repair and the agent restart have to happen inside that window.
        info "addHost arka planda; libvirt onarim dongusu basliyor" "addHost in the background; libvirt repair loop starts"
        cmk -o json add host zoneid="$zid" podid="$pid" clusterid="$cid" hypervisor=KVM username=root \
            password="$pw" url="http://$MGMT_IP" > /run/cs-kur-addhost.out 2>&1 &
        addhost=$!
        sleep 30
        for i in $(seq 1 40); do
            if ! libvirt_ok || agent_props; then
                if libvirt_repair; then
                    info "$(date +%T) libvirt onarildi" "$(date +%T) libvirt repaired"
                else
                    info "$(date +%T) libvirt HALA bozuk" "$(date +%T) libvirt STILL broken"
                fi
                agent_props || true
                systemctl reset-failed cloudstack-agent 2>/dev/null || true
                systemctl restart cloudstack-agent
            fi
            kill -0 "$addhost" 2>/dev/null || break
            sleep 10
        done
        wait "$addhost" || true
        for i in $(seq 1 30); do
            state=$(host_state); [ "$state" = Up ] && break; sleep 10
        done
        if [ "$state" != Up ]; then
            head -c 600 /run/cs-kur-addhost.out
            die "host Up olmadi (durum: $state)" "host did not become Up (state: $state)"
        fi
        rm -f /run/cs-kur-addhost.out
        info "host Up"
    fi
    if ! libvirt_ok || agent_props; then
        libvirt_repair; agent_props || true; systemctl restart cloudstack-agent
        info "son onarim uygulandi" "final repair applied"
    fi
    systemctl enable cloudstack-agent libvirtd >/dev/null 2>&1
}

step_storage() {
    say "depolama + zone etkinlestirme" "storage + enabling the zone"
    apply storage
}

step_config() {
    say "genel ayarlar (ardindan management yeniden baslar)" "global settings (management restarts afterwards)"
    local out
    out=$(apply config) || { echo "$out"; die "ayarlar uygulanamadi" "settings could not be applied"; }
    echo "$out"
    if grep -q 'changed=0 ' <<<"$out"; then
        info "degisiklik yok, yeniden baslatma gereksiz" "nothing changed, no restart needed"
    else
        systemctl restart cloudstack-management
        api_wait
    fi
}

step_resources() {
    say "teklifler, aglar, guvenlik gruplari, hesaplar, sablonlar, yedek deposu" \
        "offerings, networks, security groups, accounts, templates, backup repository"
    # shellcheck disable=SC2086
    apply ${IPV6_ENV:+--ipv6-env "$IPV6_ENV"} offerings networks secgroups accounts templates backup
}

step_hostfiles() {
    say "ozel betikler ve birimler" "custom scripts and units"
    install_tree "$HERE/files" usr/local/sbin root etc/libvirt/hooks etc/systemd/system etc/tmpfiles.d
    [ -d "$SITE/files" ] && install_tree "$SITE/files" usr/local/sbin root etc
    mkdir -p /var/lib/cloudstack
    systemctl daemon-reload
    systemctl enable --now canlilik.service cs-vm-autostart-snapshot.timer yedek-bitmap-onar.timer
    # At boot the management server comes up first, then the VMs that ran before the outage are started.
    systemctl enable cs-vm-autostart.service
    # shellcheck disable=SC1091
    if [ -f "$SITE/hostfiles.sh" ]; then . "$SITE/hostfiles.sh"; fi
}

step_verify() {
    say "dogrulama" "verification"
    local fail=0 unit
    check() {  # check <tr> <en> <command>
        if eval "$3" >/dev/null 2>&1; then info "OK    $1" "OK    $2"; else info "HATA  $1" "FAIL  $2"; fail=1; fi
    }
    for unit in mariadb cloudstack-management cloudstack-agent libvirtd nfs-server ksm; do
        check "servis $unit" "service $unit" "systemctl is-active --quiet $unit"
    done
    check "virsh baglantisi" "virsh connection"                 "timeout 10 virsh -c qemu:///system list"
    check "moduler libvirt kapali" "modular libvirt is off"     "! systemctl is-active --quiet virtqemud.socket"
    check "kopru $BRIDGE $MGMT_IP" "bridge $BRIDGE $MGMT_IP"    "ip -4 addr show $BRIDGE | grep -qF 'inet $MGMT_IP/'"
    if [ -n "$GUEST_NIC" ]; then
        check "kopru $GUEST_BRIDGE <- $GUEST_NIC" "bridge $GUEST_BRIDGE <- $GUEST_NIC" \
              "ip -o link show master $GUEST_BRIDGE | grep -q ': $GUEST_NIC[:@]'"
        check "agent VM koprusu $GUEST_BRIDGE" "agent VM bridge $GUEST_BRIDGE" \
              "grep -qx 'guest.network.device=$GUEST_BRIDGE' /etc/cloudstack/agent/agent.properties"
    fi
    check "NFS disa aktarim" "NFS export"                       "exportfs | grep -q /export/primary"
    check "host Up" "host Up"                                   "[ \"\$(host_state)\" = Up ]"
    check "zone Enabled + SG acik" "zone Enabled + SG on"       "cmk -o json list zones | python3 -c 'import json,sys; z=json.load(sys.stdin)[\"zone\"][0]; sys.exit(0 if z[\"allocationstate\"]==\"Enabled\" and z[\"securitygroupsenabled\"] else 1)'"
    check "primary depo Up" "primary storage Up"                "cmk -o json list storagepools | jget storagepool.0.state | grep -qx Up"
    check "guest.cpu.mode" "guest.cpu.mode"                     "grep -qx guest.cpu.mode=host-passthrough /etc/cloudstack/agent/agent.properties"
    check "yapilandirma eksiksiz (apply --dry-run)" "configuration complete (apply --dry-run)" \
          "apply --dry-run all | grep -q 'created=0 changed=0 .* failed=0'"
    info "sistem VM'leri (ilk acilis 5-15 dk surer):" "system VMs (first start takes 5-15 min):"
    cmk -o json list systemvms 2>/dev/null | python3 -c 'import json,sys
text = sys.stdin.read().strip()
vms = json.loads(text).get("systemvm", []) if text.startswith("{") else []
for v in vms: print("    %s %s %s" % (v["name"], v["systemvmtype"], v["state"]))
if not vms: print("    (yok / none: a shared network with a public IP range is needed first)")' || true
    [ "$fail" = 0 ] || die "dogrulamada hata var" "verification failed"
    info "TAMAM" "ALL GOOD"
}

# ----------------------------------------------------------------------------- run
[ $# -ge 1 ] || { sed -n '2,12p' "$0"; exit 1; }
if [ "$1" = setup ]; then
    step_setup; shift
    [ $# -ge 1 ] || exit 0
elif [ ! -f "$CONFIG" ]; then
    step_setup
fi
load_config
# shellcheck disable=SC2086
[ "$1" = all ] && set -- $STEPS
for step in "$@"; do
    case " $STEPS " in *" $step "*) ;; *) die "bilinmeyen adim: $step" "unknown step: $step" ;; esac
done
trap '' HUP PIPE
exec > >(tee -a --output-error=warn "$LOG") 2>&1
for step in "$@"; do "step_$step"; done
say "bitti: $*   (kayit: $LOG, parolalar: $CREDS)" "done: $*   (log: $LOG, passwords: $CREDS)"
