"""The site's pixel icons, as text: python icons.py writes them into index.html, between its two marks."""

import pathlib
import re

COLOURS = dict(
    K='#16302b',
    W='#fffbe6',
    a='#d5e8da',
    Y='#f7dc7a',
    G='#e3ae35',
    D='#b87614',
    R='#d2342f',
    P='#ff8f73',
    B='#86593a',
    L='#a5c452',
    O='#e0a860',
    o='#b57740',
    i='#8fa09c',
    g='#3b8a46',
    s='#cfc8a8',
    T='#23453f',
    E='#1f6b5a',
    b='#3f8fd0',
    c='#6fb7ea',
)
BIG = dict(
    glass='''..KKKKKKKKK.....
.KWaaaaaaaWK....
.KWaaaaaaaWK....
.KWYYYGYYGWK....
.KWYGGGGGDWK....
.KWGYGGYGDWK....
.KWGGGGGGDWK....
..KWGGYGDWKK....
..KWGGGGDWKBK...
...KWGGDWKKBKKK.
....KWWWKRRBRRRK
.....KWKRRRRRPRK
.....KWKRRRRRPRK
....KKWKRRRRRRRK
...KWWWWKRRRRRK.
...KKKKKKKKKKK..''',
    install='''......KKKK......
......KLLK......
......KLLK......
......KLLK......
...KKKKLLKKKK...
....KLLLLLLK....
.....KLLLLK.....
......KLLK......
KKKKKKKKKKKKKKKK
KOOOOOOOOOOOOOOK
KooooooooooooooK
KKKKKKKKKKKKKKKK
KOOOOOOOOOOOOOOK
KooooooooooooooK
KKKKKKKKKKKKKKKK
................''',
    works='''.....KKKKKK.....
..KKKKiiiiKKKK..
..KWWKKKKKKWWK..
..KWWWWWWWWWWK..
..KWWWWWWWWggK..
..KWWWWWWWggWK..
..KWggWWWggWWK..
..KWWggWggWWWK..
..KWWWgggWWWWK..
..KWWWWgWWWWWK..
..KWWWWWWWWWWK..
..KWsssssssWWK..
..KWWWWWWWWWWK..
..KWsssssWWWWK..
..KWWWWWWWWWWK..
..KKKKKKKKKKKK..''',
    how='''.......BB.......
......KRRK......
......KRRK......
.KKKKKKKKKKKKKK.
KWWWWWWWWWWWWWWK
KWWWWWWWWWWWWWWK
KWOWWOOWWWOWWOWK
KOOOWOOOWOOOWOOK
KRRRRRRRRRRRRRRK
KOOOOOOOOOOOOOOK
KooooooooooooooK
KYYYYYYYYYYYYYYK
KOOOOOOOOOOOOOOK
KooooooooooooooK
.KKKKKKKKKKKKKK.
................''',
    source='''................
.KKKKKKKKKKKKKK.
KiiiiiiiiiiiRiRK
KKKKKKKKKKKKKKKK
KTTTTTTTTTTTTTTK
KTLLTTTTTTTTTTTK
KTTLLTTTTTTTTTTK
KTTTLLTTTTTTTTTK
KTTLLTTTTTTTTTTK
KTLLTTYYYYYTTTTK
KTTTTTTTTTTTTTTK
KTTTTTTTTTTTTTTK
KTTTTTTTTTTTTTTK
.KKKKKKKKKKKKKK.
................
................''',
    blog='''..KKKKKKKKKKKK..
.KEEEEEEEEEEEEK.
KEEEEEEEEEEEEEEK
KEEEWWWWWWWWEEEK
KEEEWWWWWWWWEEEK
KEEEWWEEEEEEEEEK
KEEEWWEEEEEEEEEK
KEEEWWWWWWEELEEK
KEEEWWWWWWEEEEEK
KEEEWWEEEEEEEEEK
KEEEWWEEEEEEEEEK
KEEEWWWWWWWWEEEK
KEEEWWWWWWWWEEEK
KEEEEEEEEEEEEEEK
.KEEEEEEEEEEEEK.
..KKKKKKKKKKKK..''',
    panes='''................
.KKKKKKKKKKKKKK.
.KcccccKKcccccK.
.KcbbbbKKcbbbbK.
.KcbbbbKKcbbbbK.
.KcbbbbKKcbbbbK.
.KbbbbbKKbbbbbK.
.KKKKKKKKKKKKKK.
.KKKKKKKKKKKKKK.
.KcccccKKcccccK.
.KcbbbbKKcbbbbK.
.KcbbbbKKcbbbbK.
.KcbbbbKKcbbbbK.
.KbbbbbKKbbbbbK.
.KKKKKKKKKKKKKK.
................''',
)
SMALL = dict(
    side='''...........
###########
#..#......#
##.#......#
#..#......#
##.#......#
#..#......#
#..#......#
###########
...........
...........''',
    back='''......##...
.....##....
....##.....
...##......
..##.......
.##........
..##.......
...##......
....##.....
.....##....
......##...''',
    next='''...##......
....##.....
.....##....
......##...
.......##..
........##.
.......##..
......##...
.....##....
....##.....
...##......''',
    again='''....####.#.
...#....##.
..#....###.
.#.........
.#.........
.#.......#.
.#.......#.
..#.....#..
...#...#...
....###....
...........''',
    down='''....###....
....###....
....###....
....###....
..#######..
...#####...
....###....
.....#.....
...........
.#########.
.#########.''',
    share='''.....#.....
....###....
...#.#.#...
.....#.....
.....#.....
.##..#..##.
.#...#...#.
.#.......#.
.#.......#.
.#.......#.
.#########.''',
    plus='''...........
....##.....
....##.....
....##.....
.########..
.########..
....##.....
....##.....
....##.....
...........
...........''',
    x='''...........
..#.....#..
..##...##..
...##.##...
....###....
....###....
...##.##...
..##...##..
..#.....#..
...........
...........''',
)


def symbol(name, text):
    rows = text.split('\n')
    n = len(rows)
    assert all(len(r) == n for r in rows), (name, [len(r) for r in rows])
    runs = {}
    for y, r in enumerate(rows):
        for m in re.finditer(r'([^.])\1*', r):
            runs.setdefault(m[1], []).append(f'M{m.start()} {y}h{len(m[0])}v1h-{len(m[0])}z')
    return (
        f'<symbol id="i-{name}" viewBox="0 0 {n} {n}">'
        + ''.join(f'<path fill="{COLOURS.get(c, "currentColor")}" d="{"".join(d)}"/>' for c, d in runs.items())
        + '</symbol>'
    )


page = pathlib.Path(__file__).with_name('index.html')
t = page.read_text('utf8')
made = '\n'.join(symbol(*i) for i in [*BIG.items(), *SMALL.items()])
page.write_text(
    re.sub(r'(<!-- icons\.py -->).*?(<!-- end -->)', lambda m: m[1] + '\n' + made + '\n' + m[2], t, flags=re.S),
    'utf8',
    newline='\n',
)
