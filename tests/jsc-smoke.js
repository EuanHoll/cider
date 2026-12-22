// Runs in Safari's own `jsc` binary. Prints one line per check.
function fib(n) { return n < 2 ? n : fib(n - 1) + fib(n - 2) }
const t = Date.now(), r = fib(32);
print("fib(32)=" + r + " in " + (Date.now() - t) + "ms");
print([3, 1, 2].toSorted().join(), "x".padStart(3, "ab"), /(?<y>\d{4})/.exec("in 2026").groups.y);
print(new Intl.DateTimeFormat("en-GB", { dateStyle: "long", timeZone: "UTC" }).format(new Date(0)));
