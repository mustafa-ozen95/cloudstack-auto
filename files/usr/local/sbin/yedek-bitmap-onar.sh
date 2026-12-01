#!/bin/bash
# Host çökmesinden sonra qcow2 dirty-bitmap "inconsistent" kalır → CloudStack NAS artırımlı yedeği (backup-begin) her gece sessizce düşer.
# Her çalışan VM için bozuk bitmap + checkpoint kaydı silinir; bir sonraki yedek tam yedeğe döner (nasbackup.sh fallback).
# Ek: yedek işi yokken sızmış /tmp/csbackup.* NFS bağlarını kaldırır. Kayıt: /var/log/yedek-bitmap-onar.log
LOG=/var/log/yedek-bitmap-onar.log
for vm in $(virsh list --name); do
  virsh domjobinfo "$vm" 2>/dev/null | grep -q "Job type: *None" || continue
  virsh qemu-monitor-command "$vm" "{\"execute\":\"query-block\"}" 2>/dev/null | python3 -c "
import json,sys
for d in json.load(sys.stdin).get(\"return\",[]):
    i=d.get(\"inserted\") or {}
    for b in i.get(\"dirty-bitmaps\",[]) or []:
        if b.get(\"inconsistent\"): print(i[\"node-name\"], b[\"name\"])
" | while read node bm; do
    virsh checkpoint-delete "$vm" "$bm" --metadata >/dev/null 2>&1
    if virsh qemu-monitor-command "$vm" "{\"execute\":\"block-dirty-bitmap-remove\",\"arguments\":{\"node\":\"$node\",\"name\":\"$bm\"}}" >/dev/null 2>&1; then
      echo "$(date "+%F %T") $vm $node $bm bozuk bitmap silindi (sonraki yedek tam)" >> $LOG
    else
      echo "$(date "+%F %T") $vm $node $bm SILINEMEDI" >> $LOG
    fi
  done
done
# Sızmış NFS bağları: yalnız hiçbir VM yedek işi yokken
if ! for vm in $(virsh list --name); do virsh domjobinfo "$vm" 2>/dev/null; done | grep -q "Operation: *Backup"; then
  pgrep -f nasbackup.sh >/dev/null || for m in $(findmnt -rn -t nfs4 -o TARGET | grep "^/tmp/csbackup\."); do
    umount "$m" 2>/dev/null && rmdir "$m" 2>/dev/null && echo "$(date "+%F %T") sızmış bağ kaldırıldı $m" >> $LOG
  done
fi
