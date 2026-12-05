#!/usr/bin/env python3
"""Recreate the CloudStack configuration described in data.json on a fresh management server.

Idempotent: every resource is looked up by name first and only created when missing, so the
script can be re-run after a failure. Needs a configured `cmk` (kur.sh does that).

Usage: apply.py [--dry-run] [--data FILE] [--mgmt-ip IP] [--mgmt-cidr CIDR] [--guest-label BRIDGE]
                [--creds FILE] [--ipv6-env FILE] PHASE [PHASE...]
Phases (in order): zone storage config offerings networks secgroups accounts templates backup | all
  zone      zone, physical network, traffic types, providers, pod, cluster
  storage   primary + secondary storage, then enables the zone (needs the KVM host to be Up)
  config    changed global / zone / cluster settings (management restart needed afterwards)
"""
import argparse
import json
import os
import secrets
import subprocess
import sys

PHASES = ["zone", "storage", "config", "offerings", "networks", "secgroups", "accounts", "templates", "backup"]
ARGS = None
DATA = None
STATS = {"created": 0, "changed": 0, "ok": 0, "failed": 0}
NEW = "<new>"


class CmkError(Exception):
    pass


def fmt(value):
    if isinstance(value, bool):
        return "true" if value else "false"
    return str(value)


def cmk(*words, **params):
    argv = ["cmk", "-o", "json"] + list(words) + ["%s=%s" % (k, fmt(v)) for k, v in params.items() if v is not None]
    run = subprocess.run(argv, capture_output=True, text=True)
    text = run.stdout.strip()
    # cmk prints "Loaded in-built API cache..." on stderr when its cache is missing: not an error
    errors = "\n".join(line for line in run.stderr.splitlines() if line.strip() and "API cache" not in line)
    if run.returncode != 0 or (errors and not text and words[0] != "list"):
        raise CmkError(" | ".join(part for part in (errors, text) if part)[:600] or "cmk exit %d" % run.returncode)
    if text.startswith(("Loaded in-built", "🙈")):
        raise CmkError(text[:600])
    if not text:
        return []
    try:
        body = json.loads(text)
    except ValueError:
        raise CmkError(text[:400])
    for key, value in body.items():
        if key != "count":
            return value
    return []


def one(result):
    if isinstance(result, list):
        return result[0] if result else {}
    return result or {}


def find(kind, value, field="name", **params):
    """Exact-name lookup (the API `name`/`keyword` filters are substring matches for some lists)."""
    try:
        rows = cmk("list", kind, **params)
    except CmkError:
        return None
    for row in rows if isinstance(rows, list) else []:
        if row.get(field) == value:
            return row
    return None


def create(label, *words, **params):
    """Run a mutating call unless --dry-run; returns the created object (or a placeholder)."""
    shown = {k: ("***" if k == "password" else v) for k, v in params.items() if v is not None}
    if ARGS.dry_run:
        print("  + WOULD %s  [%s]  %s" % (" ".join(words), label, " ".join("%s=%s" % i for i in shown.items())))
        STATS["created"] += 1
        return {"id": NEW}
    try:
        result = one(cmk(*words, **params))
    except CmkError as err:
        print("  ! FAILED %s [%s]: %s" % (" ".join(words), label, err))
        STATS["failed"] += 1
        return {}
    print("  + %s [%s]" % (" ".join(words), label))
    STATS["created"] += 1
    return result


def exists(label):
    STATS["ok"] += 1
    if ARGS.verbose:
        print("  = %s" % label)


def swap_ip(text):
    old = DATA["meta"].get("management_ip")
    if ARGS.mgmt_ip and old and isinstance(text, str):
        return text.replace(old, ARGS.mgmt_ip)
    return text


def zone_id():
    zone = find("zones", DATA["zone"]["name"])
    return zone["id"] if zone else NEW


# ---------------------------------------------------------------- zone
def phase_zone():
    z = DATA["zone"]
    zone = find("zones", z["name"])
    if zone:
        exists("zone " + z["name"])
    else:
        # NOTE: the parameter is the SINGULAR securitygroupenabled; the plural is silently ignored.
        zone = create(z["name"], "create", "zone", name=z["name"], networktype=z.get("networktype", "Advanced"),
                      dns1=z.get("dns1"), dns2=z.get("dns2"), internaldns1=z.get("internaldns1"),
                      internaldns2=z.get("internaldns2"), ip6dns1=z.get("ip6dns1"), ip6dns2=z.get("ip6dns2"),
                      guestcidraddress=z.get("guestcidraddress"), domain=z.get("domain"),
                      securitygroupenabled=z.get("securitygroupsenabled", False),
                      localstorageenabled=z.get("localstorageenabled", False))
    zid = zone.get("id", NEW)
    if zid != NEW:
        live = find("zones", z["name"]) or {}
        if bool(live.get("securitygroupsenabled")) != bool(z.get("securitygroupsenabled")):
            sys.exit("FATAL: zone securitygroupsenabled=%s, expected %s (cannot be changed later; delete the zone)"
                     % (live.get("securitygroupsenabled"), z.get("securitygroupsenabled")))

    for pn in DATA["physicalnetworks"]:
        phys = find("physicalnetworks", pn["name"], zoneid=zid) if zid != NEW else None
        if phys:
            exists("physicalnetwork " + pn["name"])
        else:
            phys = create(pn["name"], "create", "physicalnetwork", zoneid=zid, name=pn["name"], vlan=pn.get("vlan"),
                          isolationmethods=pn.get("isolationmethods"),
                          broadcastdomainrange=pn.get("broadcastdomainrange"), tags=pn.get("tags"))
        pid = phys.get("id", NEW)
        have = set()
        if pid != NEW:
            have = {t["traffictype"] for t in cmk("list", "traffictypes", physicalnetworkid=pid)}
        for tt in pn["traffictypes"]:
            if tt["traffictype"] in have:
                exists("traffictype " + tt["traffictype"])
            else:
                label = tt.get("kvmnetworklabel")
                if ARGS.guest_label and tt["traffictype"] in ("Guest", "Public"):
                    label = ARGS.guest_label    # VM traffic on its own bridge (second interface)
                create(tt["traffictype"], "add", "traffictype", physicalnetworkid=pid, traffictype=tt["traffictype"],
                       kvmnetworklabel=label)
        if pid == NEW or phys.get("state") != "Enabled":
            create(pn["name"] + " Enabled", "update", "physicalnetwork", id=pid, state="Enabled")
        for name in pn["providers"]:
            nsp = find("networkserviceproviders", name, physicalnetworkid=pid) if pid != NEW else None
            if nsp and nsp.get("state") == "Enabled":
                exists("provider " + name)
                continue
            if pid != NEW and not nsp:
                print("  ! provider %s not present on the physical network (skipped)" % name)
                continue
            if name == "VirtualRouter" and nsp:
                for element in cmk("list", "virtualrouterelements", nspid=nsp["id"]):
                    if not element.get("enabled"):
                        create("VirtualRouter element", "configure", "virtualrouterelement", id=element["id"], enabled=True)
            create("provider " + name, "update", "networkserviceprovider", id=nsp["id"] if nsp else NEW, state="Enabled")

    for p in DATA["pods"]:
        pod = find("pods", p["name"], zoneid=zid) if zid != NEW else None
        first, rest = p["ipranges"][0], p["ipranges"][1:]
        if pod:
            exists("pod " + p["name"])
        else:
            pod = create(p["name"], "create", "pod", name=p["name"], zoneid=zid, gateway=p["gateway"],
                         netmask=p["netmask"], startip=first["startip"], endip=first["endip"])
        have = {r.get("startip") for r in pod.get("ipranges", [])} | {first["startip"]}
        for r in rest:
            if r["startip"] in have:
                exists("pod range " + r["startip"])
            else:
                create(r["startip"], "create", "managementnetworkiprange", podid=pod.get("id", NEW), gateway=p["gateway"],
                       netmask=p["netmask"], startip=r["startip"], endip=r["endip"])

    for c in DATA["clusters"]:
        pod = find("pods", c["podname"], zoneid=zid) if zid != NEW else None
        cluster = find("clusters", c["name"], zoneid=zid) if zid != NEW else None
        if cluster:
            exists("cluster " + c["name"])
        else:
            cluster = create(c["name"], "add", "cluster", zoneid=zid, podid=pod["id"] if pod else NEW,
                             clustername=c["name"], hypervisor=c.get("hypervisortype", "KVM"),
                             clustertype=c.get("clustertype", "CloudManaged"), arch=c.get("arch"))
        details = c.get("details", {})
        cpu, mem = details.get("cpuOvercommitRatio"), details.get("memoryOvercommitRatio")
        # 4.23 accepts updateCluster cpuovercommitratio=... and silently ignores it: the ratios are the
        # cluster scoped settings cpu/mem.overprovisioning.factor.
        cid = cluster.get("id", NEW)
        for setting, value in (("cpu.overprovisioning.factor", cpu), ("mem.overprovisioning.factor", mem)):
            if not value:
                continue
            if cid in (NEW, None):    # dry run of a new cluster, or its creation failed: never set it globally
                if ARGS.dry_run:
                    create("%s %s=%s" % (c["name"], setting, value), "update", "configuration", name=setting,
                           value=value, clusterid=NEW)
            else:
                set_config(setting, value, clusterid=cid)


# ---------------------------------------------------------------- storage
def phase_storage():
    zid = zone_id()
    for sp in DATA["storagepools"]:
        if find("storagepools", sp["name"]):
            exists("storagepool " + sp["name"])
            continue
        cluster = find("clusters", sp.get("clustername"), zoneid=zid) if zid != NEW else None
        if sp.get("type") != "NetworkFilesystem":
            print("  ! storagepool %s is %s: create it by hand" % (sp["name"], sp.get("type")))
            continue
        create(sp["name"], "create", "storagepool", zoneid=zid, name=sp["name"],
               podid=cluster.get("podid") if cluster else NEW, clusterid=cluster.get("id") if cluster else NEW,
               url="nfs://%s%s" % (swap_ip(sp["ipaddress"]), sp["path"]),
               scope=sp.get("scope", "CLUSTER").lower(), tags=sp.get("tags"))
    for st in DATA["imagestores"]:
        if find("imagestores", st["name"]):
            exists("imagestore " + st["name"])
        else:
            create(st["name"], "add", "imagestore", zoneid=zid, name=st["name"], provider=st.get("providername", "NFS"),
                   url=swap_ip(st["url"]))
    zone = find("zones", DATA["zone"]["name"])
    if zone and zone.get("allocationstate") == "Enabled":
        exists("zone enabled")
    else:
        create("zone Enabled", "update", "zone", id=zid, allocationstate="Enabled")


# ---------------------------------------------------------------- config
def same_value(left, right):
    if str(left) == str(right):
        return True
    try:
        return float(left) == float(right)
    except (TypeError, ValueError):
        return False


def set_config(name, value, **scope):
    current = find("configurations", name, **dict(scope, name=name))
    if current is None:
        print("  ! setting %s does not exist in this version (skipped)" % name)
        return
    if same_value(current.get("value", ""), value):
        exists("%s=%s" % (name, value))
        return
    if ARGS.dry_run:
        print("  ~ WOULD set %s: %s -> %s %s" % (name, current.get("value", ""), value, scope or ""))
    else:
        try:
            cmk("update", "configuration", name=name, value=value, **scope)
        except CmkError as err:
            print("  ! FAILED %s=%s: %s" % (name, value, err))
            STATS["failed"] += 1
            return
        print("  ~ %s: %s -> %s%s" % (name, current.get("value", ""), value,
                                     "" if current.get("isdynamic") else "  (restart needed)"))
    STATS["changed"] += 1


def phase_config():
    settings = dict(DATA["configurations"])
    if ARGS.mgmt_ip:
        settings["host"] = ARGS.mgmt_ip
    if ARGS.mgmt_cidr:
        settings["management.network.cidr"] = ARGS.mgmt_cidr
    for name in sorted(settings):
        set_config(name, swap_ip(settings[name]))
    zid = zone_id()
    if zid != NEW:
        for name, value in sorted(DATA["zone"].get("details", {}).items()):
            set_config(name, value, zoneid=zid)
        for c in DATA["clusters"]:
            cluster = find("clusters", c["name"], zoneid=zid)
            for name, value in sorted(c.get("details", {}).items()):
                if cluster and name not in ("cpuOvercommitRatio", "memoryOvercommitRatio"):
                    set_config(name, value, clusterid=cluster["id"])


# ---------------------------------------------------------------- offerings
def phase_offerings():
    for no in DATA["networkofferings"]:
        live = find("networkofferings", no["name"])
        if live:
            exists("networkoffering " + no["name"])
        else:
            params = dict(name=no["name"], displaytext=no.get("displaytext", no["name"]),
                          guestiptype=no["guestiptype"], traffictype=no.get("traffictype", "GUEST").upper(),
                          specifyvlan=no.get("specifyvlan"), specifyipranges=no.get("specifyipranges"),
                          availability=no.get("availability"), conservemode=no.get("conservemode"),
                          ispersistent=no.get("ispersistent"), egressdefaultpolicy=no.get("egressdefaultpolicy"),
                          forvpc=no.get("forvpc"), tags=no.get("tags"))
            if no["guestiptype"] == "Isolated":    # 4.23: "internetprotocol is supported only for Isolated"
                params["internetprotocol"] = no.get("internetprotocol")
            services = no.get("services", {})
            if services:
                params["supportedservices"] = ",".join(services)
                index = 0
                for service, providers in services.items():
                    for provider in providers:
                        params["serviceproviderlist[%d].service" % index] = service
                        params["serviceproviderlist[%d].provider" % index] = provider
                        index += 1
            live = create(no["name"], "create", "networkoffering", **params)
        if no.get("state") == "Enabled" and live.get("state") != "Enabled":
            create(no["name"] + " Enabled", "update", "networkoffering", id=live.get("id", NEW), state="Enabled")

    for so in DATA["serviceofferings"]:
        if find("serviceofferings", so["name"], name=so["name"]):
            exists("serviceoffering " + so["name"])
            continue
        params = dict(name=so["name"], displaytext=so.get("displaytext", so["name"]),
                      offerha=so.get("offerha"), limitcpuuse=so.get("limitcpuuse"),
                      storagetype=so.get("storagetype"), provisioningtype=so.get("provisioningtype"),
                      dynamicscalingenabled=so.get("dynamicscalingenabled"), isvolatile=so.get("isvolatile"),
                      hosttags=so.get("hosttags"), tags=so.get("storagetags"), networkrate=so.get("networkrate"),
                      rootdisksize=so.get("rootdisksize") or None, cachemode=so.get("cacheMode"),
                      bytesreadrate=so.get("diskBytesReadRate"), byteswriterate=so.get("diskBytesWriteRate"),
                      iopsreadrate=so.get("diskIopsReadRate"), iopswriterate=so.get("diskIopsWriteRate"))
        if so.get("iscustomized"):
            params["customized"] = True
        else:
            params.update(cpunumber=so["cpunumber"], cpuspeed=so["cpuspeed"], memory=so["memory"])
        for index, (key, value) in enumerate(sorted(so.get("serviceofferingdetails", {}).items())):
            params["serviceofferingdetails[%d].key" % index] = key
            params["serviceofferingdetails[%d].value" % index] = value
        create(so["name"], "create", "serviceoffering", **params)

    for do in DATA["diskofferings"]:
        if find("diskofferings", do["name"], name=do["name"]):
            exists("diskoffering " + do["name"])
            continue
        create(do["name"], "create", "diskoffering", name=do["name"], displaytext=do.get("displaytext", do["name"]),
               disksize=do.get("disksize") or None, customized=do.get("iscustomized"),
               provisioningtype=do.get("provisioningtype"), storagetype=do.get("storagetype"), tags=do.get("tags"),
               cachemode=do.get("cacheMode"), bytesreadrate=do.get("diskBytesReadRate"),
               byteswriterate=do.get("diskBytesWriteRate"), iopsreadrate=do.get("diskIopsReadRate"),
               iopswriterate=do.get("diskIopsWriteRate"))


# ---------------------------------------------------------------- networks
def phase_networks():
    zid = zone_id()
    phys = find("physicalnetworks", DATA["physicalnetworks"][0]["name"], zoneid=zid) if zid != NEW else None
    for n in DATA["networks"]:
        net = find("networks", n["name"], listall=True)
        ranges = n.get("ipranges", [])
        first = ranges[0] if ranges else {}
        if net:
            exists("network " + n["name"])
        else:
            offering = find("networkofferings", n["networkofferingname"])
            net = create(n["name"], "create", "network", name=n["name"], displaytext=n.get("displaytext", n["name"]),
                         zoneid=zid, networkofferingid=offering["id"] if offering else NEW,
                         physicalnetworkid=phys["id"] if phys else NEW,
                         gateway=n.get("gateway"), netmask=n.get("netmask"),
                         startip=first.get("startip"), endip=first.get("endip"),
                         vlan=n.get("vlan"), acltype=n.get("acltype") if n.get("type") == "Shared" else None,
                         ip6cidr=n.get("ip6cidr"), ip6gateway=n.get("ip6gateway"),
                         startipv6=first.get("startipv6"), endipv6=first.get("endipv6"),
                         dns1=n.get("dns1"), dns2=n.get("dns2"), ip6dns1=n.get("ip6dns1"), ip6dns2=n.get("ip6dns2"))
        nid = net.get("id", NEW)
        have = {first.get("startip")}
        if nid not in (NEW, None):
            have |= {r.get("startip") for r in cmk("list", "vlanipranges", networkid=nid)}
        for r in ranges[1:]:
            if r["startip"] in have:
                exists("range %s %s" % (n["name"], r["startip"]))
            else:
                create("%s %s-%s" % (n["name"], r["startip"], r["endip"]), "create", "vlaniprange", networkid=nid,
                       startip=r["startip"], endip=r["endip"], gateway=r.get("gateway", n.get("gateway")),
                       netmask=r.get("netmask", n.get("netmask")), forvirtualnetwork=False)


# ---------------------------------------------------------------- security groups
def rule_key(rule):
    return (rule.get("protocol"), rule.get("startport"), rule.get("endport"), rule.get("icmptype"),
            rule.get("icmpcode"), rule.get("cidr"), rule.get("securitygroupname"))


def phase_secgroups():
    for sg in DATA["securitygroups"]:
        live = find("securitygroups", sg["name"], securitygroupname=sg["name"])
        if live:
            exists("securitygroup " + sg["name"])
        else:
            live = create(sg["name"], "create", "securitygroup", name=sg["name"], description=sg.get("description"))
        for direction, key in (("ingress", "ingressrule"), ("egress", "egressrule")):
            have = {rule_key(r) for r in live.get(key, [])}
            for rule in sg.get(direction, []):
                if rule_key(rule) in have:
                    exists("%s rule %s" % (sg["name"], rule_key(rule)))
                    continue
                params = dict(securitygroupid=live.get("id", NEW), protocol=rule["protocol"])
                if rule["protocol"] in ("tcp", "udp"):
                    params.update(startport=rule.get("startport"), endport=rule.get("endport"))
                elif rule["protocol"] == "icmp":
                    params.update(icmptype=rule.get("icmptype"), icmpcode=rule.get("icmpcode"))
                if rule.get("securitygroupname"):
                    params["usersecuritygrouplist[0].account"] = rule.get("account", "admin")
                    params["usersecuritygrouplist[0].group"] = rule["securitygroupname"]
                else:
                    params["cidrlist"] = rule.get("cidr")
                create("%s %s %s %s-%s" % (sg["name"], direction, rule["protocol"], rule.get("startport", ""),
                                           rule.get("cidr") or rule.get("securitygroupname")),
                       "authorize", "securitygroup" + direction, **params)


# ---------------------------------------------------------------- roles / accounts
def save_secret(path, lines):
    if ARGS.dry_run or not path:
        return
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
    with os.fdopen(fd, "a") as handle:
        handle.write("\n".join(lines) + "\n")


def phase_accounts():
    for role in DATA["roles"]:
        live = find("roles", role["name"])
        if live:
            exists("role " + role["name"])
        else:
            live = create(role["name"], "create", "role", name=role["name"], type=role["type"],
                          description=role.get("description"), ispublic=role.get("ispublic"))
        rid = live.get("id", NEW)
        have = set()
        if rid != NEW:
            have = {p["rule"] for p in cmk("list", "rolepermissions", roleid=rid)}
        for perm in role.get("permissions", []):
            if perm["rule"] in have:
                exists("permission " + perm["rule"])
            else:
                create("%s %s %s" % (role["name"], perm["permission"], perm["rule"]), "create", "rolepermission",
                       roleid=rid, rule=perm["rule"], permission=perm["permission"], description=perm.get("description"))

    for acc in DATA["accounts"]:
        role = find("roles", acc["rolename"])
        live = find("accounts", acc["name"], listall=True, name=acc["name"])
        for index, user in enumerate(acc.get("users", [])):
            live_user = None
            if live:
                live_user = next((u for u in live.get("user", []) if u["username"] == user["username"]), None)
            if live_user:
                exists("user " + user["username"])
            else:
                password = secrets.token_urlsafe(18)
                params = dict(username=user["username"], firstname=user.get("firstname", "-"),
                              lastname=user.get("lastname", "-"), email=user.get("email", "root@localhost"),
                              password=password, account=acc["name"], timezone=user.get("timezone"))
                if not live and index == 0:
                    made = create(acc["name"], "create", "account", roleid=role["id"] if role else NEW, **params)
                    live_user = one(made.get("user", []))
                    live = made or None
                else:
                    live_user = create(user["username"], "create", "user", **params)
                if live_user and not ARGS.dry_run:
                    save_secret(ARGS.creds, ["cloudstack user %s / account %s: %s" % (user["username"], acc["name"], password)])
            wants_env = ARGS.ipv6_env and user["username"] == "ipv6-prefix-reader"
            if user.get("hasapikey") and wants_env and not os.path.exists(ARGS.ipv6_env):
                keys = create("api keys " + user["username"], "register", "userkeys", id=(live_user or {}).get("id", NEW))
                if keys.get("apikey"):
                    url = "http://%s:8080/client/api" % (ARGS.api_host or "127.0.0.1")
                    save_secret(ARGS.ipv6_env, ["CS_API_URL=" + url, "CS_API_KEY=" + keys["apikey"],
                                                "CS_SECRET_KEY=" + keys["secretkey"]])


# ---------------------------------------------------------------- templates / isos
def ostype_id(name):
    row = find("ostypes", name, field="description", description=name) or find("ostypes", name, field="name", description=name)
    if not row:
        row = find("ostypes", "Other Linux (64-bit)", field="description", description="Other Linux (64-bit)")
        print("  ! OS type '%s' unknown here, using Other Linux (64-bit)" % name)
    return row["id"] if row else None


def phase_templates():
    zid = zone_id()
    for t in DATA["templates"]:
        if find("templates", t["name"], templatefilter="all", listall=True, name=t["name"]):
            exists("template " + t["name"])
            continue
        params = dict(name=t["name"], displaytext=t.get("displaytext", t["name"]), url=t["url"], zoneid=zid,
                      ostypeid=ostype_id(t["ostypename"]), hypervisor=t.get("hypervisor", "KVM"),
                      format=t.get("format", "QCOW2"), ispublic=t.get("ispublic"), isfeatured=t.get("isfeatured"),
                      isextractable=t.get("isextractable"), passwordenabled=t.get("passwordenabled"),
                      sshkeyenabled=t.get("sshkeyenabled"), isdynamicallyscalable=t.get("isdynamicallyscalable"),
                      requireshvm=t.get("requireshvm"), arch=t.get("arch"))
        for key, value in sorted(t.get("details", {}).items()):
            params["details[0].%s" % key] = value
        create(t["name"], "register", "template", **params)
    for i in DATA["isos"]:
        if find("isos", i["name"], isofilter="all", listall=True, name=i["name"]):
            exists("iso " + i["name"])
            continue
        create(i["name"], "register", "iso", name=i["name"], displaytext=i.get("displaytext", i["name"]), url=i["url"],
               zoneid=zid, ostypeid=ostype_id(i["ostypename"]), bootable=i.get("bootable"),
               ispublic=i.get("ispublic"), isfeatured=i.get("isfeatured"), isextractable=i.get("isextractable"),
               arch=i.get("arch"))


# ---------------------------------------------------------------- backup
def phase_backup():
    zid = zone_id()
    for r in DATA["backuprepositories"]:
        if find("backuprepositories", r["name"]):
            exists("backuprepository " + r["name"])
        else:
            create(r["name"], "add", "backuprepository", name=r["name"], address=r["address"], type=r.get("type", "nfs"),
                   provider=r.get("provider", "nas"), zoneid=zid, mountopts=r.get("mountopts"),
                   capacitybytes=r.get("capacitybytes"))
    for o in DATA["backupofferings"]:
        if find("backupofferings", o["name"]):
            exists("backupoffering " + o["name"])
            continue
        repo = find("backuprepositories", o.get("repository"))
        create(o["name"], "import", "backupoffering", name=o["name"], description=o.get("description", o["name"]),
               zoneid=zid, externalid=repo["id"] if repo else NEW,
               allowuserdrivenbackups=o.get("allowuserdrivenbackups", True))


def main():
    global ARGS, DATA
    here = os.path.dirname(os.path.abspath(globals().get("__file__", ".")))
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--data", default=os.path.join(here, "data.json"))
    parser.add_argument("--dry-run", action="store_true", help="look up everything, change nothing")
    parser.add_argument("--verbose", "-v", action="store_true", help="also print resources that already exist")
    parser.add_argument("--mgmt-ip", help="management IP of the NEW host (replaces the collected one)")
    parser.add_argument("--mgmt-cidr", help="value for management.network.cidr")
    parser.add_argument("--guest-label", help="KVM bridge for the Guest and Public traffic (default: from the data)")
    parser.add_argument("--api-host", help="host name/IP written into the ipv6 reader env file")
    parser.add_argument("--creds", help="file (0600) that receives generated account passwords")
    parser.add_argument("--ipv6-env", help="write API keys of ipv6-prefix-reader to this env file")
    parser.add_argument("phases", nargs="+", choices=PHASES + ["all"])
    ARGS = parser.parse_args()
    with open(ARGS.data, encoding="utf-8") as handle:
        DATA = json.load(handle)
    phases = PHASES if "all" in ARGS.phases else [p for p in PHASES if p in ARGS.phases]
    for phase in phases:
        print("== %s%s" % (phase, " (dry-run)" if ARGS.dry_run else ""))
        globals()["phase_" + phase]()
    print("RESULT created=%(created)d changed=%(changed)d unchanged=%(ok)d failed=%(failed)d" % STATS)
    sys.exit(1 if STATS["failed"] else 0)


if __name__ == "__main__":
    main()
