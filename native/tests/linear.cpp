// Checks compat/linear.h against the simplex solver that it stands in for, on random layouts: boxes in boxes, rows of
// labels, contradictions. In WSL:
//   A=/root/src/darling/src/external/cocotron/AppKit; clang++ -std=c++14 -O2 -I$A -Icompat native/tests/linear.cpp $A/DarlingLayoutCatch.cpp -o /tmp/linear && /tmp/linear [layouts]
// For each: the same required constraints left out, and each priority met as well as there (that, not the places, is
// what is decided where several answers are best).
static long alike[2];

static void answers(bool same) { alike[same]++; }

#define LINEAR_CHECK(x) answers(x) // each group done the short way is done the long way too, place by place
#include "linear.h"
#include <chrono>
#include <cstdio>
#include <map>
#include <random>
using namespace linear;

static double now() {
    return std::chrono::duration<double>(std::chrono::steady_clock::now().time_since_epoch()).count();
}

struct Whole { // as Darling does it: everything into one solver
    std::vector<int> broken;
    std::vector<double> value;

    void solve(int n, const std::vector<Constraint> &list) {
        kiwi::Solver s;
        std::vector<kiwi::Variable> v(n);
        auto make = [&](const Constraint &x) {
            kiwi::Expression e(x.c);
            for (int i = 0; i < x.n; i++)
                e = e + x.t[i].k * v[x.t[i].var];
            return kiwi::Constraint(e,
                                    x.op < 0   ? kiwi::OP_LE
                                    : x.op > 0 ? kiwi::OP_GE
                                               : kiwi::OP_EQ,
                                    kiwi::strength::required);
        };
        std::map<double, std::vector<kiwi::Constraint>, std::greater<double>> soft;
        std::vector<kiwi::Constraint> kept;
        broken.clear();
        // After a refusal it is no longer in order
        for (int i = 0; i < (int)list.size(); i++) {
            auto c = make(list[i]);
            if (list[i].strength < Required) {
                soft[list[i].strength].push_back(c);
            } else if (!DarlingLayoutUnlessUnsatisfiable([&] { s.addConstraint(c); })) {
                broken.push_back(i);
                s.reset();
                for (auto &o : kept)
                    s.addConstraint(o);
            } else {
                kept.push_back(c);
            }
        }
        for (auto &p : soft) {
            std::vector<kiwi::Constraint> in, fixed;
            for (auto &c : p.second) {
                in.push_back(c | 1.0);
                s.addConstraint(in.back());
            }
            s.updateVariables();
            for (auto &c : p.second) {
                double r = c.expression().value();
                bool met =
                    kiwi::impl::nearZero(r) || (c.op() == kiwi::OP_LE && r < 0) || (c.op() == kiwi::OP_GE && r > 0);
                fixed.push_back(met ? c | kiwi::strength::required : c.expression() == r);
            }
            for (auto &c : in)
                s.removeConstraint(c);
            for (auto &c : fixed)
                DarlingLayoutUnlessUnsatisfiable([&] { s.addConstraint(c); });
        }
        s.updateVariables();
        value.clear();
        for (auto &x : v)
            value.push_back(x.value());
    }
};

int main(int n, char **a) {
    int layouts = n > 1 ? atoi(a[1]) : 2000, bad = 0, differ = 0, contradictions = 0, stayed = 0, could = 0;
    double quick = 0, slow = 0;
    Solver::Counts all;
    for (int seed = 0; seed < layouts; seed++) {
        std::mt19937 r(seed);
        auto dice = [&](int m) { return (int)(r() % m); };
        int views = 2 + dice(seed % 10 ? 12 : 60);
        std::vector<int> parent(views, 0);
        std::vector<Constraint> hard, soft;
        bool open = dice(4) == 0;
        auto X = [](int v) { return v * 4; };
        auto W = [](int v) { return v * 4 + 2; };
        auto con = [&](std::vector<Term> t, double c, int op, double p = Required) {
            Constraint x;
            for (auto &y : t)
                x.add(y.var, y.k);
            x.clean();
            x.c = c;
            x.op = op;
            x.strength = p;
            if (!x.n && op == 0 && std::fabs(c) > 0) return;
            (p >= Required ? hard : soft).push_back(x);
        };
        for (int ax = 0; ax < 2; ax++) {
            con({{X(0) + ax, 1}}, 0, 0);
            if (open) {
                con({{W(0) + ax, 1}}, 0, 1);
                con({{W(0) + ax, 1}}, -300 - dice(500), 0, 500);
            } else {
                con({{W(0) + ax, 1}}, -300 - dice(500), 0);
            }
        }
        for (int v = 1; v < views; v++) {
            for (int ax = (parent[v] = dice(v), 0); ax < 2; ax++) {
                int x = X(v) + ax, w = W(v) + ax, p = parent[v], px = X(p) + ax, pw = W(p) + ax;
                con({{w, 1}}, 0, 1);
                if (dice(3)) {
                    double size = dice(200);
                    double hug[] = {250, 251, 750, 1}, press[] = {750, 749, 250, 1000 - 1};
                    con({{w, 1}}, -size, -1, hug[dice(4)]);
                    con({{w, 1}}, -size, 1, press[dice(4)]);
                }
                double q = dice(5) ? Required : 100 + 50 * dice(18);
                int left = -1;
                for (int o = v - 1; o > 0; o--) {
                    if (parent[o] == p) {
                        left = o;
                        break;
                    }
                }
                switch (dice(7)) {
                // Both edges
                case 0:
                    con({{x, 1}, {px, -1}}, -dice(30), 0, q);
                    con({{x, 1}, {w, 1}, {px, -1}, {pw, -1}}, dice(30), 0, q);
                    break;
                // The middle
                case 1: con({{x, 1}, {w, .5}, {px, -1}, {pw, -.5}}, 0, 0, q); break;
                // left, and room to the right
                case 2:
                    con({{x, 1}, {px, -1}}, -dice(30), 0);
                    con({{x, 1}, {w, 1}, {px, -1}, {pw, -1}}, dice(30), -1, q);
                    break;
                // left and a size
                case 3:
                    con({{x, 1}, {px, -1}}, -dice(30), 0, q);
                    con({{w, 1}}, -dice(120), dice(3) - 1, q);
                    break;
                // Beside the last
                case 4:
                    if (left > 0) {
                        con({{x, 1}, {X(left) + ax, -1}, {W(left) + ax, -1}}, -8, 0, q);
                        con({{x, 1}, {w, 1}, {px, -1}, {pw, -1}}, 0, dice(2) ? 0 : -1, dice(2) ? Required : 300);
                        break;
                    }
                // As large as the last
                case 5:
                    if (left > 0) {
                        con({{w, 1}, {W(left) + ax, -1}}, 0, 0, q);
                        con({{x, 1}, {px, -1}}, 0, dice(2));
                        break;
                    }
                default:
                    con({{x, 1}, {px, -1}}, -dice(9), 1);
                    con({{x, 1}, {w, 1}, {px, -1}, {pw, -1}}, 0, -1);
                    con({{x, 1}, {px, -1}}, 0, 0, 240);
                }
            }
        }
        auto list = hard;
        list.insert(list.end(), soft.begin(), soft.end());
        Solver s;
        Whole k;
        double t = now();
        s.solve(views * 4, list);
        quick += now() - t;
        t = now();
        k.solve(views * 4, list);
        slow += now() - t;
        all.groups += s.counts.groups;
        all.simplex += s.counts.simplex;
        all.only += s.counts.only;
        all.again += s.counts.again;
        std::sort(s.broken.begin(), s.broken.end());
        contradictions += !k.broken.empty();
        if (open) { // the quick way to a window's size: held at the one it had, is all content?
            double size[] = {-soft[0].c, -soft[1].c};
            std::vector<Constraint> first(2);
            for (int ax = 0; ax < 2; ax++)
                first[ax].add(W(0) + ax, 1), first[ax].c = -size[ax];
            first.insert(first.end(), list.begin(), list.end());
            Solver h;
            h.solve(views * 4, first, 2);
            if (h.content(first, 500)) {
                stayed++;
                if (std::fabs(k.value[W(0)] - size[0]) + std::fabs(k.value[W(0) + 1] - size[1]) > .001 && bad++ < 8) {
                    printf("layout %d: its size should be %g x %g, not %g x %g\n", seed, k.value[W(0)],
                           k.value[W(0) + 1], size[0], size[1]);
                }
            } else {
                could += std::fabs(k.value[W(0)] - size[0]) + std::fabs(k.value[W(0) + 1] - size[1]) < .001;
            }
        }
        std::map<double, std::pair<double, double>, std::greater<double>> lack;
        double off = 0;
        auto lacks = [&](const Constraint &x, const std::vector<double> &v) {
            double u = x.c;
            for (int i = 0; i < x.n; i++)
                u += x.t[i].k * v[x.t[i].var];
            return x.op == 0 ? std::fabs(u) : std::max(0.0, x.op < 0 ? u : -u);
        };
        for (int i = 0; i < (int)list.size(); i++) {
            if (std::find(k.broken.begin(), k.broken.end(), i) == k.broken.end()) {
                lack[list[i].strength].first += lacks(list[i], s.value);
                lack[list[i].strength].second += lacks(list[i], k.value);
            }
        }
        for (int v = 0; v < views * 4; v++)
            off = std::max(off, std::fabs(s.value[v] - k.value[v]));
        differ += off > .001;
        const char *what = nullptr;
        double at = 0;
        if (s.broken != k.broken) {
            what = "others left out";
        } else {
            for (auto &l : lack) {
                if (std::fabs(l.second.first - l.second.second) > .001) {
                    what = l.second.first > l.second.second ? "a priority is met worse" : "a priority is met better";
                    at = l.first;
                    if (l.second.first > l.second.second) {
                        break;
                    } else {
                        what = nullptr;
                        break;
                    }
                }
            }
        }
        if (what && bad++ < 8) {
            printf("layout %d: %s at %g; %d views; left out", seed, what, at, views);
            for (int i : s.broken)
                printf(" %d", i);
            printf(" |");
            for (int i : k.broken)
                printf(" %d", i);
            puts("");
        }
    }
    printf("%ld places of groups done the short way, %ld of them not where the long way has them\n",
           alike[0] + alike[1], alike[0]);
    printf("%llu groups the short way\n", (unsigned long long)all.only);
    printf("%d layouts, %d with contradictions: %d wrong; %d have other places that are as good; %d sizes stayed (%d "
           "more could have); %.0f ms, the one solver %.0f ms; %llu groups, %llu by simplex, %llu begun again\n",
           layouts, contradictions, bad, differ, stayed, could, quick * 1000, slow * 1000,
           (unsigned long long)all.groups, (unsigned long long)all.simplex, (unsigned long long)all.again);
    return bad != 0 || alike[0];
}
