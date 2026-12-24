"use strict";
// The wallpaper: an orchard at sunset, or at night when the reader's system is dark. Drawn once pixel by pixel;
// clouds, apples and fireflies then move.
{
    const c = document.getElementById("scene"),
        g = c.getContext("2d"),
        night = matchMedia("(prefers-color-scheme: dark)"),
        still = matchMedia("(prefers-reduced-motion: reduce)");
    const DAY = {
        sky: ["#1d4a5c", "#2b6670", "#4c8a80", "#86ab85", "#c4c27c", "#efca6c", "#f8b557", "#f59a4e", "#ee7f4b"],
        sun: ["#fff6cf", "#ffe79a"],
        glow: "#ffd77a",
        cloud: ["#fff0c9", "#f5c78e", "#d99a7c"],
        far: ["#7f9c76", "#6d8c6c"],
        mid: ["#5b8a4c", "#4a7843", "#6d9b52"],
        near: ["#3b6b3a", "#2f5a34", "#5a8c42", "#7fae4d"],
        leaf: ["#1f4a33", "#2c6138", "#42803e", "#6ba046", "#a5c452"],
        small: ["#2f5f3c", "#417a3f", "#6a9c48"],
        bark: ["#3d2a26", "#5d3f30", "#86593a"],
        apple: ["#8f1d2c", "#d2342f", "#ff7a5c"],
        wood: ["#4a2e25", "#7b4a2d", "#a96a37", "#cf914d"],
        iron: "#39414a",
        front: "#23452d",
    };
    const NIGHT = {
        sky: ["#07131f", "#0a1c2a", "#0e2735", "#12323f", "#173e47", "#1e4b4e", "#275852", "#326455", "#3d6f57"],
        sun: ["#f4f1d5", "#d9dcc0"],
        glow: "#4d7d6b",
        cloud: ["#2c5557", "#21464b", "#1a393f"],
        far: ["#1d4644", "#183c3c"],
        mid: ["#16393a", "#123033", "#1b4541"],
        near: ["#0f2b2c", "#0b2326", "#17403a", "#21544a"],
        leaf: ["#071b20", "#0c282b", "#133936", "#1d5046", "#317058"],
        small: ["#0d2a2c", "#133736", "#1f4f47"],
        bark: ["#0f1b1e", "#1a2a2a", "#2b3e38"],
        apple: ["#54162a", "#8f2734", "#d2614f"],
        wood: ["#1b1c1f", "#2e2b29", "#463c31", "#64533d"],
        iron: "#1c262c",
        front: "#071a1c",
    };
    const BAYER = [0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5];
    let W,
        H,
        P,
        back,
        clouds = [],
        things = [],
        flies = [],
        seed;
    const rnd = () => (seed = (seed * 16807) % 2147483647) / 2147483647,
        pick = (a) => a[(rnd() * a.length) | 0];
    const layer = (w, h) => {
        const l = document.createElement("canvas");
        l.width = w;
        l.height = h;
        return l;
    };
    function clump(x, X, Y, r, tones) {
        // a ball of leaves with a ragged edge, lit from the upper right
        for (let j = -r - 1; j <= r + 1; j++)
            for (let i = -r - 1; i <= r + 1; i++) {
                const d = Math.hypot(i, j * 1.1) / r + (rnd() - 0.5) * 0.34;
                if (d > 1) continue;
                const lit = (i * 0.5 - j) / r + (BAYER[((X + i) & 3) + ((Y + j) & 3) * 4] / 16 - 0.5) * 0.55;
                x.fillStyle = tones[lit > 0.55 ? 2 : lit > -0.25 ? 1 : 0];
                x.fillRect(X + i, Y + j, 1, 1);
            }
    }
    const apple = (x, X, Y) => {
        x.fillStyle = P.apple[0];
        x.fillRect(X, Y + 1, 5, 3);
        x.fillRect(X + 1, Y, 3, 5);
        x.fillStyle = P.apple[1];
        x.fillRect(X + 1, Y + 1, 3, 2);
        x.fillRect(X + 2, Y, 2, 4);
        x.fillStyle = P.apple[2];
        x.fillRect(X + 3, Y + 1, 1, 1);
        x.fillStyle = P.bark[1];
        x.fillRect(X + 2, Y - 1, 1, 1);
    };
    function tree(x, X, Y, s) {
        // s: the crown's radius
        for (let j = 0; j < s * 1.5; j++) {
            const w = Math.max(2, s * 0.17 + (j > s * 1.3 ? (j - s * 1.3) * 0.8 : 0)),
                bend = (Math.sin((j / s) * 2) * s * 0.07) | 0;
            for (let i = -w | 0; i <= w; i++) {
                x.fillStyle = P.bark[i > w * 0.35 ? 2 : i < -w * 0.3 ? 0 : (i * 3 + j) % 5 ? 1 : 0];
                x.fillRect(X + i + bend, Y - j, 1, 1);
            }
        }
        for (const k of [-1, 1])
            for (let j = 0; j < s * 0.7; j++) {
                x.fillStyle = P.bark[k > 0 ? 1 : 0];
                x.fillRect((X + k * j * 0.8) | 0, (Y - s * 1.05 - j * 0.7) | 0, Math.max(2, s * 0.08), 2);
            }
        const cy = Y - s * 1.75,
            balls = [];
        for (let i = 0; i < 95; i++) {
            const a = rnd() * 6.283,
                d = Math.sqrt(rnd()) * s;
            balls.push([(X + Math.cos(a) * d * 1.12) | 0, (cy + Math.sin(a) * d * 0.8) | 0]);
        }
        balls.sort((a, b) => b[1] - b[0] * 0.35 - (a[1] - a[0] * 0.35));
        balls.forEach(([i, j], n) => {
            const t = Math.min(2, ((n / balls.length) * 3) | 0);
            clump(x, i, j, (s * (0.15 + rnd() * 0.1)) | 0, P.leaf.slice(t, t + 3));
        });
        const where = [];
        for (let n = 0; n < s * 0.3; n++) {
            const a = rnd() * 6.283,
                d = Math.sqrt(rnd()) * s * 0.85;
            const i = (X + Math.cos(a) * d * 1.05) | 0,
                j = (cy + s * 0.1 + Math.sin(a) * d * 0.7) | 0;
            apple(x, i, j);
            where.push([i, j]);
        }
        return where;
    }
    function barrel(x, X, Y) {
        for (let i = 0; i < 20; i++) {
            const b = Math.round(Math.sin(((i + 0.5) / 20) * Math.PI) * 2);
            for (let j = -b; j < 24 + b; j++) {
                const e = i < 3 ? 0 : i > 14 ? 3 : i > 8 ? 2 : 1;
                x.fillStyle =
                    (j + b > 3 && j + b < 7) || (j > 16 && j < 20)
                        ? i > 13
                            ? "#7b8790"
                            : P.iron
                        : i % 5 === 0
                          ? P.wood[0]
                          : P.wood[e];
                x.fillRect(X + i, Y - 24 + j, 1, 1);
            }
        }
        x.fillStyle = P.wood[0];
        x.fillRect(X + 9, Y - 12, 3, 3);
    }
    function crate(x, X, Y) {
        for (let i = 0; i < 6; i++) {
            apple(x, X + 1 + i * 4, Y - 18 - (i % 2));
        }
        for (let i = 1; i < 5; i++) apple(x, X + 2 + i * 4, Y - 21);
        for (let j = 0; j < 3; j++) {
            x.fillStyle = P.wood[2];
            x.fillRect(X, Y - 15 + j * 5, 28, 4);
            x.fillStyle = P.wood[3];
            x.fillRect(X, Y - 15 + j * 5, 28, 1);
            x.fillStyle = P.wood[0];
            x.fillRect(X, Y - 11 + j * 5, 28, 1);
        }
        x.fillStyle = P.wood[1];
        x.fillRect(X + 2, Y - 15, 3, 15);
        x.fillRect(X + 23, Y - 15, 3, 15);
    }
    function ladder(x, X, Y, h) {
        for (let j = 0; j < h; j++) {
            const s = (j * 0.22) | 0;
            x.fillStyle = P.wood[2];
            x.fillRect(X + s, Y - j, 2, 1);
            x.fillStyle = P.wood[3];
            x.fillRect(X + 11 + s - ((j * 0.05) | 0), Y - j, 2, 1);
            if (j % 8 === 5) {
                x.fillStyle = P.wood[2];
                x.fillRect(X + s, Y - j, 12, 2);
            }
        }
    }
    function hill(x, base, tall, f, tones, busy) {
        const top = [];
        for (let i = 0; i < W; i++) {
            top[i] = (base - (Math.sin(i / f + busy) * 0.6 + Math.sin((i / f) * 2.3 + busy * 2) * 0.28 + 1) * tall) | 0;
            for (let j = top[i]; j < H; j++) {
                const d = (j - top[i]) / (tall * 2.4) + (BAYER[(i & 3) + (j & 3) * 4] / 16 - 0.5) * 0.5;
                x.fillStyle = j < top[i] + 1 && tones[2] ? tones[2] : tones[d > 0.5 ? 1 : 0];
                x.fillRect(i, j, 1, 1);
            }
        }
        return top;
    }
    function build() {
        const k = Math.max(2, Math.round(innerWidth / 480));
        W = Math.ceil(innerWidth / k);
        H = Math.ceil(innerHeight / k);
        c.width = W;
        c.height = H;
        P = night.matches ? NIGHT : DAY;
        seed = 20261224;
        things = [];
        flies = [];
        back = layer(W, H);
        const x = back.getContext("2d"),
            low = H * 0.74,
            sx = (W * 0.9) | 0,
            sy = (H * 0.4) | 0,
            sr = Math.max(14, W * 0.045) | 0;
        for (let j = 0; j < H; j++)
            for (let i = 0; i < W; i++) {
                const d = Math.hypot(i - sx, j - sy) / sr;
                let v = Math.min(1, j / low) * (P.sky.length - 1) + BAYER[(i & 3) + (j & 3) * 4] / 16;
                if (d < 5) v += (5 - d) * 0.42;
                x.fillStyle = P.sky[Math.min(P.sky.length - 1, v | 0)];
                x.fillRect(i, j, 1, 1);
                if (d < 1.55 && (d < 1.25 || (i + j) % 2)) {
                    x.fillStyle = P.glow;
                    x.fillRect(i, j, 1, 1);
                }
                if (d < 1) {
                    x.fillStyle = P.sun[d < 0.8 ? 0 : 1];
                    x.fillRect(i, j, 1, 1);
                }
            }
        if (night.matches) {
            for (let n = 0; n < W * 0.4; n++) {
                const i = (rnd() * W) | 0,
                    j = (rnd() * H * 0.5) | 0;
                if (Math.hypot(i - sx, j - sy) < sr * 1.6) continue;
                x.fillStyle = pick(["#cfe6d8", "#6fa39a", "#3e6e70"]);
                x.fillRect(i, j, 1, 1);
                if (rnd() < 0.06) {
                    x.fillRect(i - 1, j, 3, 1);
                    x.fillRect(i, j - 1, 1, 3);
                }
            }
            for (const [a, b, r] of [
                [-0.3, -0.2, 0.2],
                [0.25, 0.3, 0.16],
                [0.05, -0.5, 0.11],
            ])
                for (let j = -9; j < 9; j++)
                    for (let i = -9; i < 9; i++)
                        if (Math.hypot(i, j) < sr * r) {
                            x.fillStyle = P.sun[1];
                            x.fillRect((sx + a * sr + i) | 0, (sy + b * sr + j) | 0, 1, 1);
                        }
        }
        hill(x, H * 0.73, H * 0.07, 47, P.far, 1.1);
        const top = hill(x, H * 0.82, H * 0.065, 71, P.mid, 3.9);
        for (let row = 0; row < 3; row++)
            for (let i = row * 9; i < W; i += 17 + row * 5) {
                const X = i + ((rnd() * 3) | 0),
                    Y = (top[Math.min(W - 1, i)] || H * 0.75) + 7 + row * 11,
                    r = (4 + row * 1.5) | 0;
                x.fillStyle = P.mid[1];
                x.fillRect(X - r, Y, r * 2, 2);
                x.fillStyle = P.bark[0];
                x.fillRect(X, Y - 4, 2, 5);
                for (let n = 0; n < 5; n++)
                    clump(x, (X + (rnd() - 0.5) * r * 1.4) | 0, (Y - 4 - r - (rnd() - 0.5) * r) | 0, r - 1, P.small);
                for (let n = 0; n < 2; n++) {
                    x.fillStyle = P.apple[1];
                    x.fillRect((X + (rnd() - 0.5) * r * 1.6) | 0, (Y - 5 - rnd() * r * 1.4) | 0, 1, 1);
                }
            }
        const near = hill(x, H * 0.915, H * 0.045, 90, P.near, 5.2),
            big = Math.min(62, Math.max(38, W * 0.115)),
            foot = (X) => near[Math.max(0, Math.min(W - 1, X | 0))] + 9;
        for (let n = 0; n < W * 1.3; n++) {
            const i = (rnd() * W) | 0,
                j = (near[i] + rnd() * (H - near[i])) | 0;
            x.fillStyle = pick([P.near[2], P.near[3], P.near[1]]);
            x.fillRect(i, j, 1, 2);
            if (rnd() < 0.3) x.fillRect(i + 1, j - 1, 1, 2);
        }
        const spots = [];
        for (const [f, s] of [
            [0.055, 1],
            [0.965, 0.92],
        ]) {
            const X = (W * f) | 0;
            x.fillStyle = P.near[1];
            for (let i = -big; i < big; i++)
                x.fillRect(X + i, (foot(X) - 1 + Math.abs(i) * 0.02) | 0, 1, (4 - (Math.abs(i) / big) * 3) | 0);
            spots.push(...tree(x, X, foot(X), (big * s) | 0).map((p) => [...p, foot(X)]));
        }
        ladder(x, (W * 0.075) | 0, foot(W * 0.09) + 4, big * 1.5);
        barrel(x, (W * 0.885) | 0, foot(W * 0.89) + 9);
        barrel(x, (W * 0.885 + 22) | 0, foot(W * 0.93) + 11);
        crate(x, (W * 0.105) | 0, foot(W * 0.12) + 12);
        for (let n = 0; n < 9; n++) {
            const X = (n % 2 ? rnd() * 0.15 : 0.86 + rnd() * 0.13) * W;
            apple(x, X | 0, (foot(X) + 2 + rnd() * 8) | 0);
        }
        for (let i = 0; i < W; i++) {
            const h = (3 + Math.abs(Math.sin(i * 0.9) * 3 + Math.sin(i * 0.37) * 3)) | 0;
            x.fillStyle = P.front;
            x.fillRect(i, H - h - Math.ceil(48 / k), 1, h + 60);
        }
        clouds = [
            [0.02, 0.1, 1],
            [0.36, 0.035, 0.8],
            [0.7, 0.13, 1.1],
            [0.88, 0.05, 0.7],
        ].map(([f, h, s]) => {
            const w = (84 * s) | 0,
                l = layer(w, 34),
                q = l.getContext("2d", { willReadFrequently: true });
            for (let n = 0; n < 9; n++) {
                const X = (14 + (n / 8) * (w - 28) + (rnd() - 0.5) * 6) | 0,
                    r = (5 + Math.sin((n / 8) * 3.14) * 9 * s) | 0;
                for (let j = -r; j < 0; j++)
                    for (let i = -r; i <= r; i++)
                        if (i * i + j * j < r * r) {
                            const u = (i * 0.5 - j) / r + BAYER[((X + i) & 3) + ((30 + j) & 3) * 4] / 40;
                            q.fillStyle = P.cloud[u > 0.95 ? 0 : u > 0.42 ? 1 : 2];
                            if (q.getImageData(X + i, 28 + j, 1, 1).data[3] === 0 || u > 0.7)
                                q.fillRect(X + i, 28 + j, 1, 1);
                        }
            }
            return { l, x: f * W, y: (h * H) | 0, v: 0.35 + 0.3 * rnd() };
        });
        things = spots.map(([X, Y, f]) => ({ X, Y, y: Y, f: f + 3 + rnd() * 8, v: 0, at: 4 + rnd() * 130, up: true }));
        for (let n = 0; n < (night.matches ? 34 : 12); n++)
            flies.push([rnd() * W, H * (0.45 + rnd() * 0.45), rnd() * 6.28, 0.3 + rnd()]);
        draw(0);
    }
    let last = 0;
    function draw(t) {
        g.drawImage(back, 0, 0);
        for (const q of clouds) {
            const w = q.l.width;
            g.drawImage(q.l, (((((q.x + t * q.v) % (W + w)) + W + w) % (W + w)) - w) | 0, q.y);
        }
        for (const a of things)
            if (t > a.at) {
                a.v += 0.16;
                a.y += a.v;
                if (a.y > a.f) {
                    a.y = a.f;
                    a.v *= -0.38;
                    if (Math.abs(a.v) < 0.4) a.v = 0;
                }
                if (t < a.at + 14) apple(g, a.X, a.y | 0);
                else {
                    a.y = a.Y;
                    a.v = 0;
                    a.at = t + 40 + Math.random() * 120;
                }
            }
        for (const [X, Y, p, s] of flies) {
            const on = Math.sin(t * 1.3 * s + p);
            if (on < -0.2) continue;
            const i = (X + Math.sin(t * 0.3 * s + p) * 16) | 0,
                j = (Y + Math.cos(t * 0.23 + p) * 9) | 0;
            g.fillStyle = on > 0.5 ? "#ffeea0" : "#d9b95a";
            g.fillRect(i, j, on > 0.5 ? 2 : 1, on > 0.5 ? 2 : 1);
        }
    }
    const loop = (n) => {
        if (n - last > 60 && !document.body.classList.contains("covered")) {
            last = n;
            draw(n / 1000);
        }
        requestAnimationFrame(loop);
    };
    build();
    let wait;
    addEventListener("resize", () => {
        clearTimeout(wait);
        wait = setTimeout(build, 120);
    });
    night.addEventListener("change", build);
    if (!still.matches) requestAnimationFrame(loop);
}
