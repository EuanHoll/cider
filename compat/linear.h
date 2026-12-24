// The arithmetic of a layout, without views (scripts/build-layout.sh puts it into the constraint solver;
// native/tests/linear.cpp compares it with the solver it stands in for). Darling gives all constraints of a window to
// one simplex solver, so each pass costs what the whole window costs, several times over. But nearly every constraint
// is an equation that says one place in terms of another. So: the required equations are used up one after the other,
// in the order of the constraints, each to express one unknown by others (Gauss). What is left falls into many small
// groups that have nothing to do with each other, most of them one unknown between bounds: how wide a label is. Those
// are answered directly. Only where a group has several unknowns, or more than one best answer, the simplex solver
// (kiwi) is asked, for that group alone, and its answers are kept for the next pass. The rules are Darling's: a
// required constraint that contradicts those before it is left out; a priority is met as well as the higher ones
// allow, the sum of what is missing being the measure.
#include "third_party/kiwi/kiwi.h"
#include "DarlingLayoutCatch.h"
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <memory>
#include <unordered_map>
#include <vector>

namespace linear {
#ifndef LINEAR_WORTH
#define LINEAR_WORTH 3
#endif
constexpr double Required = 1e9;
constexpr int Most = 6;

struct Term {
    int var;
    double k;
};

struct Constraint { // sum of the terms + c  op  0

    // op: -1 at most, 0 equal, 1 at least; tag: the caller's
    Term t[Most];
    int n = 0;
    double c = 0;
    signed char op = 0;
    double strength = Required;
    int tag = 0;

    void add(int var, double k) {
        for (int i = 0; i < n; i++) {
            if (t[i].var == var) {
                t[i].k += k;
                return;
            }
        }
        t[n++] = {var, k};
    }

    void clean() {
        int m = 0;
        for (int i = 0; i < n; i++)
            if (std::fabs(t[i].k) > 1e-9) t[m++] = t[i];
        n = m;
    }
};

inline bool same(const Constraint &a, const Constraint &b) {
    if (a.n != b.n || a.c != b.c || a.op != b.op || a.strength != b.strength || a.tag != b.tag) return false;
    for (int i = 0; i < a.n; i++)
        if (a.t[i].var != b.t[i].var || a.t[i].k != b.t[i].k) return false;
    return true;
}

class Solver {
public:
    std::vector<double> value; // of each unknown, after solve()
    std::vector<int> broken;   // the required constraints that were left out, as places in the list
    std::vector<char> leans;   // which unknowns depend on one of the first `held` constraints
    bool pulling = false;      // an edge of the window is being pulled: a layout for a moment

    struct Counts {
        uint64_t passes = 0, same = 0, groups = 0, simplex = 0, only = 0, kept = 0, again = 0;
    } counts;

    // `list`: the required constraints first, in the order in which one gives way to another, then the others in any
    // order.
    void solve(int unknowns, const std::vector<Constraint> &list, int held = 0) {
        counts.passes++;
        if (unknowns == vars && held == heldBefore && (pulling || !guessed) && list.size() == before.size() &&
            std::equal(list.begin(), list.end(), before.begin(), same)) {
            counts.same++;
            return;
        }
        guessed = false;
        vars = unknowns;
        heldBefore = held;
        before = list;
        all = &before;
        broken.clear();
        out.assign(list.size(), 0);
        required = 0;
        while (required < (int)list.size() && list[required].strength >= Required)
            required++;
        for (int turn = 0; turn < 200; turn++) {
            if (attempt()) break;
            counts.again++;
        }
        for (int i = 0; i < required; i++)
            if (out[i]) broken.push_back(i);
        leans.assign(vars, 0);
        if (held) spread(held);
        all = nullptr;
        if (counts.passes % 16 == 0) tidy();
    }

    // Whether nothing of at least that priority is wanting because of what the first `held` constraints say: without
    // them the answer would be the same, if something of that priority asks for it.
    bool content(const std::vector<Constraint> &list, double priority) const {
        for (int i : broken)
            if (leaning(list[i])) return false;
        for (size_t i = required; i < list.size(); i++)
            if (list[i].strength >= priority && missing(list[i]) > 1e-6 && leaning(list[i])) return false;
        return true;
    }

    void forget() {
        vars = -1;
        before.clear();
    }

    // How far a constraint is from being met.
    double missing(const Constraint &x) const {
        double v = x.c;
        for (int i = 0; i < x.n; i++)
            v += x.t[i].k * value[x.t[i].var];
        return x.op == 0 ? std::fabs(v) : x.op < 0 ? std::max(0.0, v) : std::max(0.0, -v);
    }

private:
    bool leaning(const Constraint &x) const {
        for (int i = 0; i < x.n; i++)
            if (leans[x.t[i].var]) return true;
        return false;
    }

    bool guessed = false;
    int vars = -1, heldBefore = 0, required = 0;
    std::vector<Constraint> before;
    const std::vector<Constraint> *all = nullptr;
    std::vector<char> out;

    // What an equation came to when its turn was: the unknown `var` is the sum of the terms (in `pool`, n of them) +
    // c. Terms may be unknowns that later equations used up.
    struct Step {
        int var, from, at, n;
        double c;
    };

    std::vector<Step> steps;
    std::vector<int> stepOf;
    std::vector<Term> pool;

    // A constraint in terms of what no equation used up.
    struct Row {
        int at, n, from;
        double c;
    };

    std::vector<Row> rows;
    std::vector<Term> cells;
    std::vector<double> work;
    std::vector<int> touched, heap;
    std::vector<char> on, solid;

    void put(int var, double k) {
        if (!on[var]) {
            on[var] = 1;
            touched.push_back(var);
            work[var] = 0;
            if (stepOf[var] >= 0) {
                heap.push_back(-stepOf[var]);
                std::push_heap(heap.begin(), heap.end());
            }
        }
        work[var] += k;
    }

    // Leaves the constraint in `work`, with only unknowns that are not used up; `used` gets the equations that took
    // part.
    double reduce(const Constraint &x, std::vector<int> *used = nullptr) {
        double c = x.c;
        touched.clear();
        heap.clear();
        for (int i = 0; i < x.n; i++)
            put(x.t[i].var, x.t[i].k);
        // The earliest equation first: it can bring in unknowns of later ones, never the other way round
        while (!heap.empty()) {
            std::pop_heap(heap.begin(), heap.end());
            const Step &s = steps[-heap.back()];
            heap.pop_back();
            double k = work[s.var];
            work[s.var] = 0;
            on[s.var] = 2;
            if (std::fabs(k) < 1e-11) continue;
            if (used) used->push_back(s.from);
            c += k * s.c;
            for (int i = 0; i < s.n; i++)
                put(pool[s.at + i].var, pool[s.at + i].k * k);
        }
        return c;
    }

    void clear() {
        for (int v : touched)
            on[v] = 0;
        touched.clear();
    }

    // The later of the constraints that contradict each other gives way: those of the two rows and of the equations
    // they were made with.
    void giveWay(int a, int b = -1) {
        std::vector<int> used{a};
        reduce((*all)[a], &used);
        clear();
        if (b >= 0) {
            used.push_back(b);
            reduce((*all)[b], &used);
            clear();
        }
        leave(*std::max_element(used.begin(), used.end()));
    }

    // What was left out after it is looked at again: it may only have contradicted this one.
    void leave(int i) {
        out[i] = 1;
        for (int j = i + 1; j < required; j++)
            out[j] = 0;
    }

    bool attempt() {
        const auto &list = *all;
        steps.clear();
        pool.clear();
        rows.clear();
        cells.clear();
        stepOf.assign(vars, -1);
        on.assign(vars, 0);
        work.assign(vars, 0);
        for (int i = 0; i < required; i++) {
            const Constraint &x = list[i];
            if (x.op || out[i]) continue;
            double c = reduce(x), best = 0;
            int var = -1;
            // A place rather than a size, one with the factor 1 rather than another, the last one named
            for (int v : touched) {
                if (on[v] == 1 && std::fabs(work[v]) > 1e-9) {
                    double k = std::fabs(work[v]), good = (k == 1 ? 4 : k > .1 ? 2 : 1) + ((v & 2) ? 0 : 1);
                    if (good >= best) {
                        best = good;
                        var = v;
                    }
                }
            }
            // Says the same as those before it, or the contrary
            if (var < 0) {
                clear();
                if (std::fabs(c) > 1e-6) {
                    out[i] = 1;
                }
                continue;
            }
            Step s{var, i, (int)pool.size(), 0, -c / work[var]};
            double k = -1 / work[var];
            for (int v : touched)
                if (v != var && on[v] == 1 && std::fabs(work[v]) > 1e-11) {
                    pool.push_back({v, work[v] * k});
                    s.n++;
                }
            clear();
            stepOf[var] = (int)steps.size();
            steps.push_back(s);
        }
        for (int i = 0; i < (int)list.size(); i++) {
            const Constraint &x = list[i];
            if (out[i] || (i < required && !x.op)) continue;
            Row r{(int)cells.size(), 0, i, reduce(x)};
            for (int v : touched)
                if (on[v] == 1 && std::fabs(work[v]) > 1e-9) {
                    cells.push_back({v, work[v]});
                    r.n++;
                }
            clear();
            if (r.n) {
                rows.push_back(r);
                continue;
            }
            if (i < required && (x.op < 0 ? r.c > 1e-6 : r.c < -1e-6)) {
                giveWay(i);
                return false;
            }
        }
        return groups();
    }

    std::vector<int> up;

    int home(int v) {
        while (up[v] != v)
            v = up[v] = up[up[v]];
        return v;
    }

    std::vector<int> order;
    std::vector<double> lo, hi;
    std::vector<char> hard;
    std::vector<int> coarse;

    int far(int v) {
        while (coarse[v] != v)
            v = coarse[v] = coarse[coarse[v]];
        return v;
    }

    bool groups() {
        const auto &list = *all;
        value.assign(vars, 0);
        solid.assign(vars, 0);
        up.resize(vars);
        for (int v = 0; v < vars; v++)
            up[v] = v;
        for (const Row &r : rows) {
            for (int i = 1; i < r.n; i++)
                up[home(cells[r.at + i].var)] = home(cells[r.at].var);
        }
        // rows by group, within it required ones first and then by priority, else in their order
        order.resize(rows.size());
        for (int i = 0; i < (int)rows.size(); i++)
            order[i] = i;
        std::sort(order.begin(), order.end(), [&](int a, int b) {
            int x = home(cells[rows[a].at].var), y = home(cells[rows[b].at].var);
            if (x != y) return x < y;
            double p = list[rows[a].from].strength, q = list[rows[b].from].strength;
            return p != q ? p > q : a < b;
        });
        std::vector<int> ask; // unknowns whose groups the simplex solver has to do
        for (size_t i = 0; i < order.size();) {
            size_t e = i;
            int g = home(cells[rows[order[i]].at].var);
            bool one = true;
            while (e < order.size() && home(cells[rows[order[e]].at].var) == g) {
                const Row &r = rows[order[e]];
                one &= r.n == 1;
                e++;
            }
            counts.groups++;
            int r = one ? bounds(i, e, g) : 0;
            if (r < 0) return false;
            if (r > 0)
                solid[g] = 1;
            else
                ask.push_back(g);
            i = e;
        }
        if (!ask.empty() && !simplex(ask)) return false;
        for (size_t s = steps.size(); s-- > 0;) {
            const Step &t = steps[s];
            double v = t.c;
            for (int i = 0; i < t.n; i++)
                v += pool[t.at + i].k * value[pool[t.at + i].var];
            value[t.var] = v;
        }
        return true;
    }

    // One unknown: each priority narrows the space that the higher ones left. 1: done, 0: more than one answer, -1: a
    // constraint gave way.
    int bounds(size_t from, size_t end, int var) {
        const auto &list = *all;
        double low = -1e300, high = 1e300;
        int whoLow = -1, whoHigh = -1;
        size_t i = from;
        auto edge = [&](const Row &r) { return -r.c / cells[r.at].k; };
        auto sense = [&](const Row &r) {
            int op = list[r.from].op;
            return cells[r.at].k < 0 ? -op : op;
        };
        for (; i < end && list[rows[order[i]].from].strength >= Required; i++) {
            const Row &r = rows[order[i]];
            double b = edge(r);
            int op = sense(r);
            if (op > 0 && b > low) {
                if (b > high + 1e-6) {
                    giveWay(r.from, whoHigh);
                    return -1;
                }
                low = std::min(b, high);
                whoLow = r.from;
            }
            if (op < 0 && b < high) {
                if (b < low - 1e-6) {
                    giveWay(r.from, whoLow);
                    return -1;
                }
                high = std::max(b, low);
                whoHigh = r.from;
            }
        }
        while (i < end) {
            size_t e = i;
            double p = list[rows[order[i]].from].strength, a = low, z = high;
            bool fits = true;
            for (; e < end && list[rows[order[e]].from].strength == p; e++) {
                const Row &r = rows[order[e]];
                double b = edge(r);
                int op = sense(r);
                if (op >= 0) a = std::max(a, b);
                if (op <= 0) z = std::min(z, b);
            }
            if (a > z + 1e-9) { // not all at once: where the sum of what is missing is least
                fits = false;
                lo.clear();
                lo.push_back(low);
                lo.push_back(high);
                for (size_t j = i; j < e; j++) {
                    double b = edge(rows[order[j]]);
                    if (b > low && b < high) lo.push_back(b);
                }
                double best = 1e300, first = 0, last = 0;
                for (double v : lo) {
                    if (std::fabs(v) > 1e200) continue;
                    double sum = 0;
                    for (size_t j = i; j < e; j++) {
                        const Row &r = rows[order[j]];
                        double d = v - edge(r);
                        int op = sense(r);
                        sum += std::fabs(cells[r.at].k) * (op == 0  ? std::fabs(d)
                                                           : op < 0 ? std::max(0.0, d)
                                                                    : std::max(0.0, -d));
                    }
                    if (sum < best - 1e-7) {
                        best = sum;
                        first = last = v;
                    } else if (sum <= best + 1e-7) {
                        first = std::min(first, v);
                        last = std::max(last, v);
                    }
                }
                if (last - first > 1e-6) return 0;
                low = high = first;
            }
            if (fits) {
                low = a;
                high = std::max(a, z);
            }
            i = e;
        }
        if (high - low > 1e-6) return 0;
        value[var] = low;
        return 1;
    }

    // The groups of these unknowns, as the caller gave them (without what is settled): more than one answer may be
    // best, and then it is the solver's own way that decides.
    // out: the first that contradicts those before it
    struct Kept {
        std::vector<double> what, answer;
        int out = -1;
        uint64_t used;
        bool guess = false;
    };

    // The answers depend on nothing but what is asked, so all layouts share them: a window's fit asks what its layout
    // asked just before, and the tiles of a page are all built the same.
    struct Store {
        std::unordered_map<uint64_t, Kept> of;
        std::unordered_map<uint64_t, char> shapes;
        uint64_t age = 0, tidied = 0;
    };

    static Store &store() {
        static thread_local Store s;
        return s;
    }

    static void tidy() {
        Store &s = store();
        if (s.age - s.tidied < 256) return;
        for (auto i = s.of.begin(); i != s.of.end();) {
            if (i->second.used + 512 < s.age)
                i = s.of.erase(i);
            else
                ++i;
        }
        s.tidied = s.age;
        if (s.shapes.size() > 4096) s.shapes.clear();
    }

    std::vector<double> settledValue;
    std::vector<int> number;

    bool simplex(const std::vector<int> &ask) {
        const auto &list = *all;
        std::vector<char> open(vars, 0);
        for (int g : ask)
            open[g] = 1;
        // free unknowns of those groups, then all that is expressed by them
        std::vector<char> loose(vars, 0);
        for (const Row &r : rows) {
            for (int i = 0; i < r.n; i++) {
                int v = cells[r.at + i].var;
                loose[v] = open[home(v)];
            }
        }
        // Nothing speaks of it, or only equations
        for (int v = 0; v < vars; v++)
            if (stepOf[v] < 0 && !solid[v] && !loose[v]) loose[v] = 1;
        settledValue.assign(vars, 0);
        for (size_t s = steps.size(); s-- > 0;) {
            const Step &t = steps[s];
            double v = t.c;
            char l = 0;
            for (int i = 0; i < t.n; i++) {
                int w = pool[t.at + i].var;
                l |= loose[w];
                v += pool[t.at + i].k * (stepOf[w] < 0 ? value[w] : settledValue[w]);
            }
            loose[t.var] = l;
            settledValue[t.var] = v;
        }
        coarse.resize(vars);
        for (int v = 0; v < vars; v++)
            coarse[v] = v;
        std::vector<int> firstOf(list.size(), -1);
        for (int i = 0; i < (int)list.size(); i++) {
            if (out[i]) continue;
            int f = -1;
            for (int j = 0; j < list[i].n; j++) {
                if (loose[list[i].t[j].var]) {
                    if (f < 0)
                        f = list[i].t[j].var;
                    else
                        coarse[far(list[i].t[j].var)] = far(f);
                }
            }
            firstOf[i] = f;
        }
        std::unordered_map<int, std::vector<int>> members;
        std::vector<int> names;
        for (int i = 0; i < (int)list.size(); i++) {
            if (firstOf[i] >= 0) {
                int g = far(firstOf[i]);
                auto &m = members[g];
                if (m.empty()) names.push_back(g);
                m.push_back(i);
            }
        }
        auto &kept = store().of;
        auto &shapes = store().shapes;
        uint64_t age = ++store().age;
        number.assign(vars, -1);
        std::vector<int> mine;
        std::vector<double> what;
        for (int g : names) {
            const auto &m = members[g];
            bool wanted = false;
            mine.clear();
            what.clear();
            for (int i : m) {
                const Constraint &x = list[i];
                size_t head = what.size();
                what.push_back(0);
                what.push_back(x.op);
                what.push_back(x.strength);
                double c = x.c;
                for (int j = 0; j < x.n; j++) {
                    int v = x.t[j].var;
                    if (!loose[v]) {
                        c += x.t[j].k * (stepOf[v] < 0 ? value[v] : settledValue[v]);
                        continue;
                    }
                    if (number[v] < 0) {
                        number[v] = (int)mine.size();
                        mine.push_back(v);
                        wanted |= stepOf[v] < 0 && open[home(v)];
                    }
                    what.push_back(number[v]);
                    what.push_back(x.t[j].k);
                }
                what[head] = (double)(what.size() - head);
                what.push_back(std::round(c * 1048576) / 1048576);
            }
            if (wanted) {
                uint64_t h = 1469598103934665603ull;
                for (double d : what) {
                    uint64_t u;
                    memcpy(&u, &d, 8);
                    h = (h ^ u) * 0x9E3779B97F4A7C15ull;
                    h ^= h >> 29;
                }
                auto f = kept.find(h);
                if (f == kept.end() || f->second.what != what || (f->second.guess && !pulling)) {
                    // The group without its lengths
                    counts.simplex++;
                    Kept k;
                    k.what = what;
                    uint64_t shape = 1469598103934665603ull;
                    for (size_t j = 0; j < what.size(); j += (size_t)what[j] + 1) {
                        for (size_t l = j; l < j + (size_t)what[j]; l++) {
                            uint64_t u;
                            memcpy(&u, &what[l], 8);
                            shape = (shape ^ u) * 0x9E3779B97F4A7C15ull;
                            shape ^= shape >> 29;
                        }
                    }

                    // Where several answers are best, the short way counts only while an edge is pulled, and only for
                    // a group of this shape for which it had the long way's answer before.
                    enum { Unknown, Alike, Other };

                    char &seen = shapes[shape];
                    tie = false;
                    bool quick = (seen == Unknown || (seen == Alike && pulling)) && only(mine, k);
                    if (quick) counts.only++;
                    if (quick && tie && seen == Alike) {
                        k.guess = true;
                    } else if (!quick || tie) {
                        Kept o;
                        o.what = what;
                        run(what, (int)mine.size(), o);
                        bool alike = quick && o.out < 0;
                        if (alike) {
                            for (size_t j = 0; j < mine.size(); j++)
                                alike &= stepOf[mine[j]] >= 0 || std::fabs(o.answer[j] - k.answer[j]) < 1e-3;
                        }
                        if (quick) seen = alike ? Alike : Other;
                        k = std::move(o);
                    }
#ifdef LINEAR_CHECK
                    if (quick && !tie) {
                        Kept o;
                        run(what, (int)mine.size(), o);
                        LINEAR_CHECK(o.out < 0);
                        for (size_t j = 0; j < mine.size() && o.out < 0; j++)
                            if (stepOf[mine[j]] < 0) LINEAR_CHECK(std::fabs(o.answer[j] - k.answer[j]) < 1e-3);
                    }
#endif
                    kept[h] = std::move(k);
                    f = kept.find(h);
                } else {
                    counts.kept++;
                }
                f->second.used = age;
                guessed |= f->second.guess;
                if (f->second.out >= 0) {
                    leave(m[f->second.out]);
                    return false;
                }
                for (size_t j = 0; j < mine.size(); j++)
                    if (stepOf[mine[j]] < 0) value[mine[j]] = f->second.answer[j];
            }
            for (int v : mine)
                number[v] = -1;
        }
        return true;
    }

    // The same with only the open unknowns, those that no equation used up: a window's bar has 14 of them among 170,
    // and it costs a tenth. But where several answers are best the solver's own way decides, and here it may go
    // another one. So it is asked at each step, by pulling a random sum of everything up and then down, whether there
    // is only one answer; if not, `tie` says so. If something contradicts, this gives up.
    bool tie = false;

    bool only(const std::vector<int> &mine, Kept &k) {
        // Little to win
        std::vector<int> small(vars, -1);
        int n = 0;
        std::vector<char> spoken;
        for (int v : mine)
            if (stepOf[v] < 0) small[v] = n++;
        spoken.assign(n, 0);
        if ((int)mine.size() < LINEAR_WORTH * n) return false;
        kiwi::Solver solver;
        std::vector<kiwi::Variable> v(n);

        struct Soft {
            double p;
            kiwi::Constraint c;
        };

        std::vector<Soft> soft;
        const auto &list = *all;
        uint32_t dice = 2463534242u;
        auto random = [&] {
            dice ^= dice << 13;
            dice ^= dice >> 17;
            dice ^= dice << 5;
            return .5 + dice % 1000003 / 1000003.0;
        };
        for (const Row &r : rows) {
            if (small[cells[r.at].var] < 0) continue;
            std::vector<kiwi::Term> t;
            for (int i = 0; i < r.n; i++) {
                int s = small[cells[r.at + i].var];
                if (s < 0) return false;
                spoken[s] = 1;
                t.push_back(kiwi::Term(v[s], cells[r.at + i].k));
            }
            const Constraint &x = list[r.from];
            kiwi::Constraint c(kiwi::Expression(std::move(t), r.c),
                               x.op < 0   ? kiwi::OP_LE
                               : x.op > 0 ? kiwi::OP_GE
                                          : kiwi::OP_EQ,
                               kiwi::strength::required);
            if (r.from < required) {
                if (!DarlingLayoutUnlessUnsatisfiable([&] { solver.addConstraint(c); })) return false;
            } else {
                soft.push_back({x.strength, c});
            }
        }
        for (char s : spoken)
            if (!s) return false;
        std::stable_sort(soft.begin(), soft.end(), [](const Soft &a, const Soft &b) { return a.p > b.p; });
        // Whether these expressions have one value each, as far as what is asked by now lets them; it is left in the
        // variables.
        auto one = [&](const std::vector<kiwi::Expression> &what) {
            kiwi::Expression sum(0.0);
            for (auto &e : what) {
                double f = random();
                std::vector<kiwi::Term> t(sum.terms());
                for (auto &x : e.terms())
                    t.push_back(kiwi::Term(x.variable(), x.coefficient() * f));
                sum = kiwi::Expression(std::move(t), sum.constant() + e.constant() * f);
            }
            std::vector<double> high;
            kiwi::Constraint up = (sum == 1e7) | 1e-5, down = (sum == -1e7) | 1e-5;
            solver.addConstraint(up);
            solver.updateVariables();
            for (auto &e : what)
                high.push_back(e.value());
            solver.removeConstraint(up);
            solver.addConstraint(down);
            solver.updateVariables();
            bool same = true;
            for (size_t i = 0; i < what.size(); i++)
                same &= std::fabs(what[i].value() - high[i]) < 1e-5;
            solver.removeConstraint(down);
            return same;
        };
        for (size_t i = 0; i < soft.size();) {
            size_t e = i;
            std::vector<kiwi::Constraint> now, fixed;
            bool all = true;
            for (; e < soft.size() && soft[e].p == soft[i].p; e++) {
                now.push_back(soft[e].c | 1.0);
                solver.addConstraint(now.back());
            }
            solver.updateVariables();
            for (size_t j = i; j < e; j++)
                all &= met(soft[j].c);
            if (!all) {
                std::vector<kiwi::Expression> what;
                for (size_t j = i; j < e; j++)
                    what.push_back(soft[j].c.expression());
                tie |= !one(what);
            }
            for (size_t j = i; j < e; j++) {
                if (met(soft[j].c))
                    fixed.push_back(soft[j].c | kiwi::strength::required);
                else
                    fixed.push_back(soft[j].c.expression() == soft[j].c.expression().value());
            }
            for (auto &c : now)
                solver.removeConstraint(c);
            for (auto &c : fixed)
                if (!DarlingLayoutUnlessUnsatisfiable([&] { solver.addConstraint(c); })) return false;
            i = e;
        }
        std::vector<kiwi::Expression> what;
        for (auto &x : v)
            what.push_back(kiwi::Expression(kiwi::Term(x)));
        tie |= !one(what);
        if (tie) solver.updateVariables();
        // (what the equations say of the others is worked out by groups())
        for (int m : mine)
            k.answer.push_back(small[m] < 0 ? 0 : v[small[m]].value());
        return true;
    }

    static bool met(const kiwi::Constraint &c) {
        double r = c.expression().value();
        return kiwi::impl::nearZero(r) || (c.op() == kiwi::OP_LE && r < 0) || (c.op() == kiwi::OP_GE && r > 0);
    }

    void run(const std::vector<double> &what, int n, Kept &k) {
        kiwi::Solver solver;
        std::vector<kiwi::Variable> v(n);

        struct Soft {
            double p;
            kiwi::Constraint c;
        };

        std::vector<Soft> soft;
        int place = 0;
        for (size_t i = 0; i < what.size(); place++) {
            size_t e = i + (size_t)what[i];
            int op = (int)what[i + 1];
            double p = what[i + 2];
            std::vector<kiwi::Term> t;
            for (size_t j = i + 3; j < e; j += 2)
                t.push_back(kiwi::Term(v[(int)what[j]], what[j + 1]));
            kiwi::Constraint c(kiwi::Expression(std::move(t), what[e]),
                               op < 0   ? kiwi::OP_LE
                               : op > 0 ? kiwi::OP_GE
                                        : kiwi::OP_EQ,
                               kiwi::strength::required);
            i = e + 1;
            if (p >= Required) {
                if (!DarlingLayoutUnlessUnsatisfiable([&] { solver.addConstraint(c); })) {
                    k.out = place;
                    return;
                }
            } else {
                soft.push_back({p, c});
            }
        }
        std::stable_sort(soft.begin(), soft.end(), [](const Soft &a, const Soft &b) { return a.p > b.p; });
        for (size_t i = 0; i < soft.size();) {
            size_t e = i;
            std::vector<kiwi::Constraint> now, fixed;
            for (; e < soft.size() && soft[e].p == soft[i].p; e++) {
                now.push_back(soft[e].c | 1.0);
                solver.addConstraint(now.back());
            }
            solver.updateVariables();
            for (size_t j = i; j < e; j++) {
                if (met(soft[j].c))
                    fixed.push_back(soft[j].c | kiwi::strength::required);
                else
                    fixed.push_back(soft[j].c.expression() == soft[j].c.expression().value());
            }
            for (auto &c : now)
                solver.removeConstraint(c);
            for (auto &c : fixed)
                DarlingLayoutUnlessUnsatisfiable([&] { solver.addConstraint(c); });
            i = e;
        }
        solver.updateVariables();
        for (auto &x : v)
            k.answer.push_back(x.value());
    }

    // Through the constraints as they were given and the groups, until nothing is new; rather too much than too
    // little
    void spread(int held) {
        const auto &list = *all;
        for (int i = 0; i < held; i++) {
            for (int j = 0; j < list[i].n; j++)
                leans[list[i].t[j].var] = 1;
        }
        std::vector<char> group(vars, 0);
        for (bool more = true; more;) {
            more = false;
            auto lean = [&](int v) {
                if (!leans[v]) {
                    leans[v] = 1;
                    more = true;
                }
            };
            for (const Step &s : steps)
                if (!leans[s.var] && leaning(list[s.from])) lean(s.var);
            for (const Row &r : rows)
                if (leaning(list[r.from])) group[home(cells[r.at].var)] = 1;
            for (const Row &r : rows) {
                for (int i = 0; i < r.n; i++)
                    if (group[home(cells[r.at + i].var)]) lean(cells[r.at + i].var);
            }
        }
    }
};
} // namespace linear
