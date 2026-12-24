#!/bin/bash
# Darling's constraint solver, with the class that lays out one view and all in it taken from
# compat/layoutengine.h, for compat/solver.m to put in the place of the one in Darling's AppKit. $1: folder for
# the object files. Its own class stays beside it as Reference, for SOW_LAYOUT_CHECK=1, with a correction: a
# constraint of lower priority that cannot be kept exactly is left out. Before, the layout of the whole window
# was given up, and a window that started with the sidebar stayed empty.
set -e
HERE=$(cd "$(dirname "$0")/.." && pwd)
. "$HERE/scripts/darling.sh"
C=$SRC/src/external/cocotron
A=$C/AppKit
O=$1
OURS=$HERE/compat
newer "$O/layout-solver.o" "$A/DarlingLayout.mm" "$0" "$OURS/linear.h" "$OURS/layoutengine.h" && exit 0
python3 - "$A/DarlingLayout.mm" "$O/solver.mm" <<'P'
import sys
s = open(sys.argv[1]).read()
def change(old, new):
    global s
    assert s.count(old) == 1, 'Darling changed its solver: ' + old
    s = s.replace(old, new)
change('            for (const auto &constraint : tier.frozen) solver.addConstraint(constraint);\n', '''            std::vector<kiwi::Constraint> kept;
            for (const auto &constraint : tier.frozen)
                if (DarlingLayoutUnlessUnsatisfiable([&] { solver.addConstraint(constraint); }))
                    kept.push_back(constraint);
            tier.frozen.swap(kept);
''')
change('class Engine {\npublic:\n', 'class Reference {\npublic:\n')
change('explicit Engine(Mode', 'explicit Reference(Mode')
change('\nprivate:\n    Mode mode;', '\n    Mode mode;')
change('Engine &engine;\n        bool done', 'Reference &engine;\n        bool done')
change('Pass(Engine &engine, NSView', 'Pass(Reference &engine, NSView')
change('};\n}\n\n@interface _NSViewLayoutEngines', '};\n#include "layoutengine.h"\n}\n\n@interface _NSViewLayoutEngines')
change('#include "DarlingLayoutCatch.h"\n', '#include "linear.h"\n#include <initializer_list>\n')
s = s.replace('_NSViewLayoutEngines', 'CiderLayoutEngines')
open(sys.argv[2], 'w').write(s)
P
CC="clang++ -target x86_64-apple-macos11 -isysroot $SDK -nostdinc++ -isystem $SRC/src/external/libcxx/include
    -I$A -I$A/private-include -I$A/include -I$C/CoreGraphics/include -I$C/Onyx2D/include $HEADERS -I$OURS
    -std=c++14 -fexceptions -fblocks -fno-objc-arc -O2 -w -fno-modules -DDARLING"
$CC -x objective-c++ -c "$O/solver.mm" -o "$O/layout-solver.o" &
$CC -c "$A/DarlingLayoutCatch.cpp" -o "$O/layout-catch.o"
wait $!
