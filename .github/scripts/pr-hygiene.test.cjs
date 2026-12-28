const assert = require('node:assert/strict');
const { test } = require('node:test');
const {
    stripHtmlComments,
    extractSection,
    validatePullBody,
    shouldSkipPull,
    checkPullHygiene,
} = require('./pr-hygiene.cjs');

const VALID_EN_BODY = `
## Summary

Fix a crash when detaching an XPC peer session during daemon shutdown.

## Verification

Ran \`make check\` and \`make harness\` locally (all harnesses passed).

## AI assistance

Claude Code, Claude Opus

## Self Agent Review Report

### Stage 1: Requirement

Fixes a reproducible use-after-free crash during peer disconnect; minimal scope with no new public API.

### Stage 2: Implementation approach

Synchronizes peer teardown under the existing session queue without altering wire framing or daemon entitlements.

### Stage 3: Code & Verification

Reviewed full merge-base diff: checked nil/double-close paths, lock ordering, and added a harness test covering concurrent disconnect.
`;

const VALID_ZH_BODY = `
## Summary

修复进程详情页加载模块列表时的空数组边界崩溃。

## AI 辅助

Claude Code, Claude Opus

## Self Agent Review Report

### Stage 1: 需求合理性

修复在 iOS 27 设备上已复现的模块采样空列表崩溃，无新增多余配置项。

### Stage 2: 实现方向

在 Inspectord 采样层处理零长度缓冲返回，保持 XPC 协议与 target 边界不变。

### Stage 3: 代码实现

已通读完整 diff，核查内存释放与错误分支，运行 make check 与 make harness 全部通过。
`;

test('valid English PR body with all three staged self-review sections passes', () => {
    const res = validatePullBody(VALID_EN_BODY);
    assert.equal(res.ok, true);
    assert.deepEqual(res.errors, []);
});

test('valid Chinese PR body passes', () => {
    const res = validatePullBody(VALID_ZH_BODY);
    assert.equal(res.ok, true);
    assert.deepEqual(res.errors, []);
});

test('compact inline bullet stage format inside Self Agent Review Report passes', () => {
    const body = `
## AI assistance
None

## Self Agent Review Report
- **Stage 1 (Requirement):** Fixes a concrete crash on empty input with minimal diff.
- **Stage 2 (Approach):** Handles empty slices at the existing boundary without changing wire format.
- **Stage 3 (Code):** Audited merge-base diff, verified bounds checks, and ran harness tests cleanly.
`;
    const res = validatePullBody(body);
    assert.equal(res.ok, true);
});

test('rejects missing Self Agent Review Report section', () => {
    const body = `
## Summary
Some fix.

## AI assistance
None
`;
    const res = validatePullBody(body);
    assert.equal(res.ok, false);
    assert.ok(res.errors.some(err => err.includes('Self Agent Review Report')));
});

test('rejects unfilled template where only HTML comments remain', () => {
    const templateLike = `
## AI assistance
<!-- Harness and model -->

## Self Agent Review Report
### Stage 1: Requirement
<!-- Why this change is needed -->
### Stage 2: Implementation approach
<!-- Approach notes -->
### Stage 3: Code & Verification
<!-- Code review notes -->
`;
    const res = validatePullBody(templateLike);
    assert.equal(res.ok, false);
    assert.equal(res.errors.length, 4);
});

test('rejects placeholder-only or overly terse stage entries', () => {
    const body = `
## AI assistance
None

## Self Agent Review Report

### Stage 1: Requirement
TBD

### Stage 2: Implementation approach
LGTM

### Stage 3: Code & Verification
looks good
`;
    const res = validatePullBody(body);
    assert.equal(res.ok, false);
    assert.equal(res.errors.length, 3);
});

test('rejects missing Stage 2 when Stage 1 and Stage 3 are present', () => {
    const body = `
## AI assistance
Claude Code, Claude Opus

## Self Agent Review Report

### Stage 1: Requirement
Fixes an off-by-one bug in SnapshotWireCodec payload framing on empty process lists.

### Stage 3: Code & Verification
Checked all error paths, bounds checks, and ran make harness cleanly.
`;
    const res = validatePullBody(body);
    assert.equal(res.ok, false);
    assert.ok(res.errors.some(err => err.includes('Stage 2')));
});

test('ignores headings inside fenced code blocks when extracting sections', () => {
    const body = `
## Summary
Example:
\`\`\`markdown
## Self Agent Review Report
### Stage 1: Requirement
Fake text inside a code block that must not satisfy the real check.
### Stage 2: Implementation approach
Fake text inside a code block that must not satisfy the real check.
### Stage 3: Code & Verification
Fake text inside a code block that must not satisfy the real check.
\`\`\`

## AI assistance
None
`;
    const res = validatePullBody(body);
    assert.equal(res.ok, false);
    assert.ok(res.errors.some(err => err.includes('Missing `## Self Agent Review Report`')));
});

test('stripHtmlComments removes multiline comments cleanly', () => {
    assert.equal(stripHtmlComments('a<!-- hidden\nblock -->b').trim(), 'ab');
    assert.equal(extractSection('## AI assistance\n<!-- comment -->\nNone\n', /^##\s+AI assistance$/i), 'None');
});

test('shouldSkipPull exempts bots and bot-skip label only', () => {
    assert.ok(shouldSkipPull({ user: { type: 'Bot', login: 'dependabot[bot]' }, labels: [] }));
    assert.ok(shouldSkipPull({ user: { type: 'User', login: 'dev' }, labels: [{ name: 'bot-skip' }] }));
    assert.equal(shouldSkipPull({ user: { type: 'User', login: 'dev' }, labels: [] }), null);
});

test('checkPullHygiene fails core when PR body lacks Self Agent Review Report and succeeds when valid', async () => {
    const makeCore = () => {
        const errors = [];
        let failed = null;
        return {
            errors,
            get failed() { return failed; },
            info() {},
            error(msg) { errors.push(msg); },
            setFailed(msg) { failed = msg; },
        };
    };

    const failCore = makeCore();
    const failRes = await checkPullHygiene({
        github: {
            rest: {
                pulls: {
                    async get() {
                        return { data: { number: 42, body: 'No template used', user: { login: 'alice' }, labels: [] } };
                    },
                },
            },
        },
        context: { repo: { owner: 'owngoal-dev', repo: 'Inspector' }, payload: { pull_request: { number: 42 } } },
        core: failCore,
    });
    assert.equal(failRes.ok, false);
    assert.ok(failCore.failed);
    assert.ok(failCore.errors.length >= 2);

    const passCore = makeCore();
    const passRes = await checkPullHygiene({
        github: {
            rest: {
                pulls: {
                    async get() {
                        return { data: { number: 43, body: VALID_EN_BODY, user: { login: 'alice' }, labels: [] } };
                    },
                },
            },
        },
        context: { repo: { owner: 'owngoal-dev', repo: 'Inspector' }, payload: { pull_request: { number: 43 } } },
        core: passCore,
    });
    assert.equal(passRes.ok, true);
    assert.equal(passCore.failed, null);
});
