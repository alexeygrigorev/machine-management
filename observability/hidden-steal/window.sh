#!/bin/bash
# One measurement window (used 2026-12-09 after Contabo's live migration).
# Runs from the Hetzner host: 180 s hidden-steal sampler + pinned busy loop on both
# Contabo VMs, pings at 5/s, and two 30-min SELECT 1 probes (5/s, one connection)
# from the newest website web container: DATABASE_URL (current primary) and
# READ_DATABASE_URL (pg-website, same VM). Only latencies are written, never URLs.
# usage: window.sh <out-dir>; then: python3 summarize.py <out-dir>
set -u
R=$(cd "$(dirname "$0")" && pwd); O=$1; mkdir -p "$O"; cd "$O"
date -Is > start.txt
for h in contabo-a contabo-b; do scp -q "$R"/collect.sh "$R"/gap_probe.py "$R"/select1_probe.py $h:/tmp/; done
C=$(ssh contabo-a 'sudo -n docker ps --filter label=coolify.resourceName=website-production-rolling-web --format "{{.Names}}" | sort | tail -1')
echo "$C" > container.txt
ssh contabo-a "sudo -n docker cp /tmp/select1_probe.py $C:/tmp/select1_probe.py"
ssh contabo-a "sudo -n docker exec $C python /tmp/select1_probe.py 1800 0.2" > s1_primary.txt 2> s1_primary.err &
ssh contabo-a "sudo -n docker exec $C sh -c 'DATABASE_URL=\"\$READ_DATABASE_URL\" python /tmp/select1_probe.py 1800 0.2'" > s1_samevm.txt 2> s1_samevm.err &
ssh contabo-b 'bash /tmp/collect.sh 180' > b_collect.txt &
ssh contabo-b 'python3 /tmp/gap_probe.py 180 12' > b_gaps.txt &
ssh contabo-a 'bash /tmp/collect.sh 180' > a_collect.txt &
ssh contabo-a 'python3 /tmp/gap_probe.py 180 12' > a_gaps.txt &
ssh contabo-a 'ping -D -i 0.2 -c 900 10.100.0.2' > a_wg.txt &
ssh contabo-b 'ping -D -i 0.2 -c 300 127.0.0.1' > b_lo.txt &
ping -D -i 0.2 -c 300 "$(ssh -G contabo-a | awk '/^hostname /{print $2}')" > h_a.txt &
ping -D -i 0.2 -c 300 "$(ssh -G contabo-b | awk '/^hostname /{print $2}')" > h_b.txt &
wait
date -Is > end.txt
