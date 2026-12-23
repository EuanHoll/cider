#!/bin/bash
# Darling's constraint solver with a correction, for compat/solver.m to put in the place of the one in Darling's AppKit. $1: folder for the object files.
# The correction: a constraint of lower priority that cannot be kept exactly is left out. Before, the layout of the whole window was given up, and
# a window that started with the sidebar stayed empty.
# And an addition: parts that depend on nothing outside them are solved by themselves, and only when something in them changed. A tab's button is such a part: its place and
# size are set by the tab bar, and its 52 constraints are about what is inside. All buttons were solved again with the window, six times for each new tab: 0.3 s with 20 tabs.
set -e
SRC=${DARLING_SRC:-/root/src/darling}; SDK=$SRC/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk; A=$SRC/src/external/cocotron/AppKit; O=$1; ME=$0
[ "$O/layout-solver.o" -nt "$A/DarlingLayout.mm" ] && [ "$O/layout-solver.o" -nt "$ME" ] && exit 0
python3 - "$A/DarlingLayout.mm" "$O/solver.mm" <<'P'
import sys
s = open(sys.argv[1]).read(); old = '            for (const auto &constraint : tier.frozen) solver.addConstraint(constraint);\n'
assert s.count(old) == 1, 'Darling changed its solver: look whether the correction is still needed'
s = s.replace(old, '''            std::vector<kiwi::Constraint> kept;
            for (const auto &constraint : tier.frozen)
                if (DarlingLayoutUnlessUnsatisfiable([&] { solver.addConstraint(constraint); })) kept.push_back(constraint);
            tier.frozen.swap(kept);
''')
def change(old, new):
    global s; assert s.count(old) == 1, 'Darling changed its solver: ' + old
    s = s.replace(old, new)
change('class Engine {\npublic:\n', '''class Engine;
Engine *engineOf(NSView *view);        // the one kept for a layout with this view as the root, if there is one
void layoutIsland(NSView *view);
bool inside(NSView *view, NSView *root) { for (; view != nil; view = [view superview]) if (view == root) return true; return false; }
NSView *viewOf(id item) { return item == nil ? nil : [item isKindOfClass:[NSLayoutGuide class]] ? [(NSLayoutGuide *)item owningView] : (NSView *)item; }

class Engine {
public:
''')
change('''        Pass pass(*this, view);
        if ([constraints count] == 0) { pass.done = true; return; }
        solve();
        applyResults();
        pass.done = true;
    }
''', '''        NSMutableArray *apart = [NSMutableArray array];
        {
            Pass pass(*this, view);
            for (NSView *island : islands) [apart addObject:island];
            if ([constraints count] != 0) { solve(); applyResults(); }
            pass.done = true;
        }
        for (NSUInteger i = 0; i < [apart count]; i++) layoutIsland([apart objectAtIndex:i]);
    }
    bool knows() const { return intrinsicSizesKnown && !busy; }
    bool isIsland(NSView *view) const { return islands.count(view) != 0; }
''')
change('''    std::map<id, Geometry> geometry;
''', '''    std::map<id, Geometry> geometry;
    // Views whose inside is solved by itself: their size is fixed for the pass, and no constraint joins what is in them with what is not.
    std::set<NSView *> islands;
    void findIslands(NSView *view, NSView *island, std::map<NSView *, NSView *> &of, std::map<NSView *, int> &held) {
        if (island == nil && view != root && [view translatesAutoresizingMaskIntoConstraints] && !([view autoresizingMask] & (NSViewWidthSizable | NSViewHeightSizable)) &&
            [[view subviews] count] != 0) island = view;
        if (island != nil) { of[view] = island; held[island] += (int)[[view constraints] count]; }
        NSArray *children = [view subviews];
        for (NSUInteger i = 0; i < [children count]; i++) findIslands([children objectAtIndex:i], island, of, held);
    }
    void joined(NSView *view, const std::map<NSView *, NSView *> &of, std::set<NSView *> &no) {     // which of them are none
        auto home = [&](NSView *v) { auto f = of.find(v); return f == of.end() ? (NSView *)nil : f->second; };
        NSView *here = home(view); NSArray *all = [view constraints], *children = [view subviews];
        for (NSUInteger i = 0; i < [all count]; i++) {
            NSLayoutConstraint *c = [all objectAtIndex:i]; NSView *items[2] = {viewOf([c firstItem]), viewOf([c secondItem])};
            if (here != nil && items[0] == here && [c firstItem] == here && (items[1] == nil || items[1] == here)) no.insert(here);      // its own size
            for (NSView *item : items) {
                if (item == nil) continue; NSView *there = home(item); if (there == here) continue;
                if (here != nil) no.insert(here); if (there != nil && item != there) no.insert(there);
            }
        }
        NSArray *own = [view layoutGuides]; if (here == view && [own count] != 0) no.insert(here);
        for (NSUInteger i = 0; i < [children count]; i++) joined([children objectAtIndex:i], of, no);
    }
''')
change('''        constraints = [[NSMutableArray alloc] init];
        collect(root);
''', '''        constraints = [[NSMutableArray alloc] init];
        islands.clear();
        static const bool whole = getenv("SOW_WHOLE") != nullptr;
        if (mode == LayoutMode && !whole) {
            std::map<NSView *, NSView *> of; std::map<NSView *, int> held; std::set<NSView *> no;
            findIslands(root, nil, of, held);
            if (!held.empty()) joined(root, of, no);
            for (auto &entry : held) if (entry.second != 0 && !no.count(entry.first)) islands.insert(entry.first);
        }
        collect(root);
''')
change('''        [constraints addObjectsFromArray:[view constraints]];
''', '''        if (islands.count(view)) { subtreeEnd[myIndex] = (int)traversal.size(); return; }
        [constraints addObjectsFromArray:[view constraints]];
''')
change('''        NSArray *children = [view subviews];
        for (NSUInteger i = 0; i < [children count]; i++)
            if (!unchangedSince([children objectAtIndex:i], since))
                return false;
        return true;
''', '''        NSArray *children = [view subviews];
        Engine *of = this;
        if (islands.count(view) && ((of = engineOf(view)) == nullptr || !of->knows())) return false;
        for (NSUInteger i = 0; i < [children count]; i++)
            if (!of->unchangedSince([children objectAtIndex:i], since))
                return false;
        return true;
''')
change('''    uint64_t windowFitStructural;
''', '''    uint64_t windowFitStructural;
    uint64_t mark;      // of an island: what it was solved with
''')
change('''void DarlingLayoutInputsChangedInWindow(''', '''namespace {
Engine *engineOf(NSView *view) { _NSViewLayoutEngines *engines = layoutEngines(view, false); return engines ? engines->layout : nullptr; }

// Everything a layout of the view depends on, and what it leaves.
void markOf(NSView *view, uint64_t &h) {
    auto add = [&](uint64_t v) { h = (h ^ v) * 0x9E3779B97F4A7C15ull; h ^= h >> 29; };
    auto number = [&](double d) { uint64_t v; memcpy(&v, &d, 8); add(v); };
    NSRect frame = [view frame], bounds = [view bounds]; NSEdgeInsets insets = [view alignmentRectInsets];
    add((uint64_t)view); number(frame.origin.x); number(frame.origin.y); number(frame.size.width); number(frame.size.height); number(bounds.origin.x); number(bounds.origin.y);
    number(insets.top); number(insets.left); number(insets.bottom); number(insets.right);
    add([view translatesAutoresizingMaskIntoConstraints] | [view autoresizingMask] << 1 | (uint64_t)[view userInterfaceLayoutDirection] << 32); add([view _intrinsicInvalidatedAt]);
    for (int axis = 0; axis < 2; ++axis) { number([view contentHuggingPriorityForOrientation:(NSLayoutConstraintOrientation)axis]); number([view contentCompressionResistancePriorityForOrientation:(NSLayoutConstraintOrientation)axis]); }
    NSArray *all = [view constraints], *own = [view layoutGuides], *children = [view subviews]; add([all count]); add([children count]);
    for (NSUInteger i = 0; i < [all count]; i++) {
        NSLayoutConstraint *c = [all objectAtIndex:i]; add((uint64_t)c); add((uint64_t)[c firstItem]); add((uint64_t)[c secondItem]); add([c isActive]); number([c constant]); number([c priority]); number([c multiplier]);
        add((uint64_t)[c firstAttribute] | (uint64_t)[c secondAttribute] << 16 | (uint64_t)([c relation] + 1) << 32);
    }
    for (NSUInteger i = 0; i < [own count]; i++) { NSRect r = [(NSLayoutGuide *)[own objectAtIndex:i] frame]; add((uint64_t)[own objectAtIndex:i]); number(r.origin.x); number(r.origin.y); number(r.size.width); number(r.size.height); }
    for (NSUInteger i = 0; i < [children count]; i++) markOf([children objectAtIndex:i], h);
}
void layoutIsland(NSView *view) {
    _NSViewLayoutEngines *engines = layoutEngines(view, true); uint64_t now = 1; markOf(view, now);
    if (engines->layout != nullptr && engines->layout->knows() && engines->mark == now) return;
    DarlingLayoutSubtree(view); now = 1; markOf(view, now); engines->mark = now;
}
}

void DarlingLayoutInputsChangedInWindow(''')
change('''    return engines != nil && engines->layout != nullptr && engines->layout->answerOf(view) == Engine::Same;
''', '''    if (engines == nil || engines->layout == nullptr) return NO;
    for (NSView *up = [view superview]; up != nil && up != root; up = [up superview])
        if (engines->layout->isIsland(up) && inside(up, root)) return DarlingLayoutViewAnswersAsRead(view, up);
    return engines->layout->answerOf(view) == Engine::Same;
''')
s = s.replace('_NSViewLayoutEngines', 'CiderLayoutEngines')
open(sys.argv[2], 'w').write(s)
P
C=$SRC/src/external/cocotron
CC="clang++ -target x86_64-apple-macos11 -isysroot $SDK -nostdinc++ -isystem $SRC/src/external/libcxx/include -I$A -I$A/private-include -I$C/AppKit/include -I$C/CoreGraphics/include -I$C/Onyx2D/include -I$SRC/src/external/corefoundation/include -I$SRC/framework-include -I$SRC/basic-headers -std=c++14 -fexceptions -fblocks -fno-objc-arc -O2 -w -fno-modules -DDARLING"
$CC -x objective-c++ -c "$O/solver.mm" -o "$O/layout-solver.o" & $CC -c "$A/DarlingLayoutCatch.cpp" -o "$O/layout-catch.o"; wait $!
