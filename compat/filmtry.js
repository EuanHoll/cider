// Did a protected film play? For useragent.m, which shows a site another browser when it did not. Runs in a
// world of its own; playready.js says what a page asked for and got.
(() => {
    const tell = (what) => {
            try {
                webkit.messageHandlers.ciderFilm.postMessage(what);
            } catch {}
        },
        now = () => performance.now(),
        edge = /\bEdg\/\d/.test(navigator.userAgent);
    let touched = -1e9,
        refused = 0,
        given = false,
        done = false,
        timer = 0;
    for (const n of ["pointerdown", "keydown"])
        addEventListener(
            n,
            (e) => {
                if (e.isTrusted) touched = now();
            },
            true,
        );
    const films = () => [...document.querySelectorAll("video,audio")],
        runs = (v) => !v.paused && !v.ended && v.readyState > 2 && v.currentTime > 0;
    // Many pages only ask what there is. A film was meant if the question came soon after a click or key, or if
    // the page is one for watching.
    const meant = () =>
        (refused - touched >= 0 && refused - touched < 20000) ||
        /(^|[^a-z])(watch|play|player|playback|videos?|episodes?|stream|live|embed)([^a-z]|$)/i.test(location.pathname);
    const writes = () =>
        [...document.querySelectorAll("input,textarea")].some((e) =>
            /^(hidden|checkbox|radio|button|submit|range)$/.test(e.type) ? false : e.value !== e.defaultValue,
        ); // a new start of the page would lose it
    const look = () => {
        if (done || document.visibilityState !== "visible" || innerWidth < 300 || innerHeight < 150) return;
        if (given) {
            if (edge && films().some((v) => v.mediaKeys && runs(v) && v.currentTime > 1)) finish("played");
            return;
        }
        if (refused && now() - refused > (edge ? 6000 : 2000) && meant() && !films().some(runs) && !writes())
            finish(edge ? "failed" : "refused");
    };
    const finish = (what) => {
            done = true;
            clearInterval(timer);
            tell(what);
        },
        begin = () => {
            if (!timer && !done) {
                let n = 0;
                timer = setInterval(() => {
                    look();
                    if (++n > 120) (clearInterval(timer), (timer = 0));
                }, 1000);
            }
        };
    document.addEventListener("cider-film-refused", () => {
        refused = now();
        begin();
    });
    document.addEventListener("cider-film-given", () => {
        given = true;
        begin();
    });
})();
