// Offers a page Windows' PlayReady through WebKit's own encrypted media interface: see protectedfilms.m, which
// puts this into every page.
(() => {
    // The old interface (WebKitMediaKeys) said yes to Apple's FairPlay 1, which no Windows has, and a page that
    // believed it waited for ever (Netflix). It cannot be switched off as a feature: WebKit then ends each page
    // that uses the new one.
    if (window.WebKitMediaKeys)
        try {
            delete window.WebKitMediaKeys;
        } catch {}
    if (!window.isSecureContext || !navigator.requestMediaKeySystemAccess || !window.MediaKeys) return;
    const N = Navigator.prototype,
        ask = N.requestMediaKeySystemAccess,
        K = MediaKeys.prototype,
        S = MediaKeySession.prototype,
        A = MediaKeySystemAccess.prototype;
    const makeKeys = A.createMediaKeys,
        configOf = A.getConfiguration,
        makeSession = K.createSession,
        certify = K.setServerCertificate,
        generate = S.generateRequest;
    const no = (why) => new DOMException(why, "NotSupportedError"),
        own = (o, all) => {
            for (const k in all) Object.defineProperty(o, k, { value: all[k], configurable: true, writable: true });
        };
    const like = (f, name) => {
        Object.defineProperty(f, "name", { value: name });
        return f;
    };
    const bytes = (d) =>
        ArrayBuffer.isView(d) ? new Uint8Array(d.buffer, d.byteOffset, d.byteLength) : new Uint8Array(d);
    const base64 = (b) => {
        let s = "";
        for (let i = 0; i < b.length; i += 4096) s += String.fromCharCode(...b.subarray(i, i + 4096));
        return btoa(s);
    };
    const number = (b, i) => ((b[i] << 24) | (b[i + 1] << 16) | (b[i + 2] << 8) | b[i + 3]) >>> 0,
        word = (b, i) => String.fromCharCode(b[i], b[i + 1], b[i + 2], b[i + 3]);
    const boxes = (b, from, to) => {
        const all = [];
        let i = from;
        while (i + 8 <= to) {
            let n = number(b, i),
                h = 8;
            if (n === 1 && i + 16 <= to) {
                n = number(b, i + 8) * 4294967296 + number(b, i + 12);
                h = 16;
            }
            if (!n) n = to - i;
            if (n < h) break;
            all.push([word(b, i + 4), i + h, Math.min(i + n, to), i, i + n > to]);
            i += n;
        }
        return all;
    };
    const names = {
        "com.microsoft.playready": 2000,
        "com.microsoft.playready.recommendation": 2000,
        "com.microsoft.playready.recommendation.2000": 2000,
        "com.microsoft.playready.recommendation.3000": 3000,
        "com.microsoft.playready.hardware": 3000,
    };

    const native = (want, name) => {
        const types = want.initDataTypes || [];
        if (types.length && !types.some((t) => t === "cenc" || t === "keyids")) return null;
        const sessions = want.sessionTypes || ["temporary"];
        if (sessions.some((t) => t !== "temporary")) return null;
        const back = new Map(),
            turn = (list) =>
                (list || [])
                    .map((c) => {
                        const strong = String(c.robustness || ""),
                            level = strong === "3000" ? 3000 : names[name],
                            m = /^([^;]+);.*codecs *= *["']?([^"';]+)["']?/i.exec(c.contentType || "");
                        if (
                            !m ||
                            !["", "150", "2000", "3000"].includes(strong) ||
                            (c.encryptionScheme && !/^(cenc|cbcs)/.test(c.encryptionScheme)) ||
                            /; *(features|eotf) *=/i.test(c.contentType)
                        )
                            return null;
                        const t = m[1].trim() + '; codecs="' + m[2].trim() + ",prdy." + level + '"';
                        if (!back.has(t)) back.set(t, c);
                        return { contentType: t };
                    })
                    .filter((c) => c);
        const video = turn(want.videoCapabilities),
            audio = turn(want.audioCapabilities);
        if (
            ((want.videoCapabilities || []).length && !video.length) ||
            ((want.audioCapabilities || []).length && !audio.length) ||
            !(video.length + audio.length)
        )
            return null;
        const c = {
            initDataTypes: ["sinf"],
            distinctiveIdentifier: "optional",
            persistentState: "optional",
            sessionTypes: ["temporary"],
        };
        if (video.length) c.videoCapabilities = video;
        if (audio.length) c.audioCapabilities = audio;
        return [c, back];
    };
    const answer = (want, got, back) => {
        const list = (l) =>
            (l || []).map((c) => {
                const o = back.get(c.contentType) || {};
                return {
                    contentType: o.contentType || c.contentType,
                    robustness: o.robustness || "",
                    encryptionScheme: o.encryptionScheme || null,
                };
            });
        return {
            label: want.label || "",
            initDataTypes: (want.initDataTypes || []).filter((t) => t === "cenc" || t === "keyids"),
            audioCapabilities: list(got.audioCapabilities),
            videoCapabilities: list(got.videoCapabilities),
            distinctiveIdentifier: want.distinctiveIdentifier === "required" ? "required" : "not-allowed",
            persistentState: want.persistentState === "required" ? "required" : "not-allowed",
            sessionTypes: want.sessionTypes ? [...want.sessionTypes] : ["temporary"],
        };
    };

    const swap = [3, 2, 1, 0, 5, 4, 7, 6, 8, 9, 10, 11, 12, 13, 14, 15],
        playready = "9a04f07998404286ab92e65be0885f95",
        hex = (b) => [...b].map((x) => x.toString(16).padStart(2, "0")).join("");
    const keysOf = (b) => {
        const found = new Map(),
            add = (k) => {
                if (k.length === 16) found.set(hex(k), k);
            };
        for (const [name, i, end] of boxes(b, 0, b.length)) {
            if (name !== "pssh" || end - i < 24) continue;
            let p = i + 20;
            const ours = hex(b.subarray(i + 4, i + 20)) === playready;
            if (b[i]) {
                let n = number(b, p);
                p += 4;
                for (; n-- && p + 16 <= end; p += 16) add(b.slice(p, p + 16));
            }
            if (!ours) continue;
            const data = b.subarray(p + 4, Math.min(end, p + 4 + number(b, p)));
            for (let q = 6; q + 4 <= data.length;) {
                const kind = data[q] | (data[q + 1] << 8),
                    n = data[q + 2] | (data[q + 3] << 8);
                q += 4;
                if (kind === 1)
                    for (const m of new TextDecoder("utf-16le")
                        .decode(data.slice(q, q + n))
                        .matchAll(/<KID(?:>\s*([A-Za-z0-9+/=]+)\s*<|\s[^>]*?VALUE\s*=\s*["']([A-Za-z0-9+/=]+)["'])/g)) {
                        try {
                            const g = Uint8Array.from(atob(m[1] || m[2]), (c) => c.charCodeAt(0));
                            add(Uint8Array.from(swap, (i) => g[i]));
                        } catch {}
                    }
                q += n;
            }
        }
        return [...found.values()];
    };
    const sinf = (kid) => {
        const b = [
            0,
            0,
            0,
            20,
            ..."schm",
            0,
            0,
            0,
            0,
            ..."cenc",
            0,
            1,
            0,
            0,
            0,
            0,
            0,
            40,
            ..."schi",
            0,
            0,
            0,
            32,
            ..."tenc",
            0,
            0,
            0,
            0,
            0,
            0,
            1,
            8,
        ].map((x) => (typeof x === "string" ? x.charCodeAt(0) : x));
        return base64(Uint8Array.from([...b, ...kid]));
    };
    const ours = new WeakSet(),
        statuses = Object.getOwnPropertyDescriptor(S, "keyStatuses").get;
    const session = (s, level, keys) => {
        own(s, {
            generateRequest: like(async function (type, data) {
                if (!data || !data.byteLength) throw new TypeError("no initialization data");
                let b = bytes(data).slice(),
                    kids;
                if (type === "cenc") kids = keysOf(b);
                else if (type === "keyids")
                    kids = JSON.parse(new TextDecoder().decode(b)).kids.map((k) =>
                        Uint8Array.from(atob(k.replace(/-/g, "+").replace(/_/g, "/")), (c) => c.charCodeAt(0)),
                    );
                else throw no("this kind of initialization data is not supported: " + type);
                if (!kids.length) kids = [new Uint8Array(16)];
                return generate.call(
                    s,
                    "sinf",
                    new TextEncoder().encode(
                        JSON.stringify({ sinf: kids.map(sinf), cider: { level, type, data: base64(b) } }),
                    ),
                );
            }, "generateRequest"),
        });
        // Each key's own status. WebKit has the usable ones; the others are in halves behind them (media/keys.m)
        const all = () => {
            const list = [],
                half = new Map();
            statuses.call(s).forEach((status, id) => {
                const b = bytes(id);
                if (String.fromCharCode(...b.subarray(0, 5)) !== "cider") {
                    list.push([b.slice().buffer, status]);
                    return;
                }
                if (b[5] > 1) return;
                const n = b[6];
                if (!half.has(n)) half.set(n, [b[7], new Uint8Array(16)]);
                half.get(n)[1].set(b.subarray(8), b[5] * 8);
            });
            for (const [status, id] of half.values()) {
                const at = list.findIndex((k) => hex(new Uint8Array(k[0])) === hex(id)),
                    entry = [
                        id.buffer,
                        [
                            "usable",
                            "expired",
                            "output-downscaled",
                            "output-restricted",
                            "status-pending",
                            "internal-error",
                            "released",
                            "output-restricted",
                        ][status] || "internal-error",
                    ];
                if (at < 0) list.push(entry);
                else list[at] = entry;
            }
            return list;
        };
        const map = Object.create(MediaKeyStatusMap.prototype),
            find = (id) => {
                const h = hex(bytes(id));
                return all().find((k) => hex(new Uint8Array(k[0])) === h);
            };
        own(map, {
            has: (id) => !!find(id),
            get: (id) => (find(id) || [])[1],
            forEach(f, me) {
                for (const [id, status] of all()) f.call(me, status, id, map);
            },
            entries: () => all()[Symbol.iterator](),
            keys: () =>
                all()
                    .map((k) => k[0])
                    [Symbol.iterator](),
            values: () =>
                all()
                    .map((k) => k[1])
                    [Symbol.iterator](),
        });
        Object.defineProperty(map, Symbol.iterator, { value: map.entries, configurable: true, writable: true });
        Object.defineProperty(map, "size", { get: () => all().length, configurable: true });
        Object.defineProperty(s, "keyStatuses", { get: () => map, configurable: true });
        // A film stands still because its next piece has a key that cannot be used: the page hears it as
        // "waitingforkey", and not that a key has changed when none has
        const tell = (tries) => {
            const all = [
                ...new Set([
                    ...document.querySelectorAll("video,audio"),
                    ...[...elements.values()].map((r) => r.deref()),
                ]),
            ].filter((v) => v && v.mediaKeys === keys);
            for (const v of all) if (!v.ended) v.dispatchEvent(new Event("waitingforkey"));
            if (!all.length && tries) setTimeout(tell, 200, tries - 1);
        }; // a page may give the film its keys later
        let waits = 0,
            last = "";
        s.addEventListener("keystatuseschange", (e) => {
            let n = waits;
            statuses.call(s).forEach((status, id) => {
                const b = bytes(id);
                if (b[5] === 2 && String.fromCharCode(...b.subarray(0, 5)) === "cider") n = b[7];
            });
            const now = all()
                .map((k) => hex(new Uint8Array(k[0])) + k[1])
                .join();
            if (now === last) e.stopImmediatePropagation();
            last = now;
            if (n !== waits) {
                waits = n;
                tell(50);
            }
        });
        return s;
    };
    const access = (a, name, config, level) => {
        own(a, {
            getConfiguration: like(() => structuredClone(config), "getConfiguration"),
            createMediaKeys: like(async () => {
                const k = await makeKeys.call(a);
                await certify.call(k, new Uint8Array([1]));
                own(k, {
                    createSession: like((type) => {
                        if (type && type !== "temporary") throw no("only temporary sessions");
                        return session(makeSession.call(k), level, k);
                    }, "createSession"),
                    setServerCertificate: like(async () => false, "setServerCertificate"),
                });
                ours.add(k);
                return k;
            }, "createMediaKeys"),
        });
        Object.defineProperty(a, "keySystem", { value: name, configurable: true });
        return a;
    };
    const note = (what) => document.dispatchEvent(new Event("cider-film-" + what)); // for filmtry.js
    const answered = async function (name, configs) {
        if (/^com\.apple\.fps/.test(name)) throw no("there is no FairPlay here");
        if (!(name in names)) return ask.apply(this, arguments);
        for (const want of configs) {
            const n = native(want, name);
            if (!n) continue;
            let a;
            try {
                a = await ask.call(this, "com.apple.fps", [n[0]]);
            } catch {
                continue;
            }
            const got = configOf.call(a),
                first = (got.videoCapabilities || [])[0] || (got.audioCapabilities || [])[0];
            return access(
                a,
                name,
                answer(want, got, n[1]),
                first && /prdy\.3000/.test(first.contentType) ? 3000 : 2000,
            );
        }
        throw no("PlayReady does not play any of these here");
    };
    N.requestMediaKeySystemAccess = like(async function (name) {
        let a;
        try {
            a = await answered.apply(this, arguments);
        } catch (e) {
            if (e.name === "NotSupportedError" && name !== "org.w3.clearkey") note("refused");
            throw e;
        }
        if (name in names) note("given");
        return a;
    }, "requestMediaKeySystemAccess");

    // May a picture be shown here that asks for this version of HDCP? WebKit does not have this one, and without
    // it a page hears only with the licence that it has fetched too much. Windows knows two kinds: any HDCP, and
    // 2.2 or later. It does not say whether that is 2.3, so that is never claimed.
    if (window.MediaSource && !("getStatusForPolicy" in K))
        own(K, {
            getStatusForPolicy: like(async function (policy) {
                const v = policy && policy.minHdcpVersion;
                if (v === undefined) throw new TypeError("no policy");
                if (!ours.has(this)) throw no("not known for these keys");
                if (v === "") return "usable";
                const kind = /^1\.[0-4]$/.test(v) ? 1 : /^2\.[0-2]$/.test(v) ? 2 : 0;
                return kind &&
                    windows(
                        "com.microsoft.playready.recommendation",
                        `video/mp4;codecs="avc1,mp4a";features="hdcp=${kind}"`,
                    )
                    ? "usable"
                    : "output-restricted";
            }, "getStatusForPolicy"),
        });

    // Edge's own question for the same thing. A page that takes this browser for Edge asks it before any other,
    // and without an answer takes Google's Widevine for the only protection (Netflix). So it is there where the
    // user has chosen Edge in Develop > User Agent, and only there. Windows answers it (media/mp4.m): Edge asks
    // the same function.
    const plays = window.MediaSource && MediaSource.isTypeSupported.bind(MediaSource),
        hexOf = (s) => hex(new TextEncoder().encode(s));
    const windows = (name, type) => {
        name = String(name);
        if (!(name in names)) return false;
        return plays(
            `video/mp4; codecs="prdy.ask,${hexOf(name + "\n" + (type || 'video/mp4;codecs="avc1,mp4a"'))},${Math.floor(Date.now() / 20000)}"`,
        );
    }; // the time: screens come and go, and WebKit remembers each answer
    if (/\bEdg\/\d/.test(navigator.userAgent) && window.MediaSource && !window.MSMediaKeys) {
        const E = function MSMediaKeys() {
            throw new TypeError("Illegal constructor");
        };
        own(E, {
            isTypeSupported: like((name, type) => windows(name, type), "isTypeSupported"),
            isTypeSupportedWithFeatures: like(
                (name, type) => (windows(name, type) ? "probably" : ""),
                "isTypeSupportedWithFeatures",
            ),
        });
        Object.defineProperty(window, "MSMediaKeys", { value: E, configurable: true, writable: true });
    }

    const M = window.MediaCapabilities && MediaCapabilities.prototype,
        info = M && M.decodingInfo;
    if (info)
        M.decodingInfo = like(async function (c) {
            const k = c && c.keySystemConfiguration;
            if (!k) return info.apply(this, arguments); // WebKit says yes to every key system here, also to Widevine
            const { keySystemConfiguration, ...plain } = c,
                r = await info.call(this, plain),
                one = (m, t) =>
                    m
                        ? [
                              {
                                  contentType: m.contentType,
                                  robustness: (t && t.robustness) || "",
                                  encryptionScheme: (t && t.encryptionScheme) || null,
                              },
                          ]
                        : undefined;
            const want = {
                    initDataTypes: k.initDataType ? [k.initDataType] : [],
                    distinctiveIdentifier: k.distinctiveIdentifier,
                    persistentState: k.persistentState,
                    sessionTypes: k.sessionTypes,
                },
                v = one(c.video, k.video),
                s = one(c.audio, k.audio);
            if (v) want.videoCapabilities = v;
            if (s) want.audioCapabilities = s;
            let a = null;
            if (r.supported)
                try {
                    a = await navigator.requestMediaKeySystemAccess(k.keySystem, [want]);
                } catch {}
            return {
                supported: !!a,
                smooth: !!a && r.smooth,
                powerEfficient: !!a && r.powerEfficient,
                keySystemAccess: a,
                configuration: c,
            };
        }, "decodingInfo");

    const elements = new Map(),
        sourceOf = new WeakMap(),
        urls = new Map(),
        media = HTMLMediaElement.prototype,
        kinds = [window.MediaSource, window.ManagedMediaSource].filter((x) => x);
    const uses = (e, m) => {
        if (m) {
            sourceOf.set(e, m);
            elements.set(m, new WeakRef(e));
        }
    };
    const make = URL.createObjectURL;
    URL.createObjectURL = like(function (o) {
        const u = make.apply(this, arguments);
        if (kinds.some((k) => o instanceof k)) {
            urls.set(u, new WeakRef(o));
            if (urls.size > 64) urls.delete(urls.keys().next().value);
        }
        return u;
    }, "createObjectURL");
    const known = (u) => {
        const r = urls.get(String(u));
        return r && r.deref();
    };
    const watch = (p, name, find) => {
        const d = Object.getOwnPropertyDescriptor(p, name);
        if (d && d.set)
            Object.defineProperty(p, name, {
                ...d,
                set: like(function (v) {
                    d.set.call(this, v);
                    find(this, v);
                }, "set " + name),
            });
    };
    watch(media, "src", (e, v) => uses(e, known(v)));
    watch(media, "srcObject", (e, v) => {
        if (v && kinds.some((k) => v instanceof k)) uses(e, v);
    });
    watch(HTMLSourceElement.prototype, "src", (e, v) => {
        const m = known(v);
        if (m) setTimeout(() => uses(e.parentNode, m));
    });
    const attribute = Element.prototype.setAttribute;
    Element.prototype.setAttribute = like(function (n, v) {
        const r = attribute.apply(this, arguments);
        if (String(n).toLowerCase() === "src" && this instanceof HTMLMediaElement) uses(this, known(v));
        return r;
    }, "setAttribute");
    const owner = new WeakMap();
    for (const k of kinds) {
        const old = k.prototype.addSourceBuffer;
        if (Object.hasOwn(k.prototype, "addSourceBuffer"))
            k.prototype.addSourceBuffer = like(function () {
                const b = old.apply(this, arguments);
                owner.set(b, new WeakRef(this));
                return b;
            }, "addSourceBuffer");
    }
    const elementOf = (b) => {
        const m = owner.get(b)?.deref();
        if (!m) return null;
        const e = elements.get(m)?.deref();
        if (e) return e;
        for (const v of document.querySelectorAll("video,audio"))
            if (v.srcObject === m || known(v.currentSrc || v.src) === m) return v;
        return null;
    };
    for (const P of [window.SourceBuffer, window.ManagedSourceBuffer]) {
        if (!P || !Object.hasOwn(P.prototype, "appendBuffer")) continue;
        const append = P.prototype.appendBuffer;
        P.prototype.appendBuffer = like(function (d) {
            let found = null;
            try {
                const b = bytes(d);
                for (const [name, i, end, , cut] of boxes(b, 0, b.length))
                    if (name === "moov" && !cut) {
                        const all = boxes(b, i, end)
                            .filter((x) => x[0] === "pssh")
                            .map((x) => b.slice(x[3], x[2]));
                        if (all.length) {
                            found = new Uint8Array(all.reduce((n, x) => n + x.length, 0));
                            let at = 0;
                            for (const x of all) (found.set(x, at), (at += x.length));
                        }
                    }
            } catch {}
            const r = append.apply(this, arguments),
                e = found && elementOf(this);
            if (e)
                setTimeout(() =>
                    e.dispatchEvent(
                        new MediaEncryptedEvent("encrypted", { initDataType: "cenc", initData: found.buffer }),
                    ),
                );
            return r;
        }, "appendBuffer");
    }
})();
