// Only with Safari.exe --log: what a page asks about protected films, what it gets, and its errors, for Safari's
// log (protectedfilms.m). Runs after playready.js.
(() => {
    const out = console.log.bind(console),
        text = (x) => {
            try {
                return x instanceof Error || x instanceof DOMException
                    ? x.name + ": " + x.message
                    : typeof x === "string"
                      ? x
                      : JSON.stringify(x);
            } catch {
                return String(x);
            }
        };
    const say = (...a) => {
        try {
            out("[film] " + a.map(text).join(" ").slice(0, 1500));
        } catch {}
    };
    const around = (o, name, before) => {
        const d = o && Object.getOwnPropertyDescriptor(o, name);
        if (!d || typeof d.value !== "function") return;
        Object.defineProperty(o, name, {
            ...d,
            value: function () {
                let r;
                try {
                    r = d.value.apply(this, arguments);
                } catch (e) {
                    say(before(arguments), "threw", e);
                    throw e;
                }
                if (r && typeof r.then === "function")
                    r.then(
                        (v) =>
                            say(
                                before(arguments),
                                "->",
                                v && v.supported !== undefined ? v.supported : typeof v === "string" ? v : "yes",
                            ),
                        (e) => say(before(arguments), "->", e),
                    );
                else say(before(arguments), "->", typeof r === "object" ? "an object" : r);
                return r;
            },
        });
    };
    around(Navigator.prototype, "requestMediaKeySystemAccess", (a) => "keys " + a[0] + " " + text(a[1]));
    around(window.MediaCapabilities && MediaCapabilities.prototype, "decodingInfo", (a) => "decoding " + text(a[0]));
    around(window.MediaSource, "isTypeSupported", (a) => "source " + a[0]);
    around(window.ManagedMediaSource, "isTypeSupported", (a) => "managed source " + a[0]);
    around(window.MSMediaKeys, "isTypeSupported", (a) => "Edge's " + [...a].join(" "));
    around(window.MSMediaKeys, "isTypeSupportedWithFeatures", (a) => "Edge's " + [...a].join(" "));
    around(window.WebKitMediaKeys, "isTypeSupported", (a) => "old keys " + a[0] + " " + a[1]);
    around(window.MediaKeySystemAccess && MediaKeySystemAccess.prototype, "createMediaKeys", () => "make keys");
    around(window.MediaKeySession && MediaKeySession.prototype, "generateRequest", (a) => "request " + a[0]);
    around(
        window.MediaKeySession && MediaKeySession.prototype,
        "update",
        (a) => "licence, bytes: " + (a[0] && a[0].byteLength),
    );
    around(window.MediaKeys && MediaKeys.prototype, "getStatusForPolicy", (a) => "policy " + text(a[0]));
    around(HTMLMediaElement.prototype, "setMediaKeys", () => "set keys");
    around(
        window.SourceBuffer && window.MediaSource && MediaSource.prototype,
        "addSourceBuffer",
        (a) => "buffer " + a[0],
    );
    // What a page listens for and what it hears about its keys: number of keys with each status, never the keys' names
    const ears = new Set(),
        known = new WeakSet(),
        listen = EventTarget.prototype.addEventListener,
        hears = /^(waitingforkey|encrypted|keystatuseschange)$/;
    EventTarget.prototype.addEventListener = function (n) {
        if (hears.test(n) && !ears.has(n)) (ears.add(n), say("listens for", n));
        if (n === "keystatuseschange" && this.keyStatuses && !known.has(this))
            (known.add(this), listen.call(this, n, () => say("key statuses", states(this))));
        return listen.apply(this, arguments);
    };
    const states = (s) => {
        const c = {};
        s.keyStatuses.forEach((x) => (c[x] = (c[x] || 0) + 1));
        return c;
    };
    for (const n of [
        "waitingforkey",
        "loadedmetadata",
        "loadeddata",
        "canplay",
        "playing",
        "waiting",
        "seeking",
        "seeked",
    ])
        listen.call(window, n, (e) => say("film", n, e.target.currentTime, e.target.videoWidth), true);
    // Requests: where to and the answer's number. Never what stands behind the "?", which may be secret.
    const place = (u) => {
            try {
                const l = new URL(u, location.href);
                return l.protocol === "blob:" || l.protocol === "data:" ? l.protocol : l.host + l.pathname.slice(0, 90);
            } catch {
                return "?";
            }
        },
        began = performance.now.bind(performance);
    const f = window.fetch;
    if (f)
        window.fetch = function (u, o) {
            const t = began(),
                w = ((o && o.method) || (u && u.method) || "GET") + " " + place((u && u.url) || u),
                r = f.apply(this, arguments);
            r.then(
                (a) => say("fetch", w, a.status, Math.round(began() - t) + " ms"),
                (e) => say("fetch", w, "failed", e),
            );
            return r;
        };
    const X = XMLHttpRequest.prototype,
        open = X.open,
        send = X.send,
        asked = new WeakMap();
    X.open = function (m, u) {
        asked.set(this, m + " " + place(u));
        return open.apply(this, arguments);
    };
    X.send = function () {
        const t = began();
        this.addEventListener("loadend", () =>
            say("xhr", asked.get(this), this.status || "failed", Math.round(began() - t) + " ms"),
        );
        return send.apply(this, arguments);
    };
    // A page's "error" event hides what went wrong in scripts from another host (most players), so errors in
    // what timers call are noted where they happen.
    const about = (e) =>
        e instanceof Error
            ? e.name +
              ": " +
              e.message +
              " " +
              String(e.stack || "")
                  .split("\n")
                  .slice(0, 6)
                  .join(" < ")
            : e;
    for (const n of ["setTimeout", "setInterval"]) {
        const old = window[n];
        window[n] = function (f, ...a) {
            return old.call(
                this,
                typeof f === "function"
                    ? function () {
                          try {
                              return f.apply(this, arguments);
                          } catch (e) {
                              say("error in a timer", about(e));
                              throw e;
                          }
                      }
                    : f,
                ...a,
            );
        };
    }
    addEventListener(
        "error",
        (e) => {
            if (e.message) say("error", e.message);
            else if (e.target && e.target.error) say("film error", e.target.error.code, e.target.error.message);
        },
        true,
    );
    addEventListener("unhandledrejection", (e) => say("rejected", about(e.reason)));
    // Players keep their talk with the service in WebCrypto and IndexedDB. Only the kind of each call and how it
    // ended, never a key or data.
    const kind = (a) => {
        try {
            return a && a.name
                ? [a.name, a.hash && (a.hash.name || a.hash), a.modulusLength || a.length || "", a.namedCurve || ""]
                      .filter((x) => x)
                      .join("/")
                : typeof a === "string" && a.length < 20
                  ? a
                  : a && a.algorithm
                    ? "key:" + a.algorithm.name + "/" + a.type + "/" + a.usages
                    : Array.isArray(a)
                      ? a.join("+")
                      : typeof a === "boolean"
                        ? a
                        : ArrayBuffer.isView(a) || a instanceof ArrayBuffer
                          ? "bytes"
                          : typeof a;
        } catch {
            return "?";
        }
    };
    if (window.SubtleCrypto)
        for (const n of [
            "importKey",
            "exportKey",
            "generateKey",
            "deriveKey",
            "deriveBits",
            "wrapKey",
            "unwrapKey",
            "encrypt",
            "decrypt",
            "sign",
            "verify",
        ])
            around(SubtleCrypto.prototype, n, (a) => "crypto " + n + " " + [...a].map(kind).join(", "));
    const D = window.IDBFactory && IDBFactory.prototype;
    if (D) {
        const old = D.open;
        D.open = function (n) {
            const r = old.apply(this, arguments);
            r.addEventListener("success", () => say("database", n, "open"));
            r.addEventListener("error", () => say("database", n, r.error));
            r.addEventListener("blocked", () => say("database", n, "blocked"));
            return r;
        };
    }
    for (const n of ["get", "put", "add", "delete", "clear", "openCursor", "getAll"]) {
        const P = window.IDBObjectStore && IDBObjectStore.prototype,
            old = P && P[n];
        if (old)
            P[n] = function () {
                let r;
                try {
                    r = old.apply(this, arguments);
                } catch (e) {
                    say("database", n, "threw", e);
                    throw e;
                }
                r.addEventListener("error", () => say("database", this.name, n, r.error));
                return r;
            };
    }
    if (window.IDBDatabase) {
        const P = IDBDatabase.prototype,
            old = P.transaction;
        P.transaction = function () {
            let t;
            try {
                t = old.apply(this, arguments);
            } catch (e) {
                say("database transaction threw", e);
                throw e;
            }
            t.addEventListener("abort", () => say("database transaction ended", t.error));
            return t;
        };
    }
    // What a page hands over: the boxes of each piece by name and size, not what is in them, and the films a
    // page has made, also those it has not put anywhere yet (window.ciderFilms).
    const tree = (b, i, end, deep) => {
        const o = [];
        while (i + 8 <= end && o.length < 12) {
            const v = new DataView(b.buffer, b.byteOffset + i, 8),
                n = v.getUint32(0),
                t = String.fromCharCode(...b.subarray(i + 4, i + 8));
            if (n < 8) {
                o.push(t + " " + n);
                break;
            }
            o.push(
                t +
                    " " +
                    n +
                    (deep && /^(moov|moof|traf|trak|mdia|minf|stbl|mvex)$/.test(t) && i + n <= end
                        ? "(" + tree(b, i + 8, i + n, deep - 1) + ")"
                        : i + n > end
                          ? " cut"
                          : ""),
            );
            i += n;
        }
        return o.join(", ");
    };
    const B = window.SourceBuffer && SourceBuffer.prototype,
        films = (window.ciderFilms = []);
    if (B) {
        const old = B.appendBuffer,
            number = new WeakMap();
        let last = 0,
            told = 0;
        B.appendBuffer = function (d) {
            if (!number.has(this)) number.set(this, ++last);
            if (told++ < 40)
                try {
                    const b = ArrayBuffer.isView(d)
                        ? new Uint8Array(d.buffer, d.byteOffset, d.byteLength)
                        : new Uint8Array(d);
                    say("piece for buffer", number.get(this), b.length, tree(b, 0, b.length, 7));
                } catch {}
            return old.apply(this, arguments);
        };
    }
    for (const n of ["src", "srcObject"]) {
        const d = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, n);
        if (d && d.set)
            Object.defineProperty(HTMLMediaElement.prototype, n, {
                ...d,
                set(v) {
                    if (!films.includes(this)) {
                        films.push(this);
                        if (films.length > 9) films.shift();
                        this.addEventListener("error", () =>
                            say("film error", this.error && this.error.code, this.error && this.error.message),
                        );
                        for (const n of [
                            "waitingforkey",
                            "loadedmetadata",
                            "loadeddata",
                            "canplay",
                            "playing",
                            "waiting",
                            "seeking",
                            "seeked",
                        ])
                            listen.call(
                                this,
                                n,
                                () => this.isConnected || say("film", n, this.currentTime, this.videoWidth),
                            );
                    }
                    d.set.call(this, v);
                },
            });
    }
    say("page", location.host, navigator.userAgent);
})();
