(() => {
    "use strict";

    const requestMessage = "jobPipeline.native.capture";
    const resultMessage = "jobPipeline.native.capture.result";
    const rawDOMRequestMessage = "jobPipeline.native.exportRawDOM";
    const rawDOMResultMessage = "jobPipeline.native.exportRawDOM.result";
    const traceMessage = "jobPipeline.native.capture.trace";
    const scriptInstanceId = globalThis.crypto?.randomUUID?.() || `${Date.now()}-${Math.random().toString(36).slice(2)}`;

    function trace(stage, { requestId = "", startedAt = null, status = "waiting", errorCode = "" } = {}) {
        const timestamp = new Date().toISOString();
        const elapsedMs = typeof startedAt === "number" ? Date.now() - startedAt : null;
        try {
            safari.extension.dispatchMessage(traceMessage, {
                trace: { timestamp, requestId, stage, elapsedMs, status, errorCode, scriptInstanceId },
            });
        } catch (_) {
            // Trace delivery must never affect capture behavior.
        }
    }

    function extractionError(code) {
        return {
            job: { title: null, salary_text: null, location_text: null, experience_text: null, education_text: null, description: null, page_tags: null },
            company: { name: null, short_name: null, size_text: null, industry_text: null, financing_text: null },
            recruiter: { name: null, title: null, company_text: null },
            workplace: { address_text: null },
            metadata: {
                source_url: `${location.origin}${location.pathname}`,
                extracted_at: new Date().toISOString(),
                status: "error",
                schema_version: "1.0",
                missing_fields: [],
                errors: [code],
            },
        };
    }

    function standaloneVisibleDescription() {
        const sections = [...document.querySelectorAll(".job-detail > .job-detail-section")];
        const descriptionSection = sections.find((section) => /(?:职位描述|岗位职责|工作内容)/.test(String(section.querySelector("h1, h2, h3, .job-sec-title")?.innerText || "").trim()));
        const description = descriptionSection?.querySelector(".job-sec-text")
            || document.querySelector(".job-detail > .job-detail-section > .job-sec-text");
        return description ? String(description.innerText || "") : null;
    }

    function captureCurrentDesktopJob(html = document.documentElement.outerHTML) {
        if (!location.hostname.endsWith("zhipin.com")) return extractionError("native_capture_unsupported_page");
        if (!globalThis.JobPipelineDesktopParser?.parseDesktopJob) return extractionError("desktop_parser_unavailable");

        const embeddedDescription = document.querySelector(".job-detail-body p.desc");
        const visibleDescription = embeddedDescription
            ? String(embeddedDescription.innerText || "")
            : document.querySelector(".job-primary")
                ? standaloneVisibleDescription()
                : null;
        return globalThis.JobPipelineDesktopParser.parseDesktopJob(html, {
            baseURL: location.href,
            visibleDescription,
        });
    }

    function rawDOMPayload() {
        // Export exactly the rendered page serialization at click time. This
        // intentionally does not invoke the parser, so parser failures never
        // prevent a user-requested RAW DOM export.
        return { html: document.documentElement.outerHTML };
    }

    trace("script_initialized", { status: "success" });

    safari.self.addEventListener("message", (event) => {
        if (event.name === rawDOMRequestMessage) {
            const startedAt = Date.now();
            const requestId = typeof event.message?.requestId === "string" ? event.message.requestId : null;
            trace("raw_dom_request_received", { requestId, startedAt, status: "success" });
            try {
                const payload = rawDOMPayload();
                safari.extension.dispatchMessage(rawDOMResultMessage, { requestId, payload });
                trace("raw_dom_response_dispatched", { requestId, startedAt, status: "success" });
            } catch (_) {
                // Do not send page data to trace logging. The native side
                // reports a small diagnostic error and leaves retry available.
                safari.extension.dispatchMessage(rawDOMResultMessage, { requestId, payload: null });
                trace("raw_dom_response_dispatched", { requestId, startedAt, status: "failure", errorCode: "raw_dom_capture_failed" });
            }
            return;
        }

        if (event.name !== requestMessage) return;

        const startedAt = Date.now();
        const requestId = typeof event.message?.requestId === "string" ? event.message.requestId : null;
        trace("js_request_received", { requestId, startedAt, status: "success" });
        let result;
        try {
            trace("parse_started", { requestId, startedAt, status: "waiting" });
            result = captureCurrentDesktopJob();
            const errorCode = result?.metadata?.status === "error" ? result.metadata.errors?.[0] || "native_capture_error" : "";
            trace("parse_finished", { requestId, startedAt, status: errorCode ? "failure" : "success", errorCode });
        } catch (_) {
            result = extractionError("native_capture_failed");
            trace("js_exception", { requestId, startedAt, status: "failure", errorCode: "native_capture_failed" });
            trace("parse_finished", { requestId, startedAt, status: "failure", errorCode: "native_capture_failed" });
        }
        trace("js_response_dispatched", {
            requestId,
            startedAt,
            status: result?.metadata?.status === "error" ? "failure" : "success",
            errorCode: result?.metadata?.status === "error" ? result.metadata.errors?.[0] || "native_capture_error" : "",
        });
        safari.extension.dispatchMessage(resultMessage, { requestId, result });
    }, false);

    trace("listener_registered", { status: "success" });
})();
