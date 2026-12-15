# Linux VM Resource Inspection: From Metrics to Bottlenecks

*DevOps Handbook #001 — Linux Fundamentals*

## Introduction

When a virtual machine becomes slow, increasing its CPU, memory, or disk resources may seem like the easiest solution. However, without understanding the actual bottleneck, adding resources may increase costs without improving performance.

In this article, we will explore how to inspect a Linux VM using common command-line tools, understand the metrics they report, and decide what to investigate next.

## 1. System overview

Start with a quick overview of the system:

```bash
uptime
```

The command shows the current time, uptime, logged-in users, and load averages over the last 1, 5, and 15 minutes. Linux load average reflects runnable tasks and tasks in uninterruptible sleep, often waiting for I/O. It is not a CPU percentage.

On a VM with four online logical CPUs, a sustained load of four could represent CPU demand matching capacity if the tasks are CPU-bound. A similar load could also result from blocked I/O. Compare load with CPU capacity and task states before drawing conclusions.

**Quiz metric:** 1-minute load average (number of tasks, averaged).

## 2. CPU inspection

```bash
getconf _NPROCESSORS_ONLN
top -b -n 2 -d 1
```

The first command reports online logical CPUs in the guest. Process affinity and CPU quotas can further limit usable capacity. The second collects two top reports, one second apart; use the last report for an interval-based CPU sample.

| Metric | Meaning |
|---|---|
| us | Time executing user-space code |
| sy | Time executing kernel code |
| ni | Time executing niced user processes |
| id | Idle CPU time, excluding I/O wait |
| wa | CPU time accounted as idle while I/O is outstanding |
| hi / si | Time handling hardware / software interrupts |
| st | Time involuntarily waiting for the hypervisor |

All CPU state values above are percentages. High idle time does not rule out a saturated single CPU. High I/O wait warrants investigating I/O, but does not directly measure storage latency. Sustained steal time may indicate hypervisor contention.

**Quiz metrics:** Online logical CPUs, idle, I/O wait, steal.

## 3. Memory inspection

```bash
free -m
vmstat 1 5
```

`free -m` reports memory in MiB (1 MiB = 1024² bytes).

| Metric | Meaning |
|---|---|
| total | Usable RAM reported by Linux |
| used | Memory classified as used by this version of free |
| free | RAM currently unused |
| shared | Memory mainly used by tmpfs |
| buff/cache | Buffers and cache, some of which may be reclaimable |
| available | Estimated RAM available for new applications without swapping |
| Swap used | Occupied swap space |

Linux uses RAM for caching to improve performance. Low free memory does not necessarily indicate memory pressure. Available memory is generally a more useful starting point. Occupied swap alone does not prove active swapping: check `si` and `so` in subsequent `vmstat` samples for swap activity.

**Quiz metrics:** Total memory, free memory, available memory, used swap.

## 4. Disk capacity

```bash
df -h /
df -P /
df -Pi /
lsblk
```

`df` reports mounted filesystem capacity, while `lsblk` lists block devices and their relationships. `df -P /` displays the usage percentage for the root filesystem; `df -Pi /` displays its inode usage percentage.

An inode stores filesystem metadata. Exhausting inodes can prevent file creation even if byte capacity remains. Filesystem capacity and disk performance are separate concerns.

**Quiz metrics:** Root filesystem usage and inode usage (%).

## 5. Disk I/O performance

```bash
iostat -dxk -y 1 1
```

This command requires the sysstat package. It reports extended device statistics over an interval and skips the initial since-boot report.

| Metric | Meaning |
|---|---|
| r/s, w/s | Read/write requests per second |
| rkB/s, wkB/s | Read/write throughput in KiB/s with -k |
| r_await, w_await | Average read/write request latency in milliseconds, including queue and service time |
| aqu-sz | Average request queue length |
| %util | Percentage of elapsed time with I/O requests in progress |

High latency together with a growing queue can suggest a storage bottleneck. Throughput alone does not establish saturation. On parallel devices and virtual storage, %util alone is not a reliable capacity limit. Inspect the device relevant to the workload; the quiz names a device selected from the report for reading practice.

**Quiz metrics:** Read throughput and average read latency.

## 6. Network inspection

```bash
ip -s link
ss -s
```

`ip -s link` displays interface counters, including received (RX) and transmitted (TX) bytes, packets, errors and drops. `ss -s` summarizes socket statistics.

RX/TX errors are cumulative counters, not rates. Compare snapshots over time to see whether errors are increasing. Drops and errors are different indicators; inspect the relevant interface and network path before concluding that the network is the bottleneck.

**Quiz metrics:** RX errors and TX errors on a named non-loopback interface.

## 7. Process inspection

```bash
ps -eo pid,nlwp,comm --sort=-nlwp
top
```

A process can contain multiple threads. Threads share process resources but can have separate execution states. The `NLWP` column shows the number of threads in a process. A large thread count does not necessarily indicate high CPU usage. Use `top` and process states to investigate workloads responsible for resource pressure.

**Quiz metric:** Thread count of a named PID.

## 8. Putting the metrics together

Start with the symptom, inspect the system overview, then investigate the relevant resources and processes. The USE method provides three useful questions for each resource: utilization (how busy is it?), saturation (is work waiting?), and errors (are failures occurring?).

| Observation | Next investigation |
|---|---|
| High load, high CPU usage | Per-CPU usage and busy processes |
| High load, low CPU usage | Blocked tasks, I/O latency and queues |
| Low free RAM, high available RAM | Check trends before assuming pressure |
| Low available RAM, active swap | Memory-consuming processes and workload |
| Full root filesystem or inodes | Filesystem usage and file counts |
| High I/O latency, growing queue | Storage device and workload |
| Increasing network errors | Interface and network path |

These are starting hypotheses, not proof of root cause. Collect multiple samples during the symptom, make a targeted change, then measure again.

## 9. Interactive lab

Copy `vm-resource-quiz.sh` to a Linux VM and run:

```bash
chmod +x vm-resource-quiz.sh
./vm-resource-quiz.sh
```

Choose 1–10 questions. The script randomly selects distinct metrics from sections 1–7, explains each metric, captures a command output, displays that same snapshot, asks for a numeric answer and compares it with the extracted value. Enter numbers without units or percent signs; decimals are accepted. Unsupported commands or unparseable metrics are skipped. The quiz is read-only and does not need sudo. It requires Bash 4+ and typical Linux utilities; sysstat is optional for disk I/O questions.

The lab trains metric identification, not root-cause diagnosis. A correct numeric answer does not establish whether a VM is healthy.

## Key takeaways

Inspect before scaling. Understand the difference between utilization, saturation and errors. Distinguish capacity from performance. Compare multiple metrics and validate your conclusions using observations over time.

## Further reading

- [The USE Method — Brendan Gregg](https://www.brendangregg.com/usemethod.html)
- Local Linux manuals: `man uptime`, `man top`, `man free`, `man vmstat`, `man df`, `man iostat`, `man ip-link`, `man ps`.