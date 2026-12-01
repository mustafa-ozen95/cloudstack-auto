#!/bin/bash
# Host canlilik kaydi (06.11.2026): 08.09 / 04.11 / 06.11 kayitsiz resetlerinden sonra eklendi.
# Her 5 sn diske KESIN yazar (fsync): bir sonraki resette sistemin tam ne zaman
# durdugu ve PID1'in (watchdog'u besleyen systemd) cevap verip vermedigi gorunur.
# Satir: zaman | load1 | bos MB | PID1 cevap ms (systemctl) | D durumundaki surec sayisi
LOG=/var/log/canlilik.log
while :; do
    t0=$(date +%s%N)
    timeout 20 systemctl show -p Version --value >/dev/null 2>&1; rc=$?
    ms=$(( ($(date +%s%N) - t0) / 1000000 ))
    [ $rc -ne 0 ] && ms="TIMEOUT($rc)"
    d=$(ps -eo stat= | grep -c '^D')
    printf '%s %s free=%sMB pid1=%sms D=%s\n' "$(date +%FT%T)" "$(cut -d' ' -f1 /proc/loadavg)" \
        "$(awk '/MemAvailable/{print int($2/1024)}' /proc/meminfo)" "$ms" "$d" >> "$LOG"
    sync "$LOG"
    # 20 MB'yi gecerse son 100k satiri tut
    [ "$(stat -c %s "$LOG")" -gt 20000000 ] && { tail -n 100000 "$LOG" > "$LOG.k" && mv "$LOG.k" "$LOG"; }
    sleep 5
done
