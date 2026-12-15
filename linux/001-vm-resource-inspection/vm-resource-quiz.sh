#!/usr/bin/env bash
# Read-only Linux resource quiz. Requires Bash and common Linux utilities.
set -u
export LC_ALL=C
ids=(); declare -A sections names descriptions commands parsers units notes
add() {
  local id=$1; shift
  ids+=("$id"); sections[$id]=$1; names[$id]=$2; descriptions[$id]=$3; commands[$id]=$4; parsers[$id]=$5; units[$id]=$6; notes[$id]=$7
}
add load System '1-minute load average' 'Average number of runnable and uninterruptible tasks over the last minute.' 'uptime' 'load' 'tasks' 'Compare sustained load with CPU capacity and investigate task states; load is not CPU utilization.'
add cpus CPU 'Online logical CPUs' 'Logical CPUs currently online in the Linux guest.' 'getconf _NPROCESSORS_ONLN' 'first' 'CPUs' 'CPU affinity and cgroup quotas can further limit a process.'
add idle CPU 'CPU idle time' 'Percentage of sampled CPU time spent idle (excluding I/O wait).' 'top -b -n 2 -d 1' 'id' '%' 'High idle time does not rule out a saturated single CPU or non-CPU bottleneck.'
add wait CPU 'CPU I/O wait' 'Percentage of sampled CPU time accounted as idle while I/O is outstanding.' 'top -b -n 2 -d 1' 'wa' '%' 'I/O wait is a clue, not a direct measure of disk latency.'
add steal CPU 'CPU steal time' 'Percentage of sampled CPU time involuntarily spent waiting for the hypervisor.' 'top -b -n 2 -d 1' 'st' '%' 'Sustained steal can indicate host contention; zero does not guarantee absence of contention.'
add total Memory 'Total memory' 'Usable physical RAM reported by the guest.' 'free -m' 'mem2' 'MiB' 'This can differ from configured RAM because of reserved memory.'
add free Memory 'Free memory' 'RAM currently unused.' 'free -m' 'mem4' 'MiB' 'Low free memory alone does not indicate memory pressure.'
add available Memory 'Available memory' 'Estimated RAM available for new applications without swapping.' 'free -m' 'mem7' 'MiB' 'Includes an estimate of reclaimable memory.'
add swap Memory 'Used swap' 'Amount of swap currently occupied.' 'free -m' 'swap3' 'MiB' 'Occupied swap alone does not prove active swapping; inspect vmstat si/so.'
add disk Disk 'Root filesystem usage' 'Percentage of filesystem capacity reported as used for /.' 'df -P /' 'disk' '%' 'Filesystem capacity is different from disk I/O performance.'
add inode Disk 'Root inode usage' 'Percentage of filesystem inodes used for /.' 'df -Pi /' 'disk' '%' 'Inode exhaustion can prevent file creation even when space remains.'
add read DiskIO 'Read throughput' 'Read throughput of the selected device during the sample interval.' 'iostat -dxk -y 1 1' 'rkB/s' 'KiB/s' 'Throughput alone does not show whether a disk is saturated.'
add latency DiskIO 'Average read latency' 'Average time for read requests to complete, including queue and service time.' 'iostat -dxk -y 1 1' 'r_await' 'ms' 'Interpret latency alongside workload, throughput and queue depth.'
add rx Network 'RX errors' 'Cumulative receive errors on the selected interface.' 'ip -s link' 'RX' 'errors' 'Compare counter changes over time; a cumulative count is not an error rate.'
add tx Network 'TX errors' 'Cumulative transmit errors on the selected interface.' 'ip -s link' 'TX' 'errors' 'Compare counter changes over time and inspect the relevant interface.'
add threads Process 'Thread count' 'Number of threads in the selected process at capture time.' 'ps -eo pid,nlwp,comm --sort=-nlwp' 'threads' 'threads' 'Threads share process resources; many threads do not necessarily mean high CPU usage.'
number() { [[ $1 =~ ^[0-9]+([.][0-9]+)?$ ]]; }
capture() {
  local id=$1 parser=${parsers[$1]} raw target
  TARGET=''; ANSWER=''; OUTPUT=''
  # Commands are fixed strings from the internal question bank, never user input.
  local -a argv; read -ra argv <<< "${commands[$id]}"
  raw=$("${argv[@]}" 2>/dev/null) || return 1
  [[ -n $raw ]] || return 1
  OUTPUT=$raw
  case $parser in
    load) ANSWER=$(awk -F'load average: ' 'NF>1 {split($2,a,","); print a[1]}' <<< "$raw");;
    first) ANSWER=$(awk 'NR==1 {print $1}' <<< "$raw");;
    id|wa|st)
      OUTPUT=$(awk '/^top -/ {s=""} {s=s $0 ORS} END {printf "%s",s}' <<< "$raw")
      ANSWER=$(awk -v key="$parser" '/^%?Cpu\(s\):/ {gsub(/,/," "); for(i=2;i<=NF;i++) if($i==key) {print $(i-1); exit}}' <<< "$OUTPUT");;
    mem2|mem4|mem7) ANSWER=$(awk -v col="${parser#mem}" '/^Mem:/ {print $col}' <<< "$raw");;
    swap3) ANSWER=$(awk '/^Swap:/ {print $3}' <<< "$raw");;
    disk) ANSWER=$(awk 'NR==2 {gsub(/%/,"",$5); print $5}' <<< "$raw");;
    rkB/s|r_await)
      # Select first device with the requested numeric column in this report.
      target=$(awk -v key="$parser" '$1=="Device" || $1=="Device:" {c=0; for(i=2;i<=NF;i++) if($i==key)c=i; next} c && NF>=c && $c~/^[0-9]+([.][0-9]+)?$/ {print $1, $c; exit}' <<< "$raw")
      read -r TARGET ANSWER <<< "$target";;
    RX|TX)
      target=$(awk -v key="$parser" '/^[0-9]+: / {dev=$2; sub(/:$/,"",dev)} $1==key ":" && dev!="lo" {c=0; for(i=2;i<=NF;i++) if($i=="errors")c=i-1; if(c){getline; print dev,$c; exit}}' <<< "$raw")
      read -r TARGET ANSWER <<< "$target";;
    threads) target=$(awk 'NR==2 {print $1,$2}' <<< "$raw"); read -r TARGET ANSWER <<< "$target"; TARGET="PID $TARGET"; OUTPUT=$(awk 'NR<=15' <<< "$raw");;
  esac
  number "$ANSWER"
}
main() {
  local count input id asked=0 score=0 skipped=0
  local -a shuffled
  printf '=== LINUX VM RESOURCE QUIZ ===\n'
  while true; do
    read -rp 'Number of questions (1-10): ' count || return 1
    [[ $count =~ ^([1-9]|10)$ ]] && break
    echo 'Please enter an integer from 1 to 10.'
  done
  mapfile -t shuffled < <(printf '%s\n' "${ids[@]}" | shuf)
  for id in "${shuffled[@]}"; do
    (( asked >= count )) && break
    if ! capture "$id"; then ((skipped+=1)); continue; fi
    ((asked+=1))
    printf '\n--- Question %d/%d | %s ---\nMetric: %s\n%s\n\n$ %s\n%s\n' "$asked" "$count" "${sections[$id]}" "${names[$id]}" "${descriptions[$id]}" "${commands[$id]}" "$OUTPUT"
    [[ ${parsers[$id]} == id || ${parsers[$id]} == wa || ${parsers[$id]} == st ]] && echo '(Last top sample shown.)'
    [[ ${parsers[$id]} == threads ]] && echo '(First 15 lines shown.)'
    [[ -n $TARGET ]] && printf 'Target: %s\n' "$TARGET"
    while true; do
      read -rp "Enter ${names[$id]} (${units[$id]}, number only): " input || return 1
      number "$input" && break
      echo 'Enter a non-negative number using a decimal point if needed.'
    done
    if awk -v a="$input" -v b="$ANSWER" 'BEGIN {exit !(a+0==b+0)}'; then
      echo 'Correct!'; ((score+=1))
    else echo 'Incorrect.'; fi
    printf 'Expected: %s %s\nExplanation: %s\nScore: %d/%d\n' "$ANSWER" "${units[$id]}" "${notes[$id]}" "$score" "$asked"
  done
  printf '\n=== RESULT ===\nScore: %d/%d\n' "$score" "$asked"
  (( skipped > 0 )) && printf 'Unsupported/unparseable questions skipped: %d\n' "$skipped"
  if (( asked < count )); then echo 'Not enough supported metrics to reach the requested count.'; fi
  return 0
}
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  for tool in awk shuf; do command -v "$tool" >/dev/null || { echo "Required tool missing: $tool" >&2; exit 1; }; done
  main
fi