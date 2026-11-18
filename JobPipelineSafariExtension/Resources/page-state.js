(() => {
    function normalized(value) { return String(value || "").replace(/\s+/g, " ").trim(); }
    function classify({ url, title, text, hasJobContainer }) {
        if (hasJobContainer) return { state: "job_ready" };
        const source = `${normalized(title)} ${normalized(text)}`;
        const phrases = ["安全验证", "当前 IP 地址可能存在异常访问行为", "为了您的账户安全", "点击按钮进行验证"];
        const matchedPhrases = phrases.filter((phrase) => source.includes(phrase));
        let securityURL = false;
        try {
            const pageURL = new URL(url || "https://invalid.example");
            const host = pageURL.hostname.toLowerCase();
            const isBossHost = host === "zhipin.com" || host.endsWith(".zhipin.com");
            securityURL = isBossHost && (
                (host === "m.zhipin.com" && pageURL.pathname === "/web/passport/zp/verify.html") ||
                /\/(?:security|verify|captcha|challenge)(?:[/.]|$)/i.test(pageURL.pathname)
            );
        } catch (_) {}
        if (securityURL || matchedPhrases.length >= 2) {
            return { state: "security_verification_required", evidence: { securityURL, matchedPhrases } };
        }
        return { state: "job_not_ready" };
    }
    globalThis.JobPipelinePageState = { classify };
})();
