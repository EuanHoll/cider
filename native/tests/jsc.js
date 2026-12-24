// Runs in Safari's own jsc on cider; prints "jsc: ok" when everything is right.
let bad = 0;
const check = (name, ok) => {
    if (!ok) {
        bad++;
        print("FAIL " + name);
    }
};
const timed = (name, f) => {
    const t = preciseTime();
    f();
    print(name + ": " + ((preciseTime() - t) * 1000).toFixed(0) + " ms");
};
timed("calls", () => {
    const fib = (n) => (n < 2 ? n : fib(n - 1) + fib(n - 2));
    check("fib", fib(32) === 2178309);
});
timed("floats", () => {
    let s = 0;
    for (let i = 1; i < 2e7; i++) s += 1 / (i * i);
    check("floats", Math.abs(s - Math.PI ** 2 / 6) < 1e-6);
});
timed("garbage collection", () => {
    const keep = new Map();
    for (let i = 0; i < 1.5e6; i++) {
        const o = { i, text: "item " + i, list: [i, i + 1] };
        if (i % 100 == 0) keep.set(i, o);
    }
    gc();
    let s = 0;
    for (const [k, o] of keep) s += o.list[1] - k;
    check("objects survive", s === 15000 && keep.get(5000).text === "item 5000");
});
timed("strings and regular expressions", () => {
    let t = "The quick brown fox — über 世界 ".repeat(5000);
    check("replace", t.replace(/(\p{L}+)\s/gu, "$1_").split("_").length > 30000);
    check("sort", [...t.slice(0, 50000)].sort().length === 50000);
    check("json", JSON.parse(JSON.stringify({ a: [1, { b: t }] })).a[1].b === t);
});
check(
    "exceptions",
    (() => {
        let n = 0;
        for (let i = 0; i < 20000; i++)
            try {
                if (i & 1) throw new Error(i);
                null.x;
            } catch (e) {
                n += e instanceof TypeError ? 1 : 2;
            }
        return n;
    })() === 30000,
);
check(
    "stack overflow is caught",
    (() => {
        const f = () => f() + 1;
        try {
            f();
        } catch (e) {
            return e instanceof RangeError;
        }
    })(),
);
check(
    "bigint",
    (2n ** 521n - 1n) % 1000000007n === BigInt((2n ** 521n - 1n) % 1000000007n) &&
        (12345678901234567890n * 98765432109876543210n).toString() === "1219326311370217952237463801111263526900",
);
check(
    "typed arrays",
    (() => {
        const f = new Float32Array(1000).fill(1.5),
            d = new DataView(f.buffer);
        d.setUint32(8, 0xdeadbeef, true);
        return new Uint8Array(f.buffer)[8] === 0xef && f.reduce((a, b, i) => (i == 2 ? a : a + b), 0) === 1498.5;
    })(),
);
// WebAssembly: loop summing i*i as i64, a memory access out of bounds (a fault that JSC turns into an exception)
const wasm = new Uint8Array([
    0, 97, 115, 109, 1, 0, 0, 0, 1, 11, 2, 96, 1, 127, 1, 126, 96, 1, 127, 1, 127, 3, 3, 2, 0, 1, 5, 3, 1, 0, 1, 7, 11,
    2, 1, 115, 0, 0, 3, 112, 101, 107, 0, 1, 10, 40, 2, 30, 1, 1, 126, 3, 64, 32, 1, 32, 0, 173, 32, 0, 173, 126, 124,
    33, 1, 32, 0, 65, 1, 107, 34, 0, 13, 0, 11, 32, 1, 11, 7, 0, 32, 0, 40, 2, 0, 11,
]);
if (typeof WebAssembly == "undefined") check("WebAssembly exists", false);
else {
    let w;
    try {
        w = new WebAssembly.Instance(new WebAssembly.Module(wasm)).exports;
    } catch (e) {
        check("wasm compiles: " + e, false);
    }
    if (w) {
        timed("WebAssembly", () => {
            for (let k = 0; k < 20; k++) check("wasm loop", w.s(2000000) === (2000000n * 2000001n * 4000001n) / 6n);
        });
        let hit = 0;
        for (let i = 0; i < 1000; i++)
            try {
                w.pek(0x7ffffff0);
            } catch (e) {
                hit += e instanceof WebAssembly.RuntimeError;
            }
        check("wasm bounds", hit === 1000 && w.pek(0) === 0);
    }
}
// other threads (jsc's test-only agents), each with its own heap, sharing memory
timed("threads", () => {
    const shared = new Int32Array(new SharedArrayBuffer(16));
    for (let i = 0; i < 4; i++)
        $262.agent.start(
            `$262.agent.receiveBroadcast(b => { const a = new Int32Array(b); let junk; for (let i = 0; i < 200000; i++) { Atomics.add(a, 0, 1); junk = { i } } Atomics.add(a, 1, 1); Atomics.notify(a, 1); $262.agent.leaving() })`,
        );
    $262.agent.broadcast(shared.buffer);
    const end = Date.now() + 20000;
    let n;
    while ((n = Atomics.load(shared, 1)) < 4 && Date.now() < end) Atomics.wait(shared, 1, n, 1000);
    check("atomics", shared[0] === 800000 && shared[1] === 4);
});
check(
    "dates",
    new Intl.DateTimeFormat("en-GB", { dateStyle: "long", timeZone: "Asia/Tokyo" }).format(new Date(1e12)) ===
        "9 September 2001",
);
print("time zone: " + Intl.DateTimeFormat().resolvedOptions().timeZone);
let done = false;
(async () => {
    let s = 0;
    for await (const x of (async function* () {
        for (let i = 0; i < 1000; i++) yield i;
    })())
        s += x;
    check("async", s === 499500);
    done = true;
})();
drainMicrotasks();
check("microtasks", done);
print(bad ? "jsc: " + bad + " failed" : "jsc: ok");
if (bad) throw 1;
