// One layout of a view and everything in it, in the place of Darling's class of this name (scripts/build-layout.sh
// puts it into DarlingLayout.mm, whose functions use it). What the constraints are is as there, rule for rule; how
// they are kept and solved is new: numbers in lists instead of trees of shared objects, and linear.h for the
// arithmetic. SOW_LAYOUT_CHECK=1 has Darling's own solver (Reference) do each layout as well and tells where a place
// is another one.
class Engine {
public:
    enum Mode { LayoutMode, FitMode };

    enum Answer { Unseen, Same, Changed };

    explicit Engine(Mode mode) : mode(mode) {}

    bool busy = false;

    void layout(NSView *view) {
        Pass pass(*this, view);
        if (!constraints.empty()) {
            build();
            solve(arithmetic, 0);
            compare();
            applyResults();
        }
        pass.done = true;
    }

    // The root's size when it is pulled towards target at the given priority. A window's fit nearly always ends with
    // the size it had: that is so if, with the root held at that size, nothing of the same or a higher priority that
    // has to do with the root's size is left wanting. Only else the root's size becomes an unknown, which ties all
    // the groups together.
    bool fit(NSView *view, NSSize to, double priority, bool onlyWithConstraints, NSSize *result) {
        Pass pass(*this, view);
        if (onlyWithConstraints && constraints.empty()) {
            pass.done = true;
            return false;
        }
        target = to;
        targetPriority = priority;
        build();
        bool fits = false;
        if (to.width > 0 && to.height > 0) {
            hold(W, to.width);
            hold(H, to.height);
            solve(held, 2);
            fits = held.content(list, priority);
            front.clear();
        }
        if (fits) {
            *result = to;
        } else {
            solve(arithmetic, 0);
            *result = NSMakeSize(arithmetic.value[W], arithmetic.value[H]);
        }
        compare(result);
        pass.done = true;
        return true;
    }

    DarlingLayoutSolveCounts solveCounts() const {
        return {arithmetic.counts.passes, arithmetic.counts.passes - arithmetic.counts.same, arithmetic.counts.simplex,
                arithmetic.counts.same};
    }

    void forgetReads() { intrinsicSizesKnown = false; }

    bool intrinsicSizesUnchanged(NSView *view, uint64_t since) {
        return intrinsicSizesKnown && !busy && unchangedSince(view, since);
    }

    Answer answerOf(NSView *view) {
        int i = find(view);
        if (i < 0) return Unseen;
        if (!intrinsicSizesKnown || busy) return Changed;
        if (!items[i].reads.intrinsic) return Unseen;
        return readsUnchanged(view, items[i].reads) ? Same : Changed;
    }

private:
    // The unknowns of item i are 4 * i + these; y runs downwards from the root's top edge
    enum { X, Y, W, H };

    // view: of a guide its owner; parent: the superview's place, -1 outside; end: of its subtree
    struct Item {
        id object;
        NSView *view;
        int parent, end;
        bool guide, translates, flipped;
        ViewReads reads;
    };

    struct Source {
        NSLayoutConstraint *constraint;
        bool autoresizing;
    };

    Mode mode;
    linear::Solver arithmetic, held;
    bool intrinsicSizesKnown = false;

    // The views in the order of the tree, then the guides; kept until the next pass
    std::vector<Item> items;
    int views = 0;
    std::unordered_map<const void *, int> index;

    std::vector<NSLayoutConstraint *> constraints;
    NSView *root = nil;
    NSSize target = NSZeroSize;
    double targetPriority = 0;

    // known: conflicts that were told
    std::vector<linear::Constraint> front, hard, soft, list;
    std::vector<Source> hardFrom, softFrom;
    std::vector<std::pair<void *, linear::Constraint>> known;

    bool autoresizing_ = false;

    struct Pass {
        Engine &engine;
        bool done = false;

        Pass(Engine &engine, NSView *view) : engine(engine) {
            engine.busy = true;
            engine.begin(view);
        }

        ~Pass() {
            engine.intrinsicSizesKnown = done;
            if (!done) {
                engine.arithmetic.forget();
                engine.held.forget();
            }
            engine.constraints.clear();
            engine.root = nil;
            engine.busy = false;
        }
    };

    int find(const void *object) const {
        auto f = index.find(object);
        return f == index.end() ? -1 : f->second;
    }

    void begin(NSView *view) {
        intrinsicSizesKnown = false;
        root = view;
        items.clear();
        index.clear();
        constraints.clear();
        front.clear();
        hard.clear();
        soft.clear();
        hardFrom.clear();
        softFrom.clear();
        collect(view, -1);
        views = (int)items.size();
        for (int i = 0; i < views; i++) {
            for (NSLayoutGuide *g in [items[i].view layoutGuides]) {
                index[g] = (int)items.size();
                items.push_back({g, items[i].view, i, 0, true, false, false, ViewReads()});
            }
        }
    }

    void collect(NSView *view, int parent) {
        int me = (int)items.size();
        index[view] = me;
        items.push_back({view, view, parent, 0, false, (bool)[view translatesAutoresizingMaskIntoConstraints],
                         (bool)[view isFlipped], ViewReads()});
        for (NSLayoutConstraint *c in [view constraints])
            constraints.push_back(c);
        for (NSView *child in [view subviews])
            collect(child, me);
        items[me].end = (int)items.size();
    }

    // Whether the view still answers what the last pass read from it (nothing, if the pass did not use it).
    static bool readsUnchanged(NSView *view, const ViewReads &read) {
        if (read.intrinsic) {
            NSSize now = [view _intrinsicContentSizeForLayout];
            if (now.width != read.intrinsicSize.width || now.height != read.intrinsicSize.height) return false;
            for (int a = 0; a < 2; a++) {
                if ([view contentHuggingPriorityForOrientation:(NSLayoutConstraintOrientation)a] != read.hugging[a] ||
                    [view contentCompressionResistancePriorityForOrientation:(NSLayoutConstraintOrientation)a] !=
                        read.compression[a])
                    return false;
            }
        }
        if (read.insets) {
            NSEdgeInsets now = [view alignmentRectInsets];
            if (now.top != read.alignmentInsets.top || now.left != read.alignmentInsets.left ||
                now.bottom != read.alignmentInsets.bottom || now.right != read.alignmentInsets.right)
                return false;
        }
        return (!read.firstBaseline || [view firstBaselineOffsetFromTop] == read.firstBaselineOffset) &&
               (!read.lastBaseline || [view lastBaselineOffsetFromBottom] == read.lastBaselineOffset);
    }

    // As in Darling: a frame that an application sets on a view the pass sized stays until a pass is made for another
    // reason, as far as it only moves an origin that no constraint mentions.
    bool unchangedSince(NSView *view, uint64_t since) {
        if ([view _intrinsicInvalidatedAt] > since) {
            int i = find(view);
            if (i < 0) return false;
            const ViewReads &read = items[i].reads;
            if (mode == LayoutMode && ![view translatesAutoresizingMaskIntoConstraints] &&
                find([view superview]) >= 0) {
                NSRect now = [view frame], then = read.applied;
                if (!read.placed || (!read.keptX && now.origin.x != then.origin.x) ||
                    (!read.keptY && now.origin.y != then.origin.y) || now.size.width != then.size.width ||
                    now.size.height != then.size.height)
                    return false;
            }
            if (!readsUnchanged(view, read)) return false;
        }
        for (NSView *child in [view subviews])
            if (!unchangedSince(child, since)) return false;
        return true;
    }

    void add(linear::Constraint x, double c, int op, double strength = linear::Required,
             NSLayoutConstraint *source = nil) {
        x.clean();
        x.c += c;
        x.op = (signed char)op;
        x.strength = strength;
        bool h = strength >= linear::Required;
        (h ? hard : soft).push_back(x);
        (h ? hardFrom : softFrom).push_back({source, autoresizing_});
    }

    static linear::Constraint sum(std::initializer_list<linear::Term> t) {
        linear::Constraint x;
        for (auto &i : t)
            x.add(i.var, i.k);
        return x;
    }

    void hold(int var, double size) {
        linear::Constraint x;
        x.add(var, 1);
        x.c = -size;
        front.push_back(x);
    }

    // An edge or size of the alignment rectangle, times k, added to the constraint.
    void attribute(linear::Constraint &to, id object, NSInteger attr, double k) {
        int i = find(object);
        if (i < 0)
            [NSException raise:NSInvalidArgumentException format:@"Layout item is outside the view tree: %@", object];
        Item &g = items[i];
        int v = i * 4;
        if (attr == NSLayoutAttributeLeading || attr == NSLayoutAttributeTrailing) {
            bool rtl = [g.view userInterfaceLayoutDirection] == NSUserInterfaceLayoutDirectionRightToLeft;
            attr = (attr == NSLayoutAttributeLeading) != rtl ? NSLayoutAttributeLeft : NSLayoutAttributeRight;
        }
        NSEdgeInsets n = NSEdgeInsetsMake(0, 0, 0, 0);
        if (!g.guide) {
            if (!g.reads.insets) {
                g.reads.insets = true;
                g.reads.alignmentInsets = [g.view alignmentRectInsets];
            }
            n = g.reads.alignmentInsets;
        }
        auto put = [&](int origin, double size, double c) {
            if (origin >= 0) to.add(v + origin, k);
            if (size) to.add(v + (origin >= 0 ? origin + 2 : 0), k * size);
            to.c += k * c;
        };
        switch (attr) {
        case NSLayoutAttributeLeft: put(X, 0, n.left); return;
        case NSLayoutAttributeRight: put(X, 1, -n.right); return;
        case NSLayoutAttributeTop: put(Y, 0, n.top); return;
        case NSLayoutAttributeBottom: put(Y, 1, -n.bottom); return;
        case NSLayoutAttributeWidth:
            to.add(v + W, k);
            to.c -= k * (n.left + n.right);
            return;
        case NSLayoutAttributeHeight:
            to.add(v + H, k);
            to.c -= k * (n.top + n.bottom);
            return;
        case NSLayoutAttributeCenterX: put(X, .5, (n.left - n.right) / 2); return;
        case NSLayoutAttributeCenterY: put(Y, .5, (n.top - n.bottom) / 2); return;
        case NSLayoutAttributeFirstBaseline:
            if (g.guide) break;
            g.reads.firstBaseline = true;
            g.reads.firstBaselineOffset = [g.view firstBaselineOffsetFromTop];
            put(Y, 0, n.top + g.reads.firstBaselineOffset);
            return;
        case NSLayoutAttributeLastBaseline:
            if (g.guide) break;
            g.reads.lastBaseline = true;
            g.reads.lastBaselineOffset = [g.view lastBaselineOffsetFromBottom];
            put(Y, 1, -n.bottom - g.reads.lastBaselineOffset);
            return;
        default: break;
        }
        [NSException raise:NSInvalidArgumentException format:@"Unsupported layout attribute: %ld", (long)attr];
    }

    void intrinsic(int i) { // the intrinsic size is that of the alignment rectangle
        Item &g = items[i];
        ViewReads &r = g.reads;
        NSSize size = [g.view _intrinsicContentSizeForLayout];
        r.intrinsic = r.insets = true;
        r.intrinsicSize = size;
        NSEdgeInsets n = r.alignmentInsets = [g.view alignmentRectInsets];
        double least[] = {size.width, size.height}, inset[] = {n.left + n.right, n.top + n.bottom};
        for (int a = 0; a < 2; a++) {
            r.hugging[a] = [g.view contentHuggingPriorityForOrientation:(NSLayoutConstraintOrientation)a];
            r.compression[a] =
                [g.view contentCompressionResistancePriorityForOrientation:(NSLayoutConstraintOrientation)a];
            if (least[a] == NSViewNoIntrinsicMetric) continue;
            if (!std::isfinite(least[a]) || least[a] < 0)
                [NSException raise:NSInvalidArgumentException format:@"Invalid intrinsic size for %@", g.view];
            add(sum({{i * 4 + W + a, 1}}), -inset[a] - least[a], -1, r.hugging[a]);
            add(sum({{i * 4 + W + a, 1}}), -inset[a] - least[a], 1, r.compression[a]);
        }
    }

    // One axis of a view whose autoresizing mask counts as constraints: the margins and the size are each fixed or
    // flexible, and the flexible ones share what is left as they did when the layout began.
    void autoresizingAxis(const linear::Constraint &low, int extent, const linear::Constraint &high, int parentExtent,
                          double lowValue, double size, double highValue, bool lowGives, bool sizeGives,
                          bool highGives) {
        linear::Constraint part[3] = {low, sum({{extent, 1}}), high};
        double value[3] = {lowValue, size, highValue}, total = 0;
        bool gives[3] = {lowGives, sizeGives, highGives};
        int count = 0;
        if (!lowGives && !sizeGives && !highGives) {
            add(part[0], -lowValue, 0);
            add(part[1], -size, 0);
            return;
        }
        linear::Constraint rest = sum({{parentExtent, 1}});
        for (int i = 0; i < 3; i++) {
            if (gives[i]) {
                total += value[i];
                count++;
            } else {
                add(part[i], -value[i], 0);
                for (int j = 0; j < part[i].n; j++)
                    rest.add(part[i].t[j].var, -part[i].t[j].k);
                rest.c -= part[i].c;
            }
        }
        for (int i = 0; i < 3; i++) {
            if (gives[i]) {
                double share = total > 0 ? value[i] / total : 1.0 / count;
                linear::Constraint x = part[i];
                for (int j = 0; j < rest.n; j++)
                    x.add(rest.t[j].var, -share * rest.t[j].k);
                add(x, -share * rest.c, 0);
            }
        }
    }

    void autoresizing(int i) {
        NSView *view = items[i].view, *parent = items[items[i].parent].view;
        int g = i * 4, p = items[i].parent * 4;
        NSRect frame = [view frame], bounds = [parent bounds];
        NSUInteger mask = [view autoresizingMask];
        double lowX = frame.origin.x - bounds.origin.x, nearY = frame.origin.y - bounds.origin.y,
               farY = bounds.size.height - nearY - frame.size.height;
        autoresizingAxis(sum({{g + X, 1}, {p + X, -1}}), g + W, sum({{p + X, 1}, {p + W, 1}, {g + X, -1}, {g + W, -1}}),
                         p + W, lowX, frame.size.width, bounds.size.width - lowX - frame.size.width,
                         mask & NSViewMinXMargin, mask & NSViewWidthSizable, mask & NSViewMaxXMargin);
        linear::Constraint above = sum({{g + Y, 1}, {p + Y, -1}}),
                           below = sum({{p + Y, 1}, {p + H, 1}, {g + Y, -1}, {g + H, -1}});
        bool down = items[items[i].parent].flipped;
        autoresizingAxis(down ? above : below, g + H, down ? below : above, p + H, nearY, frame.size.height, farY,
                         mask & NSViewMinYMargin, mask & NSViewHeightSizable, mask & NSViewMaxYMargin);
    }

    // A place that no constraint ties to the root, and a size that no constraint decides, stay as they are. The
    // rules, and how macOS was watched for them, stand in Darling's keepUndeterminedOrigins; this counts the same
    // things in lists.
    std::vector<int> groups[2], leastOwner[2], mostOwner[2], mentioned, decided;

    static int home(std::vector<int> &up, int i) {
        while (up[i] != i)
            i = up[i] = up[up[i]];
        return i;
    }

    static void join(std::vector<int> &up, int a, int b) {
        a = home(up, a);
        b = home(up, b);
        if (a != b) up[a] = b;
    }

    void keepUndetermined() {
        int n = (int)items.size();
        mentioned.assign(n * 4, 0);
        decided.assign(n, 0);
        for (auto &g : groups) {
            g.resize(n);
            for (int i = 0; i < n; i++)
                g[i] = i;
        }
        auto look = [&](const linear::Constraint &x, bool autoresizing) {
            for (int axis = 0; axis < 2; axis++) {
                int first = -1;
                double all = 0;
                for (int i = 0; i < x.n; i++) {
                    if ((x.t[i].var & 3) == axis) {
                        int item = x.t[i].var >> 2;
                        if (first < 0)
                            first = item;
                        else
                            join(groups[axis], first, item);
                        all += x.t[i].k;
                    }
                }
                if (first >= 0 && std::fabs(all) > 1e-9) join(groups[axis], first, 0);
            }
            if (autoresizing) return;
            for (int i = 0; i < x.n; i++) {
                int var = x.t[i].var, item = var >> 2;
                mentioned[var]++;
                if (!(var & 1) || item == 0 || items[item].guide || items[item].translates) continue;
                double onY = 0, onHeight = 0;
                bool first = true, hosts = false;
                for (int j = 0; j < x.n; j++) {
                    int v = x.t[j].var;
                    hosts |= items[v >> 2].parent == item;
                    if (v == item * 4 + Y) onY = std::fabs(x.t[j].k);
                    if (v == item * 4 + H) onHeight = std::fabs(x.t[j].k);
                    if (j < i && (v & 1) && v >> 2 == item) first = false;
                }
                if (!first) continue;
                bool down = hosts ? items[item].flipped : items[items[item].parent].flipped;
                if (down ? onHeight > 1e-9 : std::fabs(onY - onHeight) > 1e-9) decided[item]++;
            }
        };
        for (size_t i = 0; i < hard.size(); i++)
            look(hard[i], hardFrom[i].autoresizing);
        for (size_t i = 0; i < soft.size(); i++)
            look(soft[i], softFrom[i].autoresizing);
        for (int axis = 0; axis < 2; axis++) { // which views a group reaches
            auto &least = leastOwner[axis], &most = mostOwner[axis];
            least.assign(n, n);
            most.assign(n, -1);
            for (int i = 0; i < n; i++) {
                int g = home(groups[axis], i), o = items[i].guide ? items[i].parent : i;
                least[g] = std::min(least[g], o);
                most[g] = std::max(most[g], o);
            }
        }
        for (int i = 1; i < views; i++) {
            Item &g = items[i];
            if (g.translates) continue;
            bool keep[2], own[2];
            for (int axis = 0; axis < 2; axis++) {
                int c = home(groups[axis], i);
                keep[axis] = c != home(groups[axis], 0);
                own[axis] = leastOwner[axis][c] >= i && mostOwner[axis][c] < g.end;
            }
            bool width = mentioned[i * 4 + W] == 1, height = decided[i] == 1;
            if (!keep[0] && !keep[1] && !width && !height) continue;
            NSView *parent = items[g.parent].view;
            NSPoint offset = [parent isKindOfClass:[NSClipView class]] ? NSZeroPoint : [parent bounds].origin;
            NSRect f = [g.view frame];
            int v = i * 4, p = g.parent * 4;
            if (keep[0]) {
                add(sum({{v + X, 1}, {p + X, -1}}), offset.x - f.origin.x, 0);
                join(groups[0], i, g.parent);
            }
            if (keep[1]) {
                if (items[g.parent].flipped)
                    add(sum({{v + Y, 1}, {p + Y, -1}}), offset.y - f.origin.y, 0);
                else
                    add(sum({{p + Y, 1}, {p + H, 1}, {v + Y, -1}, {v + H, -1}}), offset.y - f.origin.y, 0);
                join(groups[1], i, g.parent);
            }
            if (width) add(sum({{v + W, 1}}), -std::max<double>(0, f.size.width), 0);
            if (height) add(sum({{v + H, 1}}), -std::max<double>(0, f.size.height), 0);
            g.reads.keptX = keep[0] && own[0];
            g.reads.keptY = keep[1] && own[1];
        }
    }

    void build() {
        auto floor = [&](int i) {
            add(sum({{i * 4 + W, 1}}), 0, 1);
            add(sum({{i * 4 + H, 1}}), 0, 1);
        };
        if (mode == FitMode) {
            add(sum({{X, 1}}), 0, 0);
            add(sum({{Y, 1}}), 0, 0);
            floor(0);
            intrinsic(0);
        } else {
            NSRect b = [root bounds];
            add(sum({{X, 1}}), -b.origin.x, 0);
            add(sum({{Y, 1}}), items[0].flipped ? -b.origin.y : 0, 0);
            bool yields[2] = {false, false};
            // The root is held at its bounds, unless a required constraint is on its own size
            for (NSLayoutConstraint *own : constraints) {
                if ([own firstItem] != root || ([own secondItem] != nil && [own secondItem] != root) ||
                    ![own isActive] || [own priority] != NSLayoutPriorityRequired ||
                    [own relation] != NSLayoutRelationEqual)
                    continue;
                if ([own firstAttribute] == NSLayoutAttributeWidth) yields[0] = true;
                if ([own firstAttribute] == NSLayoutAttributeHeight) yields[1] = true;
            }
            for (int a = 0; a < 2; a++) {
                double size = a ? b.size.height : b.size.width;
                if (yields[a])
                    rootSoft.push_back({W + a, -size});
                else
                    hold(W + a, size);
            }
        }
        for (int i = 1; i < views; i++) {
            if (items[i].translates) {
                autoresizing_ = true;
                autoresizing(i);
                autoresizing_ = false;
            } else {
                floor(i);
                intrinsic(i);
            }
        }
        for (int i = views; i < (int)items.size(); i++)
            floor(i);
        for (NSLayoutConstraint *c : constraints) {
            if (![c isActive]) continue;
            double priority = [c priority];
            if (!std::isfinite(priority) || priority <= 0 || priority > NSLayoutPriorityRequired)
                [NSException raise:NSInvalidArgumentException format:@"Invalid layout priority: %@", c];
            linear::Constraint x;
            attribute(x, [c firstItem], [c firstAttribute], 1);
            if (id second = [c secondItem]) attribute(x, second, [c secondAttribute], -[c multiplier]);
            NSInteger relation = [c relation];
            if (relation < -1 || relation > 1)
                [NSException raise:NSInvalidArgumentException format:@"Invalid constraint relation: %@", c];
            add(x, -[c constant], (int)relation, priority == NSLayoutPriorityRequired ? linear::Required : priority, c);
        }
        keepUndetermined();
        for (auto &r : rootSoft)
            add(sum({{r.first, 1}}), r.second, 0, 1e6);
        rootSoft.clear();
        if (mode == FitMode) {
            add(sum({{W, 1}}), -target.width, 0, targetPriority);
            add(sum({{H, 1}}), -target.height, 0, targetPriority);
        }
    }

    std::vector<std::pair<int, double>> rootSoft;

    void solve(linear::Solver &with, int holds) {
        list.clear();
        list.reserve(front.size() + hard.size() + soft.size());
        list.insert(list.end(), front.begin(), front.end());
        list.insert(list.end(), hard.begin(), hard.end());
        list.insert(list.end(), soft.begin(), soft.end());
        uint64_t same = with.counts.same;
        with.pulling = [[root window] inLiveResize];
        with.solve((int)items.size() * 4, list, holds);
        if (mode != LayoutMode || with.counts.same != same) return;
        std::vector<std::pair<void *, linear::Constraint>> now;
        for (int i : with.broken) {
            NSLayoutConstraint *c = i < (int)front.size() ? nil : hardFrom[i - front.size()].constraint;
            now.push_back({c, list[i]});
            bool told = false;
            for (auto &k : known)
                told |= k.first == c && linear::same(k.second, list[i]);
            if (!told) {
                NSLog(
                    @"Unable to simultaneously satisfy constraints. Will attempt to recover by breaking constraint %@",
                    c ? [c description] : @"(a view frame)");
            }
        }
        known.swap(now);
    }

    void applyResults() {
        // Every result is made before a frame is changed
        const auto &v = arithmetic.value;
        std::vector<std::pair<int, NSRect>> frames;
        for (int i = 1; i < views; i++) {
            if (items[i].translates) continue;
            const Item &p = items[items[i].parent];
            int g = i * 4, o = items[i].parent * 4;
            NSRect r = NSMakeRect(v[g + X] - v[o + X], v[g + Y] - v[o + Y], v[g + W], v[g + H]);
            if (!p.flipped) r.origin.y = v[o + H] - r.origin.y - r.size.height;
            // Where a clip view is scrolled to is no input
            if (![p.view isKindOfClass:[NSClipView class]]) {
                NSPoint b = [p.view bounds].origin;
                r.origin.x += b.x;
                r.origin.y += b.y;
            }
            frames.push_back({i, r});
        }
        std::vector<std::pair<NSLayoutGuide *, NSRect>> guides;
        for (int i = views; i < (int)items.size(); i++) {
            int g = i * 4, o = items[i].parent * 4;
            NSRect r = NSMakeRect(v[g + X] - v[o + X], v[g + Y] - v[o + Y], v[g + W], v[g + H]);
            if (!items[items[i].parent].flipped) r.origin.y = v[o + H] - r.origin.y - r.size.height;
            guides.push_back({(NSLayoutGuide *)items[i].object, r});
        }
        NSMutableArray *keep = [NSMutableArray arrayWithCapacity:frames.size() + guides.size()];
        for (auto &f : frames)
            [keep addObject:items[f.first].object];
        for (auto &g : guides)
            [keep addObject:g.first];
        for (auto &f : frames) {
            NSView *view = items[f.first].view, *previous = viewBeingPlaced;
            viewBeingPlaced = view;
            NSRect before = [view frame];
            @try {
                [view setFrame:f.second];
            } @finally {
                viewBeingPlaced = previous;
            }
            ViewReads &reads = items[f.first].reads;
            reads.placed = true;
            reads.applied = [view frame];
            if (!NSEqualRects(before, reads.applied)) [[view superview] _solverMovedSubview];
        }
        for (auto &g : guides)
            [g.first setFrame:g.second];
    }

    void compare(NSSize *size = nullptr) {
        static const bool on = getenv("SOW_LAYOUT_CHECK") != nullptr;
        if (!on) return;
        static int passes, wrong;
        passes++;
        NSView *r = root;
        Reference other(mode == LayoutMode ? Reference::LayoutMode : Reference::FitMode);
        std::string message;
        NSMutableString *all = [NSMutableString string];
        DarlingLayoutUnlessException(
            [&] {
                other.target = target;
                other.targetPriority = targetPriority;
                other.begin(r);
                other.solve();
                for (int i = 0; i < (int)items.size() && (!size || !i); i++) {
                    auto &g = other.geometry.at(items[i].object);
                    double was[] = {g.x.value(), g.y.value(), g.width.value(), g.height.value()};
                    const double fit[] = {0, 0, size ? size->width : 0, size ? size->height : 0},
                                 *is = size ? fit : &arithmetic.value[i * 4];
                    if (std::fabs(was[0] - is[0]) + std::fabs(was[1] - is[1]) + std::fabs(was[2] - is[2]) +
                            std::fabs(was[3] - is[3]) >
                        .02) {
                        [all
                            appendFormat:@"\n[layout]   %d %s in %s: %g %g %g x %g, was %g %g %g x %g", i,
                                         object_getClassName(items[i].object),
                                         items[i].parent < 0 ? "-" : object_getClassName(items[items[i].parent].object),
                                         is[0], is[1], is[2], is[3], was[0], was[1], was[2], was[3]];
                    }
                }
                other.end();
            },
            &message);
        if (all.length) wrong++;
        if (all.length || passes % 100 == 0) {
            fprintf(stderr, "[layout] %s of %s, %zu items: %d of %d passes differ%s%s\n", size ? "fit" : "layout",
                    object_getClassName(r), items.size(), wrong, passes, message.c_str(),
                    [all length] > 1500 ? [[all substringToIndex:1500] UTF8String] : [all UTF8String]);
        }
    }
};
