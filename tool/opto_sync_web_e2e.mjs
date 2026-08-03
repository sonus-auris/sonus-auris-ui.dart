import assert from 'node:assert/strict';
import { createReadStream, existsSync, statSync } from 'node:fs';
import { mkdtemp, readFile, rm } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { extname, join, normalize, resolve, sep } from 'node:path';
import test from 'node:test';
import { pathToFileURL } from 'node:url';

const appRoot = resolve(
  process.env.OPTO_SYNC_APP_WEB_ROOT ?? 'build/web',
);
const sdkRoot = resolve(
  process.env.OPTO_SYNC_TS_ROOT ??
    (() => {
      throw new Error('OPTO_SYNC_TS_ROOT must point to clients/ts');
    })(),
);
const expectedTitles = (process.env.OPTO_SYNC_EXPECTED_TITLES ?? '')
  .split(',')
  .map((title) => title.trim())
  .filter(Boolean);

const { build } = await import(
  pathToFileURL(join(sdkRoot, 'node_modules/esbuild/lib/main.js')).href
);
const { chromium } = await import(
  pathToFileURL(join(sdkRoot, 'node_modules/playwright/index.mjs')).href
);

const mimeTypes = {
  '.css': 'text/css; charset=utf-8',
  '.html': 'text/html; charset=utf-8',
  '.ico': 'image/x-icon',
  '.js': 'text/javascript; charset=utf-8',
  '.json': 'application/json; charset=utf-8',
  '.mjs': 'text/javascript; charset=utf-8',
  '.otf': 'font/otf',
  '.png': 'image/png',
  '.svg': 'image/svg+xml',
  '.ttf': 'font/ttf',
  '.wasm': 'application/wasm',
  '.woff': 'font/woff',
  '.woff2': 'font/woff2',
};

function appFile(pathname) {
  const relative = decodeURIComponent(pathname).replace(/^\/+/, '');
  const candidate = normalize(resolve(appRoot, relative || 'index.html'));
  if (candidate !== appRoot && !candidate.startsWith(`${appRoot}${sep}`)) {
    return undefined;
  }
  return existsSync(candidate) && statSync(candidate).isFile()
    ? candidate
    : join(appRoot, 'index.html');
}

async function waitForFlutter(page) {
  await page.waitForFunction(
    () =>
      Boolean(
        document.querySelector(
          'flutter-view, flt-glass-pane, flt-scene-host',
        ),
      ),
    undefined,
    { timeout: 90_000 },
  );
}

async function registerWorker(page) {
  return page.evaluate(async () => {
    const registration = await navigator.serviceWorker.register(
      '/__opto-sync__/sw.js',
      { scope: '/__opto-sync__/' },
    );
    const worker =
      registration.active ?? registration.waiting ?? registration.installing;
    if (!worker) throw new Error('service worker did not enter a lifecycle');
    if (worker.state !== 'activated') {
      await new Promise((resolveActivation, reject) => {
        const timeout = setTimeout(
          () => reject(new Error('service worker activation timeout')),
          10_000,
        );
        worker.addEventListener('statechange', () => {
          if (worker.state !== 'activated') return;
          clearTimeout(timeout);
          resolveActivation();
        });
      });
    }
    return registration.scope;
  });
}

async function wakeWorker(page) {
  return page.evaluate(async () => {
    const registration = await navigator.serviceWorker.getRegistration(
      '/__opto-sync__/',
    );
    const target =
      registration?.active ??
      registration?.waiting ??
      registration?.installing;
    if (!target) throw new Error('no active opto-sync worker');
    const channel = new MessageChannel();
    return new Promise((resolveWake, reject) => {
      const timeout = setTimeout(
        () => reject(new Error('service worker response timeout')),
        10_000,
      );
      channel.port1.onmessage = (event) => {
        clearTimeout(timeout);
        resolveWake(event.data);
      };
      target.postMessage({ type: 'opto-sync:sync' }, [channel.port2]);
    });
  });
}

async function wakeWorkerTwice(page) {
  return page.evaluate(async () => {
    const registration = await navigator.serviceWorker.getRegistration(
      '/__opto-sync__/',
    );
    const target =
      registration?.active ??
      registration?.waiting ??
      registration?.installing;
    if (!target) throw new Error('no active opto-sync worker');

    const wake = () => {
      const channel = new MessageChannel();
      return new Promise((resolveWake, reject) => {
        const timeout = setTimeout(
          () => reject(new Error('service worker response timeout')),
          10_000,
        );
        channel.port1.onmessage = (event) => {
          clearTimeout(timeout);
          resolveWake(event.data);
        };
        target.postMessage({ type: 'opto-sync:sync' }, [channel.port2]);
      });
    };

    return Promise.all([wake(), wake()]);
  });
}

async function readCycles(page) {
  return page.evaluate(async () => {
    const database = await new Promise((resolveDatabase, reject) => {
      const request = indexedDB.open(
        'opto-sync-core-service-worker-e2e',
        1,
      );
      request.onerror = () => reject(request.error);
      request.onsuccess = () => resolveDatabase(request.result);
    });
    try {
      return await new Promise((resolveCycles, reject) => {
        const transaction = database.transaction('meta', 'readonly');
        const request = transaction.objectStore('meta').get('cycles');
        request.onerror = () => reject(request.error);
        request.onsuccess = () =>
          resolveCycles(Number(request.result?.value ?? 0));
      });
    } finally {
      database.close();
    }
  });
}

async function waitForCycles(page, expected) {
  const deadline = Date.now() + 10_000;
  while (Date.now() < deadline) {
    if ((await readCycles(page)) === expected) return;
    await new Promise((resolvePoll) => setTimeout(resolvePoll, 100));
  }
  assert.equal(await readCycles(page), expected);
}

test(
  'the real Flutter web app and opto-sync worker survive two tabs and Chrome termination',
  { timeout: 180_000 },
  async (t) => {
    assert.ok(
      existsSync(join(appRoot, 'index.html')),
      `real Flutter build missing at ${appRoot}`,
    );

    const output = await mkdtemp(join(tmpdir(), 'opto-sync-real-app-'));
    t.after(() => rm(output, { recursive: true, force: true }));
    const workerFile = join(output, 'sw.js');
    await build({
      entryPoints: [
        join(sdkRoot, 'test-fixtures/core-service-worker-entry.ts'),
      ],
      outfile: workerFile,
      bundle: true,
      format: 'iife',
      platform: 'browser',
      target: 'es2022',
      legalComments: 'none',
    });
    const worker = await readFile(workerFile);

    const server = createServer((request, response) => {
      const url = new URL(request.url ?? '/', 'http://localhost');
      if (url.pathname === '/__opto-sync__/sw.js') {
        response.writeHead(200, {
          'cache-control': 'no-store',
          'content-type': 'text/javascript; charset=utf-8',
          'service-worker-allowed': '/__opto-sync__/',
        });
        response.end(worker);
        return;
      }
      const file = appFile(url.pathname);
      if (!file) {
        response.writeHead(403);
        response.end('forbidden');
        return;
      }
      response.setHeader('cache-control', 'no-store');
      response.setHeader(
        'content-type',
        mimeTypes[extname(file)] ?? 'application/octet-stream',
      );
      createReadStream(file)
        .on('error', () => {
          if (!response.headersSent) response.writeHead(500);
          response.end('read error');
        })
        .pipe(response);
    });
    await new Promise((resolveListen) =>
      server.listen(0, '127.0.0.1', resolveListen),
    );
    t.after(() => new Promise((resolveClose) => server.close(resolveClose)));
    const address = server.address();
    assert.ok(address && typeof address === 'object');
    const origin = `http://127.0.0.1:${address.port}`;

    const executablePath = process.env.OPTO_SYNC_CHROMIUM_PATH?.trim();
    let browser;
    try {
      browser = await chromium.launch({
        headless: true,
        args: ['--no-sandbox', '--disable-dev-shm-usage'],
        ...(executablePath ? { executablePath } : {}),
      });
    } catch (error) {
      if (process.env.OPTO_SYNC_REQUIRE_BROWSER === '1') throw error;
      t.skip('headless Chromium could not be launched');
      return;
    }
    t.after(() => browser.close());

    const context = await browser.newContext();
    t.after(() => context.close());
    const first = await context.newPage();
    const second = await context.newPage();
    await first.setViewportSize({ width: 1440, height: 1000 });
    await second.setViewportSize({ width: 390, height: 844 });

    const fatalConsole = [];
    const pageErrors = [];
    const watch = (page) => {
      page.on('console', (message) => {
        const value = message.text();
        if (
          message.type() === 'error' &&
          /(Uncaught|CanvasKit.*failed|Failed to load.*(?:main\.dart\.js|flutter_bootstrap))/i.test(
            value,
          )
        ) {
          fatalConsole.push(value);
        }
      });
      page.on('pageerror', (error) => pageErrors.push(String(error)));
    };
    watch(first);
    watch(second);

    await Promise.all([
      first.goto(origin, { waitUntil: 'domcontentloaded', timeout: 90_000 }),
      second.goto(origin, { waitUntil: 'domcontentloaded', timeout: 90_000 }),
    ]);
    await Promise.all([waitForFlutter(first), waitForFlutter(second)]);
    const titles = await Promise.all([first.title(), second.title()]);
    assert.ok(titles.every((title) => title.trim().length > 0));
    if (expectedTitles.length > 0) {
      assert.ok(
        titles.every((title) => expectedTitles.includes(title)),
        `unexpected document titles: ${titles.join(', ')}`,
      );
    }

    assert.equal(
      await registerWorker(first),
      `${origin}/__opto-sync__/`,
    );
    assert.equal(
      await registerWorker(second),
      `${origin}/__opto-sync__/`,
    );
    const [fromFirst, concurrentFromFirst] = await wakeWorkerTwice(first);
    assert.equal(fromFirst.ok, true);
    assert.equal(concurrentFromFirst.ok, true);
    assert.equal(fromFirst.result.pushedMutations, 1);
    assert.equal(concurrentFromFirst.result.pushedMutations, 1);
    assert.equal(
      concurrentFromFirst.result.workerInstance,
      fromFirst.result.workerInstance,
    );
    assert.equal(await readCycles(first), 1);

    const fromSecond = await wakeWorker(second);
    assert.equal(fromSecond.ok, true);
    assert.equal(fromSecond.result.pushedMutations, 2);
    assert.equal(await readCycles(second), 2);

    const cdp = await context.newCDPSession(first);
    const registrationIdPromise = new Promise((resolveId, reject) => {
      const timeout = setTimeout(
        () => reject(new Error('service-worker registration id timeout')),
        10_000,
      );
      const onRegistrations = ({ registrations }) => {
        const registration = registrations.find(
          (candidate) =>
            candidate.scopeURL === `${origin}/__opto-sync__/` &&
            !candidate.isDeleted,
        );
        if (!registration) return;
        clearTimeout(timeout);
        cdp.off('ServiceWorker.workerRegistrationUpdated', onRegistrations);
        resolveId(registration.registrationId);
      };
      cdp.on('ServiceWorker.workerRegistrationUpdated', onRegistrations);
    });
    await cdp.send('ServiceWorker.enable');
    const registrationId = await registrationIdPromise;
    await cdp.send('ServiceWorker.dispatchSyncEvent', {
      origin,
      registrationId,
      tag: 'opto-sync:background',
      lastChance: false,
    });
    await waitForCycles(second, 3);

    const stoppedPromise = new Promise((resolveStopped, reject) => {
      const timeout = setTimeout(
        () => reject(new Error('service worker did not stop')),
        10_000,
      );
      const onVersions = ({ versions }) => {
        if (
          !versions.some(
            (version) =>
              version.registrationId === registrationId &&
              version.runningStatus === 'stopped',
          )
        ) {
          return;
        }
        clearTimeout(timeout);
        cdp.off('ServiceWorker.workerVersionUpdated', onVersions);
        resolveStopped();
      };
      cdp.on('ServiceWorker.workerVersionUpdated', onVersions);
    });
    await cdp.send('ServiceWorker.stopAllWorkers');
    await stoppedPromise;

    const afterRestart = await wakeWorker(second);
    assert.equal(afterRestart.ok, true);
    assert.equal(afterRestart.result.pushedMutations, 4);
    assert.notEqual(
      afterRestart.result.workerInstance,
      fromFirst.result.workerInstance,
    );
    assert.equal(await readCycles(first), 4);
    assert.deepEqual(pageErrors, []);
    assert.deepEqual(fatalConsole, []);
    await cdp.detach();

    await second.close();
    await first.evaluate(async () => {
      const registration = await navigator.serviceWorker.getRegistration(
        '/__opto-sync__/',
      );
      await registration?.unregister();
      await new Promise((resolveDelete, reject) => {
        const request = indexedDB.deleteDatabase(
          'opto-sync-core-service-worker-e2e',
        );
        request.onerror = () => reject(request.error);
        request.onblocked = () =>
          reject(new Error('test database deletion blocked'));
        request.onsuccess = () => resolveDelete();
      });
    });
  },
);
