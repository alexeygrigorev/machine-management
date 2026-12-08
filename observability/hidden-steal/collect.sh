#!/bin/bash
# per-second system sampler on contabo-b
D=$1
end=$((SECONDS+D))
while [ $SECONDS -lt $end ]; do
  t=$(date +%s.%N)
  echo "T $t"
  grep -E '^cpu' /proc/stat
  grep -E 'NET_RX|NET_TX|TIMER|SCHED|RCU' /proc/softirqs | awk '{s=0; for(i=2;i<=NF;i++) s+=$i; print "SIRQ",$1,s}'
  echo "INTR $(awk '/^intr/{print $2}' /proc/stat) CTXT $(awk '/^ctxt/{print $2}' /proc/stat) PROCS $(awk '/^processes/{print $2}' /proc/stat)"
  echo "PSI $(head -1 /proc/pressure/cpu)"
  echo "CT $(cat /proc/sys/net/netfilter/nf_conntrack_count)"
  echo "CTS $(awk 'NR>1{for(i=1;i<=NF;i++) s[i]+=strtonum("0x"$i)} END{print s[6],s[7],s[8],s[9],s[10]}' /proc/net/stat/nf_conntrack)"
  sleep 1
done
