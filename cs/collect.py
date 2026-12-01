#!/usr/bin/env python3
"""Export the portable CloudStack configuration of a running management server as JSON.

Read-only: only `cmk list ...` calls. Runs on the management host (cmk must be configured).
Usage:  python3 collect.py > data.json
        ssh root@<host> python3 - < collect.py > data.json     (nothing is written on the host)

Not exported on purpose: VMs, volumes, backups, passwords, API keys, SSH key pairs
(CloudStack only keeps the fingerprint), templates without a public URL.
"""
import datetime
import json
import re
import subprocess
import sys

# Global settings that are secrets, auto-generated per installation, or belong to other hypervisors.
SKIP_CONFIG = re.compile(
    r"(password|secret|\.key$|^security\.|^init$|^instance\.name$|^custom\.cs\.identifier$|"
    r"^backup\.plugin\.(veeam|networker)|^user\.password\.|^saml2\.|^ldap\.|^ovm3\.|^xen|^vmware\.|"
    r"^minreq\.sysvmtemplate|^router\.template\.|^cloud\.identifier$|^haproxy\.|^ssh\.(public|private)key$|"
    r"^secstorage\.encrypt|^json\.web\.token|^sso\.|^endpoint\.url$|^integration\.|veeam|networker|"
    r"haproxy|username|\.auth$)",
    re.I,
)
SYSTEM_ACCOUNTS = {"admin", "system", "baremetal-system-account"}
BUILTIN_WINDOW_SECONDS = 1800  # offerings created within this window of the first one are built-in


def cmk(*args):
    out = subprocess.run(["cmk", "-o", "json"] + list(args), capture_output=True, text=True)
    text = out.stdout.strip()
    if not text:
        return []
    try:
        data = json.loads(text)
    except ValueError:
        sys.stderr.write("cmk %s: %s\n" % (" ".join(args), text[:200]))
        return []
    for key, value in data.items():
        if key != "count":
            return value
    return []


def cmk_all(*args):
    rows, page = [], 1
    while True:
        chunk = cmk(*args, "page=%d" % page, "pagesize=500")
        rows.extend(chunk)
        if len(chunk) < 500:
            return rows
        page += 1


def keep(row, keys):
    return {k: row[k] for k in keys if k in row and row[k] not in ("", None, [], {})}


def created(row):
    try:
        return datetime.datetime.strptime(row["created"], "%Y-%m-%dT%H:%M:%S%z").timestamp()
    except (KeyError, ValueError):
        return 0


def custom_only(rows):
    """Drop the offerings the installer created (same timestamp as the very first one)."""
    stamps = [created(r) for r in rows if created(r)]
    if not stamps:
        return rows
    first = min(stamps)
    return [r for r in rows if created(r) - first > BUILTIN_WINDOW_SECONDS]


def main():
    data = {"meta": {"collected": datetime.datetime.now().strftime("%Y-%m-%d %H:%M")}}

    zone = cmk("list", "zones")[0]
    zid = zone["id"]
    data["zone"] = keep(zone, ["name", "networktype", "dns1", "dns2", "internaldns1", "internaldns2",
                               "ip6dns1", "ip6dns2", "guestcidraddress", "localstorageenabled",
                               "securitygroupsenabled", "domain"])
    data["zone"]["details"] = {k: v for k, v in zone.get("resourcedetails", {}).items()
                               if not SKIP_CONFIG.search(k)}

    physical = []
    for pn in cmk("list", "physicalnetworks", "zoneid=" + zid):
        item = keep(pn, ["name", "vlan", "isolationmethods", "broadcastdomainrange", "tags"])
        item["traffictypes"] = [keep(t, ["traffictype", "kvmnetworklabel"])
                                for t in cmk("list", "traffictypes", "physicalnetworkid=" + pn["id"])]
        item["providers"] = sorted(p["name"] for p in cmk("list", "networkserviceproviders",
                                                          "physicalnetworkid=" + pn["id"])
                                   if p.get("state") == "Enabled")
        physical.append(item)
    data["physicalnetworks"] = physical

    pods = []
    for pod in cmk("list", "pods", "zoneid=" + zid):
        item = keep(pod, ["name", "gateway", "netmask"])
        item["ipranges"] = [keep(r, ["startip", "endip"]) for r in pod.get("ipranges", [])]
        pods.append(item)
    data["pods"] = pods

    clusters = []
    for cl in cmk("list", "clusters", "zoneid=" + zid):
        item = keep(cl, ["name", "podname", "hypervisortype", "clustertype", "arch"])
        item["details"] = cl.get("resourcedetails", {})
        clusters.append(item)
    data["clusters"] = clusters

    hosts = cmk("list", "hosts", "type=Routing")
    data["meta"]["version"] = hosts[0].get("version") if hosts else None
    data["meta"]["management_ip"] = next((c.get("value") for c in cmk("list", "configurations", "name=host")
                                          if c["name"] == "host"), None)

    data["storagepools"] = [keep(p, ["name", "type", "ipaddress", "path", "scope", "clustername", "tags", "provider"])
                            for p in cmk("list", "storagepools")]
    data["imagestores"] = [keep(s, ["name", "url", "protocol", "providername"]) for s in cmk("list", "imagestores")]

    data["configurations"] = {
        c["name"]: c.get("value", "")
        for c in cmk_all("list", "configurations")
        if "defaultvalue" in c and c.get("value", "") not in ("", c["defaultvalue"]) and not SKIP_CONFIG.search(c["name"])
    }

    data["networkofferings"] = []
    for no in custom_only(cmk("list", "networkofferings")):
        item = keep(no, ["name", "displaytext", "guestiptype", "traffictype", "specifyvlan", "specifyipranges",
                         "availability", "conservemode", "ispersistent", "egressdefaultpolicy",
                         "internetprotocol", "forvpc", "tags", "state"])
        item["services"] = {s["name"]: [p["name"] for p in s.get("provider", [])] for s in no.get("service", [])}
        data["networkofferings"].append(item)

    data["serviceofferings"] = [
        keep(so, ["name", "displaytext", "cpunumber", "cpuspeed", "memory", "offerha", "limitcpuuse",
                  "iscustomized", "storagetype", "provisioningtype", "hosttags", "storagetags", "rootdisksize",
                  "networkrate", "dynamicscalingenabled", "isvolatile", "serviceofferingdetails",
                  "diskBytesReadRate", "diskBytesWriteRate", "diskIopsReadRate", "diskIopsWriteRate", "cacheMode"])
        for so in custom_only(cmk("list", "serviceofferings"))
    ]
    data["diskofferings"] = [
        keep(do, ["name", "displaytext", "disksize", "iscustomized", "provisioningtype", "storagetype", "tags",
                  "cacheMode", "diskBytesReadRate", "diskBytesWriteRate", "diskIopsReadRate", "diskIopsWriteRate"])
        for do in custom_only(cmk("list", "diskofferings"))
    ]

    ranges = cmk("list", "vlanipranges", "zoneid=" + zid)
    data["networks"] = []
    for net in sorted(cmk("list", "networks", "listall=true"), key=created):
        if net.get("issystem"):
            continue
        item = keep(net, ["name", "displaytext", "type", "networkofferingname", "gateway", "netmask", "vlan",
                          "ip6cidr", "ip6gateway", "dns1", "dns2", "ip6dns1", "ip6dns2", "acltype",
                          "networkdomain", "account", "domain"])
        item["ipranges"] = [keep(r, ["startip", "endip", "gateway", "netmask", "startipv6", "endipv6"])
                            for r in sorted(ranges, key=lambda r: r.get("startip", "")) if r.get("networkid") == net["id"]]
        data["networks"].append(item)

    data["securitygroups"] = []
    for sg in cmk("list", "securitygroups", "listall=true"):
        if sg.get("account") != "admin":
            continue
        rule_keys = ["protocol", "startport", "endport", "icmptype", "icmpcode", "cidr",
                     "securitygroupname", "account"]
        data["securitygroups"].append({
            "name": sg["name"],
            "description": sg.get("description", ""),
            "ingress": [keep(r, rule_keys) for r in sg.get("ingressrule", [])],
            "egress": [keep(r, rule_keys) for r in sg.get("egressrule", [])],
        })

    data["roles"] = []
    for role in cmk("list", "roles"):
        if role.get("isdefault") or role["name"].startswith("Project Kubernetes"):
            continue
        item = keep(role, ["name", "type", "description", "ispublic"])
        item["permissions"] = [keep(p, ["rule", "permission", "description"])
                               for p in cmk("list", "rolepermissions", "roleid=" + role["id"])]
        data["roles"].append(item)

    data["accounts"] = []
    for acc in cmk("list", "accounts", "listall=true"):
        if acc["name"] in SYSTEM_ACCOUNTS:
            continue
        item = keep(acc, ["name", "accounttype", "rolename", "domain", "networkdomain"])
        item["users"] = [dict(keep(u, ["username", "firstname", "lastname", "email", "timezone"]),
                              hasapikey=bool(u.get("apikey"))) for u in acc.get("user", [])]
        data["accounts"].append(item)

    own_host = data["meta"]["management_ip"] or "\0"
    data["templates"], data["isos"], skipped = [], [], []
    for tpl in cmk("list", "templates", "templatefilter=all", "listall=true"):
        if tpl.get("templatetype") != "USER":
            continue
        url = tpl.get("url", "")
        if not url or own_host in url:
            skipped.append("template: %s (%s)" % (tpl["name"], "no URL" if not url else "local staging URL"))
            continue
        data["templates"].append(keep(tpl, ["name", "displaytext", "url", "format", "hypervisor", "ostypename",
                                            "passwordenabled", "sshkeyenabled", "isdynamicallyscalable",
                                            "ispublic", "isfeatured", "isextractable", "requireshvm", "arch", "details"]))
    for iso in cmk("list", "isos", "isofilter=all", "listall=true"):
        if iso.get("account") == "system":
            continue
        if not iso.get("url"):
            skipped.append("iso: %s (no URL)" % iso["name"])
            continue
        data["isos"].append(keep(iso, ["name", "displaytext", "url", "ostypename", "bootable", "ispublic",
                                       "isfeatured", "isextractable", "arch"]))

    repos = cmk("list", "backuprepositories")
    data["backuprepositories"] = [keep(r, ["name", "address", "type", "provider", "mountopts", "capacitybytes"])
                                  for r in repos]
    repo_names = {r["id"]: r["name"] for r in repos}
    data["backupofferings"] = [
        dict(keep(o, ["name", "description", "allowuserdrivenbackups", "provider"]),
             repository=repo_names.get(o.get("externalid")))
        for o in cmk("list", "backupofferings")
    ]

    skipped.extend("ssh keypair: %s (%s)" % (k["name"], k.get("fingerprint", ""))
                   for k in cmk("list", "sshkeypairs", "listall=true"))
    data["not_portable"] = skipped

    json.dump(data, sys.stdout, indent=1, ensure_ascii=False, sort_keys=True)
    sys.stdout.write("\n")


if __name__ == "__main__":
    main()
