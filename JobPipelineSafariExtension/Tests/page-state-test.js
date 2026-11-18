const assert = require("node:assert/strict");
require("../Resources/page-state.js");
const classify = globalThis.JobPipelinePageState.classify;
assert.equal(classify({ url: "https://www.zhipin.com/job/1", title: "岗位", text: "职位详情", hasJobContainer: true }).state, "job_ready");
assert.equal(classify({ url: "https://www.zhipin.com/security/check", title: "安全验证", text: "当前 IP 地址可能存在异常访问行为\n为了您的账户安全，请完成以下验证", hasJobContainer: false }).state, "security_verification_required");
assert.equal(classify({ url: "https://m.zhipin.com/web/passport/zp/verify.html?sid=private", title: "安全验证 - BOSS直聘", text: "", hasJobContainer: false }).state, "security_verification_required");
assert.equal(classify({ url: "https://m.zhipin.com/web/passport/zp/verify.html", title: "BOSS直聘", text: "当前 IP 地址可能存在异常访问行为\n点击按钮进行验证", hasJobContainer: false }).state, "security_verification_required");
assert.equal(classify({ url: "https://www.zhipin.com/job/1", title: "BOSS直聘", text: "正在加载", hasJobContainer: false }).state, "job_not_ready");
console.log("page-state samples passed");
