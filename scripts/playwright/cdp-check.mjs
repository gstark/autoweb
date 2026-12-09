import { chromium } from 'playwright-core';

const STEP_TIMEOUT_MS = 10_000;

function withTimeout(promise, ms, label) {
  let timer;
  const timeout = new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error(`${label} timed out after ${ms} ms`)), ms);
  });
  return Promise.race([promise, timeout]).finally(() => clearTimeout(timer));
}

function waitForResume(ms) {
  return new Promise((resolve) => {
    let settled = false;
    const finish = () => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      process.stdin.off('data', onData);
      process.stdin.off('end', finish);
      process.stdin.pause();
      resolve();
    };
    const onData = () => finish();
    const timer = setTimeout(finish, ms);
    process.stdin.on('data', onData);
    process.stdin.on('end', finish);
    process.stdin.resume();
    process.stderr.write('PAUSED\n');
  });
}

async function main() {
  const output = { ok: true, steps: {} };
  let config;
  try {
    config = JSON.parse(process.argv[2] ?? '');
  } catch (err) {
    output.ok = false;
    output.error = `invalid JSON argument: ${err?.message ?? String(err)}`;
    process.stdout.write(`${JSON.stringify(output)}\n`);
    return;
  }

  const { endpoint, pageUrl, steps = [], pauseAfter } = config;
  let browser = null;
  let page = null;
  let disconnected = false;

  for (const step of steps) {
    try {
      if (step === 'connect') {
        browser = await withTimeout(
          chromium.connectOverCDP(endpoint, { timeout: STEP_TIMEOUT_MS }),
          STEP_TIMEOUT_MS,
          'connect',
        );
        const contexts = browser.contexts();
        output.steps.connect = {
          ok: true,
          version: browser.version(),
          contextCount: contexts.length,
          contexts: contexts.map((ctx) => ctx.pages().map((p) => p.url())),
        };
      } else if (step === 'find-page') {
        if (!browser) throw new Error('not connected');
        const contexts = browser.contexts();
        let foundContext = -1;
        for (let i = 0; i < contexts.length; i++) {
          const match = contexts[i].pages().find((p) => p.url() === pageUrl);
          if (match) {
            page = match;
            foundContext = i;
            break;
          }
        }
        if (!page) {
          const allUrls = contexts.flatMap((ctx) => ctx.pages().map((p) => p.url()));
          throw new Error(`page ${pageUrl} not found; seen: ${JSON.stringify(allUrls)}`);
        }
        output.steps['find-page'] = { ok: true, url: page.url(), contextIndex: foundContext };
      } else if (step === 'title') {
        if (!page) throw new Error('no page selected');
        const title = await withTimeout(page.title(), STEP_TIMEOUT_MS, 'title');
        output.steps.title = { ok: true, title };
      } else if (step === 'click') {
        if (!page) throw new Error('no page selected');
        await page.click('#button', { timeout: STEP_TIMEOUT_MS });
        const result = await withTimeout(
          page.evaluate(() => ({
            text: document.getElementById('button')?.textContent ?? null,
            isTrusted: (window.events || []).some(
              (e) => e.type === 'click' && e.target === 'button' && e.isTrusted === true,
            ),
          })),
          STEP_TIMEOUT_MS,
          'click-verify',
        );
        output.steps.click = { ok: true, text: result.text, isTrusted: result.isTrusted };
      } else if (step === 'fill') {
        if (!page) throw new Error('no page selected');
        await page.fill('#text', 'from playwright', { timeout: STEP_TIMEOUT_MS });
        const value = await page.inputValue('#text', { timeout: STEP_TIMEOUT_MS });
        output.steps.fill = { ok: true, value };
      } else if (step === 'evaluate') {
        if (!page) throw new Error('no page selected');
        const href = await withTimeout(page.evaluate(() => location.href), STEP_TIMEOUT_MS, 'evaluate');
        output.steps.evaluate = { ok: true, href };
      } else if (step === 'bring-to-front') {
        if (!page) throw new Error('no page selected');
        await withTimeout(page.bringToFront(), STEP_TIMEOUT_MS, 'bring-to-front');
        output.steps['bring-to-front'] = { ok: true, threw: false };
      } else if (step === 'disconnect') {
        if (!browser) throw new Error('not connected');
        disconnected = true;
        await withTimeout(browser.close(), STEP_TIMEOUT_MS, 'disconnect');
        output.steps.disconnect = { ok: true, threw: false };
      } else {
        throw new Error(`unknown step: ${step}`);
      }
    } catch (err) {
      output.ok = false;
      const entry = { ok: false, error: err?.message ?? String(err) };
      if (step === 'bring-to-front' || step === 'disconnect') {
        entry.threw = true;
      }
      output.steps[step] = entry;
    }

    if (pauseAfter && step === pauseAfter && browser && !disconnected) {
      await waitForResume(STEP_TIMEOUT_MS);
    }
  }

  if (browser && !disconnected) {
    try {
      await withTimeout(browser.close(), STEP_TIMEOUT_MS, 'cleanup-disconnect');
    } catch {
      // Best-effort cleanup when disconnect was not in steps.
    }
  }

  process.stdout.write(`${JSON.stringify(output)}\n`);
}

await main();
