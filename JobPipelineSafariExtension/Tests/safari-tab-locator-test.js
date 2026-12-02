const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

const source = fs.readFileSync(path.join(__dirname, "../Resources/background.js"), "utf8");
const target = "https://www.zhipin.com/job_detail/AbC-123.html?sid=private";
const match = { id: 7, url: "https://m.zhipin.com/mpa/html/weijd/weijd-job/AbC-123?track=1", windowId: 12 };
const other = { id: 8, url: "https://www.zhipin.com/job_detail/abc-123.html", windowId: 4 };

function fixture({ tabs = [match, other], read = () => match, queryDelay = false, permitDelay = false, readDelay = false, queryError, focusError = false, permitStatus = 204 } = {}) {
    let time = 1_000, changed = false, onMessage;
    const requests = [], operations = [];
    const context = vm.createContext({
        URL,
        crypto: require("node:crypto"),
        Date: class extends Date { static now() { return time; } },
        setTimeout: () => {},
        console: { log() {}, warn() {}, error() {} },
        browser: {
            runtime: { connectNative: () => ({
                onMessage: { addListener: callback => { onMessage = callback; } },
                onDisconnect: { addListener() {} }
            }) },
            tabs: {
                query: async () => {
                    if (queryDelay) time = 2_000;
                    if (queryError) throw new Error(queryError);
                    return tabs;
                },
                get: async id => {
                    if (readDelay) time = 2_000;
                    return { ...read(id), active: changed };
                },
                update: async (id, options) => {
                    operations.push(["tab", id, options.active]);
                    changed = true;
                }
            },
            windows: { update: async (id, options) => {
                operations.push(["window", id, options.focused]);
                if (focusError) throw new Error("Focus unavailable");
                return { id, focused: true };
            } }
        },
        fetch: async (url, options) => {
            const action = url.split("/").at(-1);
            requests.push({ action, ...JSON.parse(options.body) });
            if (action === "activate" && permitDelay) time = 2_000;
            return { status: action === "activate" ? permitStatus : 202 };
        }
    });
    vm.runInContext(source, context);
    const request = { requestId: "fixture-id", callbackToken: "fixture-token", deadlineMs: 2_000, url: target };
    return { requests, operations, request,
        run: overrides => context.locateBossJobTab({ ...request, ...overrides }),
        dispatch: () => onMessage({ name: "locateBossJobTab", userInfo: request })
    };
}
const result = f => f.requests.findLast(request => request.action === "result")?.result;

async function main() {
    const single = fixture();
    single.dispatch();
    await new Promise(resolve => setImmediate(resolve));
    assert.deepEqual(single.operations, [["tab", 7, true], ["window", 12, true]]);
    assert.deepEqual(result(single), { status: "matched", tab_activated: true, window_focused: true });
    assert.equal(single.requests[0].callbackToken, "fixture-token");
    await single.run();
    assert.equal(single.requests.length, 2, "Duplicate dispatch must not repeat browser actions or results");
    assert(!JSON.stringify(single.requests).includes("track="), "Callback leaked browsing URLs");

    const multiple = fixture({ tabs: [match, { ...match, id: 9, windowId: 4 }] });
    await multiple.run();
    assert.deepEqual(result(multiple), { status: "multiple_matches", match_count: 2 });
    assert.deepEqual(multiple.operations, []);

    const none = fixture({ tabs: [other, { ...match, url: target.replace("AbC-123", "AbC-1234") }, { id: 99 }] });
    await none.run();
    assert.equal(result(none).status, "not_found");
    assert.deepEqual(none.operations, []);

    const invalid = [
        "http://www.zhipin.com/job_detail/AbC-123.html", target.replace("www.zhipin.com", "zhipin.com.example.org"),
        target.replace("www.zhipin.com", "evilzhipin.com"), target.replace("job_detail", "company"),
        target.replace("AbC-123", "%41bC-123"), "https://www.zhipin.com/job_detail/",
        target.replace("www.zhipin.com", "user@www.zhipin.com"), target.replace(".html", "/child")
    ];
    for (const url of invalid) {
        const bad = fixture();
        await bad.run({ url });
        assert.equal(result(bad).status, "invalid_source_url", url);
        assert.deepEqual(bad.operations, []);
    }

    for (const [options, status] of [
        [{ read: () => { throw new Error("No tab with id 7"); } }, "tab_unavailable"],
        [{ read: () => other }, "tab_changed"],
        [{ read: () => ({ ...match, url: undefined }) }, "permission_denied"],
        [{ queryError: "Tabs permission denied" }, "permission_denied"],
        [{ focusError: true }, "partial_success"]
    ]) {
        const f = fixture(options);
        await f.run();
        assert.equal(result(f).status, status);
        if (status === "partial_success") assert.deepEqual(result(f), { status, tab_activated: true, window_focused: false });
        else assert.deepEqual(f.operations, []);
    }

    for (const [options, overrides, requests] of [
        [{}, { deadlineMs: 1_000 }, 0],
        [{ queryDelay: true }, {}, 0],
        [{ permitDelay: true }, {}, 1],
        [{ readDelay: true }, {}, 1],
        [{ permitStatus: 404 }, {}, 1],
        [{ permitStatus: 409 }, {}, 1]
    ]) {
        const f = fixture(options);
        await f.run(overrides);
        assert.deepEqual(f.operations, []);
        assert.equal(f.requests.length, requests);
    }
    console.log("Safari tab locator identity, activation and expiry fixtures passed");
}
main().catch(error => { console.error(error); process.exitCode = 1; });
