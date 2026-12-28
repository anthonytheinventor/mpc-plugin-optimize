// order.cpp: the search behind order.py, which builds and runs it. Not run by itself.
//
// Reads one block of instructions and what depends on what, and looks for the order a Cortex-A17 gets
// through quickest: simulated annealing over a small model of the processor, moving one instruction at
// a time. Prints the orders found, best first, one per line.
//   order <seed> <seconds> <registers> <places>
//
// The model: two instructions enter per cycle, but a load or a store takes the room of one and a half.
// 72 can be under way, one float operation on a d register starts per cycle and two bit operations do,
// a divide or square root (one lane) starts when the divider is free, 2 cycles before the last one ends,
// and <places> NEON instructions can wait for what they need before the next one holds up everything
// behind it. Loads and stores run in the order written, 8 loads in 5 cycles or one store a cycle. The
// latencies come from order.py. The room, the places and the latency of a load are the numbers that fit
// 17 blocks timed on an MPC One+ (3 % off; with two loads or stores a cycle it was 19 %), not measured
// properties of the chip: see assembly.md.
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <mutex>
#include <random>
#include <thread>
#include <vector>

enum Kind { Core, Float, Bits, Load, Store, ToCore, Divide };
struct Item
{
    int kind, latency, sum;             // sum: 2 = a multiply-add, 1 = a multiply (how early a multiply-add can take its result as the running sum)
    std::vector<int> reads, sums, writes;   // values needed at the start; needed as the running sum; made
    int loadCell, storeCell;            // the memory read or written, -1 for none
    std::vector<int> liveReads, liveWrites; // the same for d registers only, to count how many are in use
    std::vector<int> before, after;     // what must stay before and after this one
};
static int count, values, cells, limit, places;
static std::vector<Item> items;
enum { UnderWay = 72, Top = 1 << 16 };

static int number() { int x; if (std::scanf("%d", &x) != 1) std::exit(3); return x; }
static std::vector<int> numbers() { std::vector<int> v((size_t)number()); for (int& x : v) x = number(); return v; }

struct Model
{
    std::vector<float> ready, memory, ring;
    std::vector<int> madeBy;
    std::vector<unsigned char> floats, bits, divider;
    int used = Top - 1;
    Model() : ready((size_t)values + 1), memory((size_t)cells + 1), madeBy((size_t)values + 1), floats(Top), bits(Top), divider(Top) {}
    static int start(std::vector<unsigned char>& unit, float earliest, int cycles, int width)
    {
        int at = (int)std::ceil(earliest - 1e-3f);
        for (;;)
        {
            int j = 0;
            while (j < cycles && unit[(size_t)(at + j)] < width) ++j;
            if (j == cycles) break;
            at += j + 1;
        }
        for (int j = 0; j < cycles; ++j) unit[(size_t)(at + j)]++;
        return at;
    }
    // cycles per turn when the block runs <turns> times in a row, counted from turn <from>
    float run(const std::vector<int>& order, int turns, int from)
    {
        std::fill(floats.begin(), floats.begin() + used + 1, 0);
        std::fill(bits.begin(), bits.begin() + used + 1, 0);
        std::fill(divider.begin(), divider.begin() + used + 1, 0);
        std::fill(ready.begin(), ready.end(), 0.0f);
        std::fill(memory.begin(), memory.end(), 0.0f);
        std::fill(madeBy.begin(), madeBy.end(), 0);
        ring.assign(UnderWay, 0.0f);
        float waiting[32] = {}, clock = 0.0f, memoryUnit = 0.0f, done = 0.0f, mark = 0.0f;
        int head = 0;
        for (int t = 0; t < turns; ++t)
        {
            if (t == from) mark = done;
            for (int k : order)
            {
                const Item& i = items[(size_t)k];
                clock = std::max(clock + (i.kind == Load || i.kind == Store ? 0.75f : 0.5f), ring[(size_t)head]);
                const bool neon = i.kind == Float || i.kind == Bits || i.kind == ToCore || i.kind == Divide;
                float* place = std::min_element(waiting, waiting + places);
                if (neon) clock = std::max(clock, *place);
                float st = clock + 1.0f;
                for (int r : i.reads) st = std::max(st, ready[(size_t)r]);
                for (int r : i.sums) st = std::max(st, ready[(size_t)r] - (madeBy[(size_t)r] == 2 ? 4.0f : madeBy[(size_t)r] == 1 ? 3.0f : 0.0f));
                if (i.loadCell >= 0) st = std::max(st, memory[(size_t)i.loadCell]);
                int at;
                switch (i.kind)
                {
                    case Float:  at = start(floats, st, 1, 1); break;
                    case Bits:   at = start(bits, st, 1, 2); break;
                    case ToCore: at = start(bits, st, 4, 2); break;
                    case Divide: at = start(divider, st, i.latency - 2, 1); break;
                    case Load:   st = std::max(st, memoryUnit); memoryUnit = st + 0.625f; at = (int)std::ceil(st - 1e-3f); break;
                    case Store:  { const float from = std::max(clock + 1.0f, memoryUnit); memoryUnit = from + 1.0f; at = (int)std::ceil(from - 1e-3f); break; }
                    default:     at = (int)st; break;
                }
                float end = (float)(at + i.latency);
                if (neon) *place = (float)at;
                if (i.kind == Store) { end = std::max((float)at, st) + 1.0f; memory[(size_t)i.storeCell] = st + 1.0f; }
                for (int r : i.writes) { ready[(size_t)r] = end; madeBy[(size_t)r] = i.sum; }
                done = std::max(done, end);
                ring[(size_t)head] = done;
                if (++head == UnderWay) head = 0;
                if (end > Top - 200) { used = Top - 1; return 1e9f; }
            }
        }
        used = std::min((int)Top - 1, (int)done + 64);
        return (done - mark) / (float)(turns - from);
    }
};

struct Registers
{
    std::vector<char> live;
    long over = 0;                      // by how much the limit is passed, summed over the block
    int most(const std::vector<int>& order)
    {
        live.assign((size_t)values + 1, 0);
        int now = 0, top = 0;
        over = 0;
        for (size_t q = order.size(); q-- > 0;)
        {
            const Item& i = items[(size_t)order[q]];
            int here = now;
            for (int r : i.liveWrites) if (!live[(size_t)r]) ++here;
            for (int r : i.liveWrites) if (live[(size_t)r]) { live[(size_t)r] = 0; --now; }
            for (int r : i.liveReads) if (!live[(size_t)r]) { live[(size_t)r] = 1; ++now; }
            here = std::max(here, now);
            top = std::max(top, here);
            over += std::max(0, here - limit);
        }
        return top;
    }
};

int main(int argc, char** argv)
{
    if (argc < 5) return 2;
    const unsigned seed = (unsigned)std::atoi(argv[1]);
    const double seconds = std::atof(argv[2]);
    limit = std::atoi(argv[3]);
    places = std::max(1, std::min(32, std::atoi(argv[4])));
    count = number(); values = number(); cells = number();
    items.resize((size_t)count);
    for (Item& i : items)
    {
        i.kind = number(); i.latency = number(); i.sum = number();
        i.reads = numbers(); i.sums = numbers(); i.writes = numbers();
        i.loadCell = number(); i.storeCell = number();
        i.liveReads = numbers(); i.liveWrites = numbers();
    }
    for (int n = number(); n > 0; --n)
    {
        const int a = number(), b = number();
        items[(size_t)a].after.push_back(b);
        items[(size_t)b].before.push_back(a);
    }
    const int turns = count > 450 ? 2 : 6, from = count > 450 ? 1 : 2;
    std::vector<int> given((size_t)count);
    for (int i = 0; i < count; ++i) given[(size_t)i] = i;
    { Model m; Registers r; const int top = r.most(given); std::fprintf(stderr, "as given: %.0f cycles, %d d registers\n", m.run(given, turns, from), top); }
    if (seconds <= 0) return 0;

    std::mutex lock;
    std::vector<std::pair<double, std::vector<int>>> found;
    auto search = [&](unsigned id)
    {
        std::mt19937 random(seed * 100 + id);
        auto unit = [&] { return (random() >> 8) / 16777216.0; };
        Model m; Registers r;
        auto cycles = [&](const std::vector<int>& o) { return m.run(o, turns, from) + 0.1 * m.run(o, 1, 0); };
        std::vector<int> order = given, best, place((size_t)count);
        double now = cycles(order), bestCycles = 1e18;
        if (r.most(order) <= limit) { best = order; bestCycles = now; }
        long over = r.over;
        const auto t0 = std::chrono::steady_clock::now();
        for (;;)
        {
            const double part = std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count() / seconds;
            if (part >= 1) break;
            const double heat = 4.0 * std::pow(0.03, part);
            // passing the register limit costs more and more: a hard limit leaves the search stuck
            const double weight = 0.15 * std::pow(40.0, std::min(1.0, part * 1.3));
            const int q = (int)(random() % (unsigned)count), x = order[(size_t)q];
            for (int j = 0; j < count; ++j) place[(size_t)order[(size_t)j]] = j;
            int lo = 0, hi = count - 1;
            for (int b : items[(size_t)x].before) lo = std::max(lo, place[(size_t)b] + 1);
            for (int b : items[(size_t)x].after) hi = std::min(hi, place[(size_t)b] - 1);
            if (hi <= lo) continue;
            const double z = unit();
            const int to = std::max(lo, std::min(hi, q + (unit() < 0.5 ? -1 : 1) * (int)(1 + z * z * 50)));
            if (to == q) continue;
            order.erase(order.begin() + q); order.insert(order.begin() + to, x);
            const int top = r.most(order);
            const double next = cycles(order), change = next - now + weight * (double)(r.over - over);
            if (change <= 0 || unit() < std::exp(-change / heat))
            {
                now = next; over = r.over;
                if (top <= limit && now < bestCycles - 1e-6) { bestCycles = now; best = order; }
            }
            else { order.erase(order.begin() + to); order.insert(order.begin() + q, x); }
        }
        std::lock_guard<std::mutex> hold(lock);
        if (!best.empty()) found.push_back({ bestCycles, best });
    };
    std::vector<std::thread> threads;
    const unsigned n = std::max(2u, std::min(8u, std::thread::hardware_concurrency()));
    for (unsigned i = 0; i < n; ++i) threads.emplace_back(search, i);
    for (auto& t : threads) t.join();
    std::sort(found.begin(), found.end(), [](const auto& a, const auto& b) { return a.first < b.first; });
    Model m; Registers r;
    if (!found.empty()) std::fprintf(stderr, "found:    %.0f cycles, %d d registers\n", m.run(found[0].second, turns, from), r.most(found[0].second));
    for (const auto& f : found) { for (int x : f.second) std::printf("%d ", x); std::printf("\n"); }
    return 0;
}
