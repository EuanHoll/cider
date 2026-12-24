// The window on the page: its tabs, address field, buttons and size.
"use strict";
const $ = (id) => document.getElementById(id),
    win = $("window"),
    page = $("page"),
    sections = [...page.querySelectorAll("section")],
    HOST = "cider.euanh.com";
const known = (id) => sections.some((s) => s.id === id && id !== "error");

// ---- tabs: each has its own way back ----
const place = (to) => ({ to, scroll: 0 }),
    tab = (to) => ({ past: [place(to)], at: 0 });
const first = known(location.hash.slice(1)) ? location.hash.slice(1) : "start";
let tabs = ["start", "install", "works"].map(tab),
    on = Math.max(0, ["start", "install", "works"].indexOf(first));
if (first === "how") {
    tabs.push(tab("how"));
    on = 3;
}
const here = (t = tabs[on]) => t.past[t.at],
    section = (to) => (known(to) ? $(to) : $("error"));
const shown = (to) => (known(to) ? HOST + $(to).dataset.path : to),
    title = (to) => (known(to) ? $(to).dataset.title : "Failed to open page");
const reasons = {
    "apple.com": "Apple would rather you bought a Mac.",
    "google.com": "You came all this way to go to Google?",
    "euanh.com": "That one does exist, but this Safari is only a drawing.",
    "netflix.com": "This Safari is only a drawing. The real one plays Netflix.",
    "youtube.com": "This Safari is only a drawing. The real one plays YouTube.",
};
function show(load = true) {
    const { to, scroll } = here(),
        bad = !known(to),
        t = tabs[on];
    for (const s of sections) s.hidden = s !== section(to);
    if (bad)
        $("why").textContent =
            "\u201c" +
            to +
            "\u201d didn\u2019t open. " +
            (reasons[to.replace(/^www\./, "").replace(/\/.*/, "")] || "This Safari is only a drawing on a web page.");
    $("address").value = shown(to);
    $("back").disabled = t.at === 0;
    $("next").disabled = t.at === t.past.length - 1;
    document.title = to === "start" ? "Cider: Safari on Windows" : title(to);
    $("tabs").replaceChildren(
        ...tabs.map((t, i) => {
            const d = document.createElement("div"),
                b = document.createElement("button"),
                x = document.createElement("button"),
                name = title(here(t).to);
            d.className = i === on ? "on" : "";
            b.role = "tab";
            b.ariaSelected = String(i === on);
            b.textContent = name;
            b.onclick = () => {
                leave();
                on = i;
                show(false);
            };
            x.className = "x";
            x.ariaLabel = "Close " + name;
            x.innerHTML = '<svg><use href="#i-x"/></svg>';
            x.onclick = () => drop(i);
            d.append(b, x);
            return d;
        }),
    );
    page.scrollTop = scroll;
    history.replaceState(null, "", known(to) && to !== "start" ? "#" + to : location.pathname);
    if (load) {
        const p = $("progress");
        p.className = "";
        void p.offsetWidth;
        p.className = "on";
    }
}
const leave = () => {
    here().scroll = page.scrollTop;
};
function go(to) {
    leave();
    const t = tabs[on];
    if (here().to !== to) {
        t.past.splice(t.at + 1);
        t.past.push(place(to));
        t.at++;
    } else here().scroll = 0;
    show();
}
function drop(i) {
    tabs.splice(i, 1);
    if (!tabs.length) {
        tabs = [tab("start")];
        on = 0;
        shut();
    } else if (on > i || on === tabs.length) on--;
    show(false);
}
$("back").onclick = () => {
    leave();
    tabs[on].at--;
    show();
};
$("next").onclick = () => {
    leave();
    tabs[on].at++;
    show();
};
$("again").onclick = () => {
    here().scroll = 0;
    show();
};
$("plus").onclick = () => {
    leave();
    tabs.push(tab("start"));
    on = tabs.length - 1;
    show();
};
$("address").onfocus = (e) => e.target.select();
$("address").onkeydown = (e) => {
    if (e.key === "Escape") {
        e.target.value = shown(here().to);
        e.target.blur();
    }
};
$("go").onsubmit = (e) => {
    e.preventDefault();
    const v = $("address")
        .value.trim()
        .replace(/^https?:\/\//i, "")
        .replace(/\/$/, "");
    $("address").blur();
    if (!v) return show(false);
    const mine = sections.find(
        (s) => s.id !== "error" && (v.toLowerCase() === HOST + s.dataset.path || v.toLowerCase() === s.id),
    );
    go(mine ? mine.id : v);
};
document.addEventListener("click", (e) => {
    const a = e.target.closest("a");
    if (a && a.hash && a.pathname === location.pathname && known(a.hash.slice(1))) {
        e.preventDefault();
        go(a.hash.slice(1));
    }
    if (a && "get" in a.dataset) setTimeout(go, 400, "install");
    if (!e.target.closest("#pop, #downloads")) pop(false);
    if (!e.target.closest("#menu, #begin") || e.target.closest("#menu > *")) menu(false);
    if (e.target.closest("[data-open]")) open();
});
addEventListener("hashchange", () => {
    const to = location.hash.slice(1);
    if (known(to)) go(to);
});

// ---- the window ----
new MutationObserver(() => {
    document.body.classList.toggle("covered", win.classList.contains("full") || innerWidth <= 700);
    away();
}).observe(win, { attributeFilter: ["class"] }); // the orchard can rest
const open = () => win.classList.remove("down", "shut"),
    shut = () => {
        win.classList.add("shut");
        away();
    },
    gone = () => /down|shut/.test(win.className),
    away = () => $("task").classList.toggle("off", gone());
$("close").onclick = shut;
$("minimise").onclick = () => {
    win.classList.add("down");
    away();
};
$("zoom").onclick = () => win.classList.toggle("full");
$("task").onclick = () => {
    if (gone()) open();
    else win.classList.add("down");
};
let x = 0,
    y = 0;
$("bar").onpointerdown = (e) => {
    if (e.target.closest("button, input, .address") || e.button || win.classList.contains("full") || innerWidth <= 700)
        return;
    const X = e.clientX - x,
        Y = e.clientY - y;
    $("bar").setPointerCapture(e.pointerId);
    win.classList.add("drag");
    $("bar").onpointermove = (m) => {
        x = Math.max(-innerWidth / 2, Math.min(innerWidth / 2, m.clientX - X));
        y = Math.max(-win.offsetTop, Math.min(innerHeight / 2, m.clientY - Y));
        win.style.setProperty("--x", x + "px");
        win.style.setProperty("--y", y + "px");
    };
    $("bar").onpointerup = $("bar").onpointercancel = () => {
        $("bar").onpointermove = null;
        win.classList.remove("drag");
    };
};
for (const side of ["n", "s", "e", "w", "ne", "nw", "se", "sw"]) {
    // every edge and corner makes it bigger or smaller
    const g = document.createElement("div");
    g.className = "grip " + side;
    win.append(g);
    g.onpointerdown = (e) => {
        if (e.button) return;
        e.preventDefault();
        g.setPointerCapture(e.pointerId);
        const r = win.getBoundingClientRect(),
            W = Math.min(480, r.width),
            H = Math.min(320, r.height);
        g.onpointermove = (m) => {
            const dx = m.clientX - e.clientX,
                dy = Math.max(m.clientY, 0) - e.clientY;
            let { left, top, right, bottom } = r;
            if (side.includes("e")) right = Math.max(left + W, right + dx);
            if (side.includes("w")) left = Math.min(right - W, left + dx);
            if (side.includes("s")) bottom = Math.max(top + H, Math.min(innerHeight - 48, bottom + dy));
            if (side.includes("n")) top = Math.min(bottom - H, top + dy);
            win.style.setProperty("--w", right - left + "px");
            win.style.setProperty("--h", bottom - top + "px");
            x = left - win.offsetLeft;
            y = top - win.offsetTop;
            win.style.setProperty("--x", x + "px");
            win.style.setProperty("--y", y + "px");
        };
        g.onpointerup = g.onpointercancel = () => {
            g.onpointermove = null;
        };
    };
}
addEventListener("resize", () => {
    if (
        parseFloat(win.style.getPropertyValue("--w")) > innerWidth ||
        parseFloat(win.style.getPropertyValue("--h")) > innerHeight - 48
    ) {
        for (const p of ["--w", "--h", "--x", "--y"]) win.style.removeProperty(p);
        x = y = 0;
    }
}); // too big for the browser's window now
$("bar").ondblclick = (e) => {
    if (!e.target.closest("button, input")) win.classList.toggle("full");
};
$("side").onclick = () => {
    const s = $("sidebar");
    s.hidden = !s.hidden;
    $("side").ariaExpanded = String(!s.hidden);
};
function pop(yes) {
    $("pop").hidden = !yes;
    $("downloads").ariaExpanded = String(yes);
}
$("downloads").onclick = () => pop($("pop").hidden);
function menu(yes) {
    $("menu").hidden = !yes;
    $("begin").ariaExpanded = String(yes);
}
$("begin").onclick = () => menu($("menu").hidden);
const toast = (t) => {
    $("toast").textContent = t;
    $("toast").classList.add("on");
    setTimeout(() => $("toast").classList.remove("on"), 1800);
};
$("share").onclick = async () => {
    const url = location.href;
    try {
        if (navigator.share && innerWidth <= 700) await navigator.share({ title: "Safari is back on Windows", url });
        else {
            await navigator.clipboard.writeText(url);
            toast("Link copied");
        }
    } catch {}
};
addEventListener("keydown", (e) => {
    if (e.key === "Escape") {
        pop(false);
        menu(false);
    }
});
const tick = () => {
    const d = new Date();
    $("clock").textContent =
        d.toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" }) + "\n" + d.toLocaleDateString();
};
tick();
setInterval(tick, 5000);
show(false);
addEventListener("load", () =>
    setTimeout(() => {
        page.scrollTop = 0;
    }),
); // the browser had gone to the heading by itself
