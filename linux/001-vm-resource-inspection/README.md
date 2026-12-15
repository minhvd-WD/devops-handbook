# Linux VM Resource Inspection: From Metrics to Bottlenecks

*DevOps Handbook #001 — Linux Fundamentals · Version 2.1*

## Introduction

When a virtual machine becomes slow, increasing its CPU, memory, or disk resources may seem like the easiest solution. However, without understanding the actual bottleneck, adding resources may increase costs without improving performance.

In this article, we will explore how to inspect a Linux VM using common command-line tools, understand the metrics they report, and decide what to investigate next.


## Running example: a slow PostgreSQL VM

Imagine an API whose p95 response time rises from 120 ms to 1.8 s during peak traffic. PostgreSQL queries start timing out. The team proposes adding CPU and RAM.

The database runs on a Linux VM with 4 vCPUs, 8 GiB RAM, a 30 GiB root filesystem and a 100 GiB data volume mounted at `/data`. PostgreSQL data and WAL are on that volume. Our goal is to identify which resource is limiting request completion before changing the VM.

All outputs in this running example are **synthetic teaching data**, collected conceptually during the same incident. They are abbreviated, not a recording from a real production system.

### Diagram 1 — VM resource architecture

First, understand what the VM does. An application sends a SQL request over the network to a PostgreSQL backend process. That process uses CPU to execute instructions and RAM for working data and cache. It requests storage I/O when necessary.

```mermaid
flowchart TD
    A["Application / SQL client"] <-->|"SQL request and result"| N
    subgraph VM["Linux VM"]
        N["Network interface"] <--> P["PostgreSQL backend process"]
        P <-->|"Execute instructions"| C["CPU"]
        P <-->|"Working data and cache"| M["RAM"]
        P <-->|"Read or write when needed"| Q["Block I/O layer"]
        Q <--> D["Virtual disk: data files and WAL"]
    end
```

Read this diagram as a **resource relationship map**, not a mandatory sequence of steps. CPU and RAM work together during query execution. A cached read may avoid physical storage I/O, whereas a durable transaction may need to wait for WAL to be flushed. The arrows show interactions, not timing.

### Diagram 2 — Resource metrics map

Now switch to the DevOps perspective: what can we measure to find out why the same VM is slow?

```mermaid
flowchart TD
    S["Slow VM / database"] --- L["System overview<br/>Load average: how many tasks are runnable or blocked?"]
    L --- C["CPU<br/>us, sy, id, wa, st<br/>Execution, idle, I/O wait, steal"]
    L --- M["Memory<br/>free, available, swap, si/so<br/>Memory pressure"]
    L --- F["Disk capacity<br/>Use%, inode usage<br/>Space and file creation"]
    L --- D["Disk I/O<br/>IOPS, throughput, await, aqu-sz, util<br/>Storage performance"]
    L --- N["Network<br/>RX/TX errors, drops, sockets<br/>Communication signals"]
    L --- P["Processes<br/>PID, CPU, state, NLWP<br/>Which workload is affected?"]
```

The lines group inspection topics; they are **not request paths or causal arrows**. Load average is a system-wide signal of runnable tasks and tasks in uninterruptible sleep, not a breakdown of these resources. Each resource group answers a different question.

| Question | Start with |
|---|---|
| Is the system busy or are tasks waiting? | `uptime`, `vmstat` |
| Is CPU execution capacity exhausted? | `top`, per-CPU usage |
| Is the VM under memory pressure? | `free -m`, `vmstat` |
| Can applications still store data and create files? | `df -h`, `df -i` |
| Is storage completing requests fast enough? | `iostat -dxk` |
| Are there signs of network problems? | `ip -s link`, `ss` |
| Which workload is consuming or waiting for resources? | `ps`, `top`, `pidstat` |

### Inspection roadmap

We will use the same three questions at every step: **What do we observe? What does it mean? What should we check next?** Follow the steps even if one resource looks suspicious: multiple bottlenecks can coexist.

```mermaid
flowchart TD
    A["Symptom: slow queries and API responses"] --> B["1. System overview: load and CPU count"]
    B --> C["2. CPU: execution, idle, wait, steal"]
    C --> D["3. Memory: available and swap activity"]
    D --> E["4. Disk capacity: space and inodes"]
    E --> F["5. Disk I/O: latency, queues, throughput"]
    F --> G["6. Network: errors, drops, connections"]
    G --> H["7. Processes: identify affected workload"]
    H --> I["Correlate evidence and test a targeted change"]
    I --> J{"Latency and resource metrics improve?"}
    J -->|"Yes"| K["Validate under comparable traffic"]
    J -->|"No"| B
```

## 1. System overview

Start with a quick overview of the system:

```bash
uptime
```

The command shows the current time, uptime, logged-in users, and load averages over the last 1, 5, and 15 minutes. Linux load average reflects runnable tasks and tasks in uninterruptible sleep, often waiting for I/O. It is not a CPU percentage.

On a VM with four online logical CPUs, a sustained load of four could represent CPU demand matching capacity if the tasks are CPU-bound. A similar load could also result from blocked I/O. Compare load with CPU capacity and task states before drawing conclusions.

### In our scenario

```text
14:20:00 up 21 days,  2 users,  load average: 9.80, 8.40, 7.20
```

Demand has increased, and the 1-minute load is above the VM's four logical CPUs. But load includes uninterruptible tasks as well as runnable tasks, so we cannot tell whether CPUs are saturated or tasks are blocked. Next, inspect CPU states.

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

### In our scenario

```text
$ getconf _NPROCESSORS_ONLN
4

$ top -b -n 2 -d 1
# Last CPU summary only:
%Cpu(s): 8.0 us, 5.0 sy, 0.0 ni, 35.0 id, 52.0 wa, 0.0 hi, 0.0 si, 0.0 st
```

Think of this as 100 units of aggregate CPU time: 13 executing code, 35 idle, and 52 accounted as I/O wait. These are time categories, not percentages of requests. There is no strong evidence of aggregate CPU execution saturation in this sample. High wait makes I/O a priority hypothesis. Check individual cores with `mpstat -P ALL 1 5` if sysstat is installed; a busy single core could still be hidden by the aggregate.

Before blaming storage, check whether memory pressure could be driving extra I/O.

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

### In our scenario

```text
$ free -m
              total  used  free  shared  buff/cache  available
Mem:           8192  2600   300      80        5292       5400
Swap:          2048   256  1792

$ vmstat 1 5
# Selected columns, interval samples only:
 r  b  si  so
 1  8   0   0
 2  7   0   0
 1  9   0   0
 1  8   0   0
```

Only 300 MiB is completely unused, yet roughly 5.3 GiB is estimated available. Swap has occupied space, but the sampled swap-in and swap-out rates are zero. The `b` column shows tasks blocked waiting for I/O; `r` shows runnable tasks. This supports the waiting hypothesis rather than sustained memory pressure. It does not rule out intermittent pressure or application-specific memory limits.

Next, check the filesystems used by PostgreSQL.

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

### In our scenario

```text
$ df -h / /data
Filesystem      Size  Used Avail Use% Mounted on
/dev/vda1        30G    9G   21G  30% /
/dev/vdb1       100G   40G   60G  40% /data

$ df -Pi / /data
Filesystem       Inodes  IUsed    IFree IUse% Mounted on
/dev/vda1       1966080  82000  1884080    5% /
/dev/vdb1       6553600 131072  6422528    2% /data
```

Neither filesystem is close to running out of space or inodes. Use `lsblk` or `findmnt -T /data` to map the database filesystem to its underlying device. Here it is `vdb`.

A disk can have plenty of free space and still process requests slowly. We now need performance metrics for that device.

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

### In our scenario

```text
$ iostat -dxk -y 1 1
# Selected columns:
Device  r/s  w/s  rkB/s  wkB/s  r_await  w_await  aqu-sz  %util
vda       2    3     16     24      1.0      2.0    0.01    1.0
vdb      80  120   1280   1920     45.0     70.0   12.00   95.0
```

Imagine requests entering a queue before being served by storage. IOPS counts completed requests per second; throughput counts their data volume per second; await measures elapsed time per request, including queue and service time; aqu-sz describes the average number of outstanding requests. %util measures time with I/O in progress, not remaining capacity.

The data volume has much higher latency than the root disk and around 12 outstanding requests on average. Together with the earlier blocked tasks and I/O wait, this makes the storage path the leading bottleneck hypothesis. A queue is not inherently bad; compare with normal latency, device capabilities, and repeated samples such as `iostat -dxk -y 1 5`.

Next, inspect network signals and identify which workload is waiting for or generating I/O.

**Quiz metrics:** Read throughput and average read latency.

## 6. Network inspection

```bash
ip -s link
ss -s
```

`ip -s link` displays interface counters, including received (RX) and transmitted (TX) bytes, packets, errors and drops. `ss -s` summarizes socket statistics.

RX/TX errors are cumulative counters, not rates. Compare snapshots over time to see whether errors are increasing. Drops and errors are different indicators; inspect the relevant interface and network path before concluding that the network is the bottleneck.

### In our scenario

```text
$ ip -s link show dev eth0
# Selected counters from two observations, 10 seconds apart:
             RX errors  RX drops  TX errors  TX drops
Sample 1             0         2          0         0
Sample 2             0         2          0         0
```

The counters are unchanged, so these samples do not show new interface errors or drops. That weakens the local interface-error hypothesis, but does not rule out congestion, retransmissions, remote network problems, or connection pool exhaustion. If symptoms warrant it, inspect `ss -ti` and measure latency along the actual client-to-database path.

Now connect the system-level observations to processes.

**Quiz metrics:** RX errors and TX errors on a named non-loopback interface.

## 7. Process inspection

```bash
ps -eo pid,nlwp,comm --sort=-nlwp
top
```

A process can contain multiple threads. Threads share process resources but can have separate execution states. The `NLWP` column shows the number of threads in a process. A large thread count does not necessarily indicate high CPU usage. Use `top` and process states to investigate workloads responsible for resource pressure.

### In our scenario

```bash
ps -eo pid,stat,nlwp,comm
pidstat -d 1 5
```

```text
# Selected process rows:
 PID STAT NLWP COMMAND
1421 S       1 postgres
1724 D       1 postgres
1725 D       1 postgres
1726 D       1 postgres
```

Several PostgreSQL backends are in state D (uninterruptible sleep), which is consistent with the blocked tasks observed earlier. D state alone does not identify the exact wait or prove that a particular process generates the most I/O. PostgreSQL typically uses multiple backend processes rather than one thread per connection in a single process.

Use `pidstat -d 1 5` (sysstat) to inspect per-process I/O, and correlate PostgreSQL wait events, query timings and storage telemetry during the slowdown. This connects the VM-level symptoms to the database workload.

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

### Diagram 3 — How a storage bottleneck can affect other metrics

Return to the running example after inspecting all seven resource groups. Imagine that PostgreSQL issues I/O requests faster than the storage path can complete them for a sustained period.

```mermaid
flowchart TD
    P["PostgreSQL issues reads and writes"] --> Q["Outstanding block I/O requests"]
    Q --> D["Storage completes I/O slowly"]
    D --> W["Requests take longer to complete"]
    W --> A["Disk await increases"]
    W --> B["Outstanding requests may accumulate: aqu-sz rises"]
    W --> C["Some database tasks block waiting for I/O"]
    C --> E["More tasks in D state can raise load average"]
    C --> F["Idle CPU time with outstanding I/O may raise wa"]
    C --> G["Query completion slows"]
    G --> H["API response latency increases"]
```

Read the solid arrows here as **possible causal relationships**. In this example, they connect storage, process, CPU and system-level observations. They are not universal rules: a slow disk does not guarantee high I/O wait, and high load or D state alone does not prove a storage bottleneck. Other workloads may keep CPUs busy while database tasks wait.

The key distinction is that available RAM and free filesystem space measure capacity, while await and outstanding I/O describe performance. Correlate samples taken during the same symptom before deciding what to change.

### Example conclusion: what would we do?

| Evidence from the running example | Interpretation |
|---|---|
| Load 9.8, 4 vCPUs, 13% CPU execution time | High load is not explained by aggregate CPU execution alone |
| 52% I/O wait and 7–9 blocked tasks | Work appears to be waiting |
| 5,400 MiB available RAM, no sampled swap activity | No strong evidence of sustained RAM pressure |
| Data filesystem 40% used, 2% inodes used | Capacity exhaustion is unlikely |
| Data disk read/write await 45/70 ms, average queue 12 | Storage latency is the strongest current lead |
| Interface error/drop counters unchanged | No observed increase in these local counters |
| PostgreSQL backends in D state | Database workload is affected; investigate its waits |

**Working diagnosis:** storage I/O is the leading bottleneck, not a proven root cause. Do not immediately add CPU, RAM, or disk capacity. Determine whether the latency comes from workload demand, storage limits, competing I/O, or the underlying storage service. Compare PostgreSQL wait events and device metrics against the normal baseline.

If the evidence confirms a storage limit, test a targeted intervention (for example, addressing an I/O-heavy query or increasing provisioned storage performance if supported). Validate using comparable traffic: query/API p95 latency, timeout rate, disk await, queue length and load average. A successful infrastructure change must improve the workload symptom, not merely change a metric.

## 9. Interactive lab

Copy `vm-resource-quiz.sh` to a Linux VM and run:

```bash
chmod +x vm-resource-quiz.sh
./vm-resource-quiz.sh
```

Choose 1–10 questions. The script randomly selects distinct metrics from sections 1–7, explains each metric, captures a command output, displays that same snapshot, asks for a numeric answer and compares it with the extracted value. Enter numbers without units or percent signs; decimals are accepted. Unsupported commands or unparseable metrics are skipped. The quiz is read-only and does not need sudo. It requires Bash 4+ and typical Linux utilities; sysstat is optional for disk I/O questions.

The lab trains metric identification, not root-cause diagnosis. A correct numeric answer does not establish whether a VM is healthy.

## 10. Q&A — Practical troubleshooting

The goal is to explain the metrics in your own words and decide what to inspect next. These are illustrative snapshots, not actual incident data. Write your answers before looking for solutions. For each case, explain the observations, propose the next commands and state what evidence would justify an infrastructure change.

### Q1. Slow application despite available CPU capacity

A VM has 8 online logical CPUs. An application is responding slowly, and the team suggests adding more vCPUs.

```text
load average: 1.20, 1.10, 1.05
%Cpu(s): 12.5 us, 0.0 sy, 0.0 ni, 87.5 id, 0.0 wa, 0.0 hi, 0.0 si, 0.0 st

 PID  %CPU  COMMAND
 842  100.0 app
```

- How can a process show 100% CPU while the VM still has 87.5% idle CPU?
- What does the load average tell you in this case?
- Which commands and metrics would you check before deciding whether to add vCPUs?

**My answer:**

<!-- Write your answer here. -->

### Q2. Low free memory — should we add RAM?

A VM reports the following memory usage. The team is concerned because free RAM is low.

```text
              total  used  free  shared  buff/cache  available
Mem:           8192  2500   200      80        5492       5692
Swap:          2048   512  1536

vmstat (interval samples):
 si  so
  0   0
  0   0
  0   0
```

- What is the difference between free and available memory?
- Does occupied swap mean the system is actively swapping?
- Is there sufficient evidence to add RAM? What would you monitor next?

**My answer:**

<!-- Write your answer here. -->

### Q3. High load, slow database, but plenty of disk space

A database on a 4-vCPU VM is responding slowly. The following observations are collected during the slowdown.

```text
load average: 9.80, 8.40, 7.20
%Cpu(s): 8.0 us, 5.0 sy, 0.0 ni, 35.0 id, 52.0 wa, 0.0 hi, 0.0 si, 0.0 st

Filesystem      Size  Used Avail Use% Mounted on
/dev/vdb1       100G   40G   60G  40% /data

Device  r/s  w/s  r_await  w_await  aqu-sz  %util
vdb      80  120     45.0     70.0    12.0   95.0
```

- Why can load average be high even though relatively little CPU time is spent executing code?
- Does 60 GB of available disk space rule out a storage performance problem? Explain the I/O metrics.
- What would you inspect next to confirm the bottleneck, identify the affected workload and choose an appropriate action?

**My answer:**

<!-- Write your answer here. -->

## Key takeaways

Inspect before scaling. Understand the difference between utilization, saturation and errors. Distinguish capacity from performance. Compare multiple metrics and validate your conclusions using observations over time.

## Further reading

- [The USE Method — Brendan Gregg](https://www.brendangregg.com/usemethod.html)
- Local Linux manuals: `man uptime`, `man top`, `man free`, `man vmstat`, `man df`, `man iostat`, `man ip-link`, `man ps`.