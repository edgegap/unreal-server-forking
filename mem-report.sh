#!/bin/bash
# Print Rss and Pss (MiB) of every ForkProof server process in this container, plus totals.
# Rss counts every page a process maps, shared or not. Pss divides each shared page
# between the processes that map it, so the Pss total is what the group really costs.
pids=$( { pgrep -f 'Binaries/Linux/ForkProofServer'; pgrep '^DS-'; } | sort -un )
for p in $pids; do
  [ -r "/proc/$p/smaps_rollup" ] || continue
  awk -v pid="$p" -v name="$(cat /proc/$p/comm 2>/dev/null)" '
    /^Rss:/ {rss=$2} /^Pss:/ {pss=$2}
    END {printf "%-8s %-16s %10.1f %10.1f\n", pid, name, rss/1024, pss/1024}' "/proc/$p/smaps_rollup"
done | awk '
  BEGIN {printf "%-8s %-16s %10s %10s\n", "PID", "NAME", "RSS_MiB", "PSS_MiB"}
  {print; r+=$3; s+=$4}
  END {printf "%-8s %-16s %10.1f %10.1f\n", "TOTAL", "", r, s}'
