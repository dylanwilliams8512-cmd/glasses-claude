import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { createRelay, claudeArgs, buildPrompt, runClaude, PROMPTS } from '../relay.mjs';

const here = path.dirname(fileURLToPath(import.meta.url));
const TOKEN = 'test-token-aaaaaaaaaaaaaaaaaaaaaaaa';
const PNG = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=';

async function withServer(opts, fn) {
  const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'relaytest-'));
  const server = createRelay({ token: TOKEN, tmpRoot, ...opts });
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  const base = `http://127.0.0.1:${server.address().port}`;
  try {
    await fn(base, tmpRoot);
  } finally {
    await new Promise((r) => server.close(r));
    fs.rmSync(tmpRoot, { recursive: true, force: true });
  }
}

const ask = (base, body, token = TOKEN) =>
  fetch(`${base}/ask`, {
    method: 'POST',
    headers: { 'content-type': 'application/json', ...(token ? { authorization: `Bearer ${token}` } : {}) },
    body: typeof body === 'string' ? body : JSON.stringify(body),
  });

test('flags lock Claude Code down to the Read tool with no settings, MCP, or saved session', () => {
  const args = claudeArgs({ systemPrompt: 'SP' });
  assert.deepEqual(args.slice(0, 2), ['-p', '--output-format']);
  assert.equal(args[args.indexOf('--tools') + 1], 'Read');
  assert.equal(args[args.indexOf('--setting-sources') + 1], '');
  assert.ok(args.includes('--strict-mcp-config'));
  assert.ok(args.includes('--no-session-persistence'));
  assert.equal(args[args.indexOf('--system-prompt') + 1], 'SP');
  assert.ok(!args.includes('--model'));
  assert.ok(!args.some((a) => /bypass|dangerously/i.test(a)));
  assert.deepEqual(claudeArgs({ systemPrompt: 'SP', model: 'sonnet' }).slice(-2), ['--model', 'sonnet']);
});

test('prompt points Claude at the photo file only when there is one', () => {
  assert.match(buildPrompt('What is it?', 'photo.jpg'), /file photo\.jpg in the current folder[\s\S]*Question: What is it\?$/);
  assert.equal(buildPrompt('Hi', null), 'Question: Hi');
});

test('refuses to start with a short token', () => {
  assert.throws(() => createRelay({ token: 'short' }), /at least 24/);
});

test('health is open, everything else needs the token', async () => {
  await withServer({ runner: async () => ({ text: 'x' }) }, async (base) => {
    assert.equal((await fetch(`${base}/health`)).status, 200);
    assert.equal((await ask(base, { question: 'q' }, null)).status, 401);
    assert.equal((await ask(base, { question: 'q' }, 'wrong-token-aaaaaaaaaaaaaaaaaaaa')).status, 401);
    assert.equal((await fetch(`${base}/nope`)).status, 404);
  });
});

test('rejects bad input', async () => {
  await withServer({ runner: async () => ({ text: 'x' }) }, async (base) => {
    assert.equal((await ask(base, '{not json')).status, 400);
    assert.equal((await ask(base, { question: '   ' })).status, 400);
    assert.equal((await ask(base, { question: 'x'.repeat(2001) })).status, 400);
    assert.equal((await ask(base, { question: 'q', image: { mediaType: 'text/html', data: PNG } })).status, 400);
    assert.equal((await ask(base, { question: 'q', image: { mediaType: 'image/png', data: '' } })).status, 400);
    assert.equal((await ask(base, { question: 'q', image: { mediaType: 'image/png', data: 'A'.repeat(11 * 1024 * 1024) } })).status, 413);
  });
});

test('full ask: saves the photo, calls Claude in that folder, returns the answer, cleans up', async () => {
  const calls = [];
  const runner = async (opts) => {
    const files = fs.readdirSync(opts.cwd);
    const bytes = fs.readFileSync(path.join(opts.cwd, 'photo.png'));
    calls.push({ ...opts, files, bytes });
    return { text: 'A white square.' };
  };
  await withServer({ runner, model: 'sonnet' }, async (base, tmpRoot) => {
    const res = await ask(base, { question: ' What color? ', mode: 'silent', image: { mediaType: 'image/png', data: PNG } });
    assert.equal(res.status, 200);
    const body = await res.json();
    assert.equal(body.text, 'A white square.');
    assert.equal(typeof body.ms, 'number');

    assert.equal(calls.length, 1);
    assert.deepEqual(calls[0].files, ['photo.png']);
    assert.deepEqual(calls[0].bytes, Buffer.from(PNG, 'base64'));
    assert.match(calls[0].prompt, /photo\.png[\s\S]*Question: What color\?$/);
    assert.equal(calls[0].args[calls[0].args.indexOf('--system-prompt') + 1], PROMPTS.silent);
    assert.deepEqual(calls[0].args.slice(-2), ['--model', 'sonnet']);
    assert.deepEqual(fs.readdirSync(tmpRoot), [], 'temp folder removed');
  });
});

test('voice mode is the default and no image is fine', async () => {
  let seen;
  await withServer({ runner: async (o) => ((seen = o), { text: 'ok' }) }, async (base) => {
    assert.equal((await ask(base, { question: 'Hello' })).status, 200);
    assert.equal(seen.args[seen.args.indexOf('--system-prompt') + 1], PROMPTS.voice);
    assert.equal(seen.prompt, 'Question: Hello');
  });
});

test('one question at a time: a second request while busy gets 429', async () => {
  let release;
  const gate = new Promise((r) => (release = r));
  await withServer({ runner: async () => (await gate, { text: 'done' }) }, async (base) => {
    const first = ask(base, { question: 'one' });
    await new Promise((r) => setTimeout(r, 100));
    const second = await ask(base, { question: 'two' });
    assert.equal(second.status, 429);
    release();
    assert.equal((await first).status, 200);
    assert.equal((await ask(base, { question: 'three' })).status, 200, 'free again afterwards');
  });
});

test('Claude failures come back as 502 with a message', async () => {
  const runner = async () => {
    const err = new Error('Not logged in');
    err.status = 502;
    err.code = 'claude_failed';
    throw err;
  };
  await withServer({ runner }, async (base) => {
    const res = await ask(base, { question: 'q' });
    assert.equal(res.status, 502);
    assert.deepEqual(await res.json(), { error: 'claude_failed', message: 'Not logged in' });
  });
  await withServer({ runner: async () => { throw new Error('surprise'); } }, async (base) => {
    assert.equal((await ask(base, { question: 'q' })).status, 500);
  });
});

// runClaude against a fake binary (node + fake-claude.mjs), exercising the real spawn path.
const fake = (mode, extra = {}) => {
  process.env.FAKE_CLAUDE_MODE = mode;
  return runClaude({ bin: process.execPath, args: [path.join(here, 'fake-claude.mjs'), 'a', 'b'], prompt: 'hello there', cwd: here, ...extra });
};

test('runClaude: sends the prompt on stdin and trims the result', async () => {
  assert.deepEqual(await fake('ok'), { text: 'echo:hello there|args:2' });
});

test('runClaude: is_error result rejects with 502', async () => {
  await assert.rejects(fake('error'), (e) => e.status === 502 && e.code === 'claude_failed' && /Not logged in/.test(e.message));
});

test('runClaude: non-JSON output rejects with 502', async () => {
  await assert.rejects(fake('garbage'), (e) => e.status === 502 && e.code === 'claude_bad_output');
});

test('runClaude: hung process is killed and rejects with 504', async () => {
  await assert.rejects(fake('hang', { timeoutMs: 500 }), (e) => e.status === 504);
});

test('runClaude: missing binary rejects with 502', async () => {
  await assert.rejects(
    runClaude({ bin: path.join(here, 'no-such-claude-binary'), args: [], prompt: 'x', cwd: here }),
    (e) => e.status === 502 && e.code === 'claude_unavailable',
  );
});
