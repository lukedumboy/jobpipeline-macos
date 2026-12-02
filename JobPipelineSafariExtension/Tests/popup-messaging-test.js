const assert = require("node:assert/strict");
const { PageMessageError, requestPageData, readCurrentPageDOM, domChecksum } = require("../Resources/popup-messaging.js");

function browserWith({ response, sendError, queryError, executeResult, executeError, withoutExecuteScript = false } = {}) {
    return {
        tabs: {
            async query() {
                if (queryError) throw queryError;
                return [{ id: 42, url: "https://www.zhipin.com/web/geek/jobs?private=value" }];
            },
            sendMessage() {
                if (sendError) throw sendError;
                return Promise.resolve(response);
            },
            ...(withoutExecuteScript ? {} : {
                executeScript() {
                    if (executeError) throw executeError;
                    return Promise.resolve(executeResult);
                },
            }),
        },
    };
}

async function rejectsWithCode(promise, code) {
    await assert.rejects(promise, (error) => error instanceof PageMessageError && error.code === code);
}

(async () => {
    const log = [];
    const record = (event, details) => log.push({ event, ...details });
    const data = await requestPageData({ browserAPI: browserWith({ response: { ok: true, data: { alive: true } } }), type: "jobPipeline.debugPing", requestId: "test_success", record });
    assert.deepEqual(data, { alive: true });
    assert.equal(log.at(-1).event, "response_received");
    assert.equal(log.at(-1).pathname, "/web/geek/jobs");
    assert.equal(JSON.stringify(log).includes("private=value"), false);

    await rejectsWithCode(requestPageData({ browserAPI: browserWith({ response: undefined }), type: "jobPipeline.readJob", requestId: "test_undefined" }), "response_undefined");
    await rejectsWithCode(requestPageData({ browserAPI: browserWith({ response: { ok: true } }), type: "jobPipeline.readJob", requestId: "test_missing_data" }), "response_missing_data");
    await rejectsWithCode(requestPageData({ browserAPI: browserWith({ response: { ok: false, error: "expected failure" } }), type: "jobPipeline.readJob", requestId: "test_error" }), "response_error");
    await rejectsWithCode(requestPageData({ browserAPI: browserWith({ sendError: new Error("synchronous send failure") }), type: "jobPipeline.readJob", requestId: "test_sync_exception" }), "message_rejected");
    await rejectsWithCode(requestPageData({ browserAPI: browserWith({ queryError: new Error("async tab lookup failure") }), type: "jobPipeline.readJob", requestId: "test_async_exception" }), "active_tab_unavailable");

    const direct = await readCurrentPageDOM({
        browserAPI: browserWith({ executeResult: [{ title: "Synthetic page", domCharacterLength: 1234, domChecksum: "1234abcd", hasJobDetailBody: true, html: null }] }),
        requestId: "test_direct_probe",
    });
    assert.equal(direct.domCharacterLength, 1234);
    assert.equal(direct.html, null);
    assert.equal(domChecksum("JobPipeline"), "5efecf3a");
    await rejectsWithCode(readCurrentPageDOM({ browserAPI: browserWith({ withoutExecuteScript: true }), requestId: "test_direct_api_missing" }), "execute_script_unavailable");
    await rejectsWithCode(readCurrentPageDOM({ browserAPI: browserWith({ executeError: new Error("injection rejected") }), requestId: "test_direct_exception" }), "execute_script_failed");
    await rejectsWithCode(readCurrentPageDOM({ browserAPI: browserWith({ executeResult: [] }), requestId: "test_direct_empty" }), "execute_script_invalid_result");

    console.log("popup messaging samples passed");
})();
