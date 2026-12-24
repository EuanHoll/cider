"""Write compat/moresymbols.inc: Tabler icons (MIT) for the system symbols that Safari uses and the set of
tools/symbols.py lacks. usage: moresymbols.py <folder of the @tabler/icons package>
"""

import os
import re
import sys

# symbol: icon, "+" for the filled one
MAP = """appearance.darkmode.inverse contrast; PrivacyReportShield shield-half; apple.page.menu file-text; apple.page.menu.badge.sparkles file-text; appstore building-store; arrow.down.document file-download; arrow.forward.square square-arrow-right
arrow.trianglehead.2.clockwise.rotate.90.circle refresh; bluetooth.circle.fill bluetooth; checkmark.rectangle.stack.fill square-check
chevron.backward.circle.fill +circle-chevron-left; chevron.down.2 chevrons-down; chevron.forward.2 chevrons-right; chevron.forward.circle circle-chevron-right
circle.righthalf.filled contrast; circlebadge.fill +circle; curlybraces.square braces; desktopcomputer.and.arrow.down device-desktop-down
dock.arrow.down.rectangle layout-bottombar; emoji.face.grinning mood-smile; emoji.face.grinning.inverse +mood-smile; envelope.badge.shield.half.filled mail
exclamationmark.arrow.triangle.2.circlepath refresh-alert; exclamationmark.icloud.fill cloud-exclamation; flag.and.flag.filled.crossed flag; folder.badge.gearshape folder-cog
folder.fill.badge.gearshape folder-cog; globe.badge.sparkles world-star; graduationcap.fill school; ipad.and.iphone devices
iphone.gen3.and.arrow.left.and.arrow.right.inward device-mobile-share; key key; gearshape.2 settings-cog; circle.dashed circle-dashed; key.2.on.ring.fill +key
lock.badge.clock lock; lock.badge.clock.fill +lock; macwindow.on.rectangle app-window; magnifyingglass.badge.sparkles zoom; magnifyingglass.circle.fill zoom
menubar.dock.rectangle layout-navbar; message message; message.fill +message; network.badge.shield.half.filled shield-half; network.connected.to.line.below network
note.text.badge.plus notes; paintpalette.fill +palette; person.2.badge.key.fill users; person.badge.key user-shield; person.badge.key.fill user-shield
person.lanyardcard.fill id-badge-2; pip.enter picture-in-picture-on; pip.exit picture-in-picture-off; questionmark.app help-square; questionmark.square.dashed help-square
rectangle.3.group.dashed layout-grid; rectangle.and.pencil.and.ellipsis forms; rectangle.expand.diagonal arrows-maximize; rectangle.inset.filled.and.person.filled user-screen
shared.with.you users; shield.lefthalf.filled shield-half; sidebar.squares.leading layout-sidebar; sparkle.magnifyingglass zoom; speaker.wave.2.fill volume
speaker.wave.3 volume; square.and.arrow.down.badge.xmark.fill download-off; square.and.arrow.down.fill download; square.and.arrow.down.on.square download
square.and.arrow.up.on.square share-2; square.fill.text.grid.1x2 layout-list; square.on.square.badge.person.crop copy; star.square.on.square copy-plus
star.square.on.square.fill copy-plus; text.below.photo.fill photo; text.line.3.summary align-left; text.page.badge.magnifyingglass file-search
text.page.badge.sparkles file-star; text.page.fill +file-text; text.page.slash file-off; text.page.slash.fill file-off; video.fill +video; video.slash.fill video-off
x.circle circle-x"""
icons, out, seen = os.path.join(sys.argv[1], 'icons'), [], set()
for pair in re.split(r'[;\n]\s*', MAP):
    name, icon = pair.split()
    filled = icon[0] == '+'
    assert name not in seen, name
    seen.add(name)
    f = os.path.join(icons, 'filled' if filled else 'outline', icon.lstrip('+') + '.svg')
    if filled and not os.path.exists(f):
        filled, f = False, os.path.join(icons, 'outline', icon[1:] + '.svg')
    if not os.path.exists(f):
        print('no icon', icon)
        continue
    d = re.findall(r'<path d="([^"]+)"', open(f).read())
    out.append('{ "%s", %d, "%s" },' % (name, filled, ' '.join(d)))
open(
    os.path.join(os.path.dirname(__file__), '..', 'compat', 'moresymbols.inc'), 'w', newline='\n', encoding='utf8'
).write(
    '// Made by tools/moresymbols.py: symbol, filled or lines, path. The drawings are Tabler icons (https://tabler.io/icons):\n//\n'
    + ''.join(
        ('// ' + l).rstrip() + '\n'
        for l in open(os.path.join(sys.argv[1], 'LICENSE'), encoding='utf8').read().strip().split('\n')
    )
    + '\n'.join(out)
    + '\n'
)
print(len(out), 'symbols')
