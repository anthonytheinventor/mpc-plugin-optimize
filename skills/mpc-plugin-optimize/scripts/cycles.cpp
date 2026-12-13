// cycles.cpp: drive.cpp with the processor's own counters running during the plugin's process calls.
// cycles.sh builds it, runs it on an MPC and reads the result. Not run by itself.
//   MPC_OPT_CYCLES=count   totals: cycles, instructions, mispredicted branches, cache misses
//   MPC_OPT_CYCLES=sample  where the cycles went: the program's address every so many cycles
// Only the process calls from block 200 on are measured, on the calling thread, so building the
// plugin's tables at start-up does not count. With MPC_OPT_MARK=all, parameter writes and events are
// measured too. The result goes to the file named in MPC_OPT_CYCLES_OUT.
// MPC_OPT_CYCLES_CLOCK=1 samples by a timer in place of the cycle counter, to try the program on a
// computer whose counters cannot be read.
#include <link.h>
#include <linux/perf_event.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <unistd.h>
#include <cerrno>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <string>

namespace cycles
{
enum { Warm = 200, PageBytes = 4096, Pages = 256, Period = 30011 };   // an odd period, so it does not keep step with a loop
struct Event { const char* name; unsigned type; unsigned long long config; };
// ARMv7 event numbers; the Cortex-A17 counts the cycles and six more events at once
static const Event events[] = { { "cycles", PERF_TYPE_RAW, 0x11 }, { "instructions", PERF_TYPE_RAW, 0x08 }, { "mispredicts", PERF_TYPE_RAW, 0x10 },
                                { "l1d-misses", PERF_TYPE_RAW, 0x03 }, { "l1i-misses", PERF_TYPE_RAW, 0x01 }, { "l2-misses", PERF_TYPE_RAW, 0x17 } };
enum { Events = 6 };
static int fd[Events] = { -1, -1, -1, -1, -1, -1 };
static bool sampling = false, ready = false;
static char* ring = nullptr;
static uint64_t tail = 0;
static long blocks = 0, lost = 0;
static std::map<uint64_t, long> seen;

static int open(const Event& e, int leader)
{
    perf_event_attr a;
    memset(&a, 0, sizeof a);
    a.size = sizeof a;
    a.type = e.type;
    a.config = e.config;
    a.disabled = leader < 0;
    a.exclude_kernel = 1;
    a.exclude_hv = 1;
    a.read_format = PERF_FORMAT_TOTAL_TIME_ENABLED | PERF_FORMAT_TOTAL_TIME_RUNNING;
    if (sampling)
    {
        a.sample_period = getenv("MPC_OPT_CYCLES_CLOCK") != nullptr ? 100000 : Period;
        a.sample_type = PERF_SAMPLE_IP;
        a.wakeup_events = 1000000;
    }
    return (int)syscall(SYS_perf_event_open, &a, 0, -1, leader, 0);
}
static void fail(const char* what)
{
    std::fprintf(stderr, "cycles: %s: %s\n", what, strerror(errno));
    _exit(3);
}
static void setUp()
{
    ready = true;
    const char* mode = getenv("MPC_OPT_CYCLES");
    sampling = mode != nullptr && strcmp(mode, "sample") == 0;
    if (!sampling)
    {
        for (int i = 0; i < Events; ++i)
            if ((fd[i] = open(events[i], i == 0 ? -1 : fd[0])) < 0 && i < 2) fail("the counters cannot be read here");
        return;
    }
    const Event clock = { "clock", PERF_TYPE_SOFTWARE, PERF_COUNT_SW_TASK_CLOCK };
    if ((fd[0] = open(getenv("MPC_OPT_CYCLES_CLOCK") != nullptr ? clock : events[0], -1)) < 0) fail("the cycle counter cannot be read here");
    void* m = mmap(nullptr, (Pages + 1) * PageBytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd[0], 0);
    if (m == MAP_FAILED) fail("no room for the samples");
    ring = (char*)m;
}
static void take(uint64_t at, void* to, size_t bytes)
{
    const char* data = ring + PageBytes;
    for (size_t i = 0; i < bytes; ++i) ((char*)to)[i] = data[(at + i) % ((uint64_t)Pages * PageBytes)];
}
static void drain()
{
    auto* page = (perf_event_mmap_page*)ring;
    const uint64_t head = page->data_head;
    __sync_synchronize();
    while (tail < head)
    {
        perf_event_header h;
        take(tail, &h, sizeof h);
        if (h.type == PERF_RECORD_SAMPLE) { uint64_t ip; take(tail + sizeof h, &ip, sizeof ip); ++seen[ip]; }
        else if (h.type == PERF_RECORD_LOST) { uint64_t n[2]; take(tail + sizeof h, n, sizeof n); lost += (long)n[1]; }
        tail += h.size;
    }
    __sync_synchronize();
    page->data_tail = tail;
}
// Which file an address belongs to, and the address that file's own symbols and listing use for it.
struct Place { uintptr_t at; std::string file; uintptr_t inFile; };
static int find(dl_phdr_info* info, size_t, void* data)
{
    Place& p = *(Place*)data;
    for (int i = 0; i < info->dlpi_phnum; ++i)
    {
        const auto& s = info->dlpi_phdr[i];
        if (s.p_type != PT_LOAD || p.at < info->dlpi_addr + s.p_vaddr || p.at >= info->dlpi_addr + s.p_vaddr + s.p_memsz) continue;
        p.file = info->dlpi_name != nullptr && info->dlpi_name[0] != 0 ? info->dlpi_name : "host";
        p.inFile = p.at - info->dlpi_addr;
        return 1;
    }
    return 0;
}
static void finish()
{
    const char* path = getenv("MPC_OPT_CYCLES_OUT");
    FILE* f = path != nullptr ? std::fopen(path, "w") : stdout;
    if (f == nullptr) fail("cannot write the result");
    std::fprintf(f, "blocks %ld\n", blocks);
    if (!sampling)
        for (int i = 0; i < Events; ++i)
        {
            uint64_t r[3] = {};
            if (fd[i] < 0 || read(fd[i], r, sizeof r) != (ssize_t)sizeof r || r[2] == 0) { std::fprintf(f, "%s none\n", events[i].name); continue; }
            std::fprintf(f, "%s %.0f\n", events[i].name, (double)r[0] * (double)r[1] / (double)r[2]);   // (scaled up, where the counters had to take turns)
        }
    else
    {
        std::fprintf(f, "lost %ld\n", lost);
        for (const auto& s : seen)
        {
            Place p{ (uintptr_t)s.first, "other", (uintptr_t)s.first };
            dl_iterate_phdr(find, &p);
            std::fprintf(f, "at %s %lx %ld\n", p.file.substr(p.file.rfind('/') + 1).c_str(), (unsigned long)p.inFile, s.second);
        }
    }
    if (f != stdout) std::fclose(f);
}
}

extern "C" __attribute__((noinline, used)) void icMark(int b)
{
    if (!cycles::ready) { cycles::setUp(); atexit(cycles::finish); }
    if (b < cycles::Warm) return;
    ++cycles::blocks;
    ioctl(cycles::fd[0], PERF_EVENT_IOC_ENABLE, 0);
}
extern "C" __attribute__((noinline, used)) void icEnd(int b)
{
    if (b < cycles::Warm) return;
    ioctl(cycles::fd[0], PERF_EVENT_IOC_DISABLE, 0);
    if (cycles::sampling) cycles::drain();
}
#define MPC_OPT_HOOKS
#include "drive.cpp"
