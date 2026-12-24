// Shared by the test pages: say(...) writes a line on the page and in the test server's log.
const say = (...a) => {
    const t = a.join(" ");
    document.getElementById("log").append(t + "\n");
    return fetch("report", { method: "POST", body: document.title + ": " + t }).catch(() => {});
};
addEventListener("error", (e) => say("ERROR", e.message));
addEventListener("unhandledrejection", (e) => say("REJECTED", e.reason));
const watch = (v, name) => {
    for (const e of "loadedmetadata canplay playing waiting stalled ended error seeked pause".split(" "))
        v.addEventListener(e, () =>
            say(
                name,
                e,
                e == "error"
                    ? v.error?.code + " " + v.error?.message
                    : e == "loadedmetadata"
                      ? `${v.videoWidth}x${v.videoHeight} ${v.duration}s`
                      : v.currentTime.toFixed(2),
            ),
        );
};
