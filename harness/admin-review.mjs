// Only run against the two synthetic requests and users created by settlement-regression.sh.
import { testCredit } from "./admin-credit.mjs";
import { createRequire } from 'node:module';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { Agent, createServer, request } from 'node:http';
import { setTimeout as wait } from 'node:timers/promises';
import { fileURLToPath } from 'node:url';
import assert from 'node:assert/strict';

const shell = new URL('../netonapi-frontend/apps/shell/', import.meta.url);
const { chromium } = createRequire(new URL('../netonapi-client/package.json', import.meta.url))('playwright');
const [gateway, chargeId, releaseId] = process.argv.slice(2);
assert.match(gateway, /^\d+$/);
for (const id of [chargeId, releaseId]) assert.match(id, /^[a-f0-9]{32}$/);
const host = '127.0.0.1';
async function listen(server) {
  server.listen(0, host);
  await once(server, 'listening');
  return server.address().port;
}
const probe = createServer();
const port = Number(process.env.NETONAPI_TEST_ADMIN_PORT) || await listen(probe);
probe.close();
const next = process.env.NETONAPI_TEST_ADMIN_PORT ? null : spawn(process.execPath, [
  createRequire(shell).resolve('next/dist/bin/next'), 'start', '-H', host, '-p', String(port)
], {cwd: fileURLToPath(shell), stdio:'inherit'});
// Same-origin reverse proxy. No browser mocks or synthetic login cookies.
const agent = new Agent({keepAlive:true});
const edge = createServer((req, res) => {
  const upstream = request({hostname: host, port: req.url.startsWith('/admin/') ? Number(gateway) : port,
    agent, method: req.method, path: req.url, headers:req.headers}, r => {
    res.writeHead(r.statusCode, r.headers);
    r.pipe(res);
  });
  upstream.on('error', () => {res.writeHead(502); res.end();});
  res.once('close', () => { if (!res.writableEnded) upstream.destroy(); });
  req.pipe(upstream);
});
let browser;
try {
  const url = 'http://' + host + ':' + (port === Number(gateway) ? port : await listen(edge));
  for (let i=0; i<100; ++i) {
    if ((await fetch(url+'/api/build-version').catch(()=>null))?.ok) break;
    if (i===99) throw Error('admin is not ready');
    await wait(200);
  }
  browser = await chromium.launch();
  for (const role of ['readonly','finance']) {
    const page = await browser.newPage({locale:'zh-CN', viewport:{width:1500,height:950}});
    page.setDefaultTimeout(12000);
    const review = {name:/^(复核|Review)$/};
    const row = id => page.getByRole('row').filter({hasText:id});
    const dialog = page.locator('fieldset');
    const button = action => dialog.getByRole('button', {name:action});
    const finalize = /^(确认扣款|Finalize charge)$/;
    const release = /^(释放预留|Release reservation)$/;
    let writes=0;
    page.on('request', r=>{ if(r.url().endsWith('/settlement/resolve')) writes++; });
    page.on('response', r=>{ if(r.status()>=400) console.log(role, new URL(r.url()).pathname, r.status()); });
    page.on('pageerror', e=>console.log(e.message.slice(0,180)));
    await page.goto(url+'/login');
    await page.fill('#username', 'review_'+role);
    await page.fill('#password','admin123');
    await page.click('button[type=submit]');
    await page.waitForURL(url+'/');
    const media = page.waitForResponse(r=>r.url().endsWith('/settlement/media'));
    await page.goto(url+'/gateway/settlement');
    assert.equal((await media).status(),200);
    await page.getByRole('heading',{name:/^(媒体任务中心|Media tasks)$/}).waitFor();
    if(role==='readonly') assert.equal(await page.getByRole('button',{name:/^(保存计价规则|Save pricing)$/}).count(),0);
    await row(chargeId).waitFor();
    await row(releaseId).waitFor();
    if (role==='readonly') {
      assert.equal(await page.getByRole('button',review).count(),0);
      console.log('readonly: pending orders visible, review unavailable');
    } else {
      for (const [id, action, expected] of [[chargeId,finalize,'FINALIZED'],[releaseId,release,'RELEASED']]) {
        await row(id).getByRole('button',review).click();
        assert.ok(await button(finalize).isDisabled() && await button(release).isDisabled());
        if (id===chargeId) await dialog.getByRole('spinbutton').first().fill('1000');
        await dialog.getByRole('textbox').fill('test invoice '+id);
        page.once('dialog', d=>d.dismiss());
        await button(action).click();
        assert.equal(writes, id===chargeId ? 0 : 1);
        page.once('dialog', d=>d.accept());
        const response = page.waitForResponse(r=>r.url().endsWith('/settlement/resolve'));
        const pending = page.waitForResponse(r=>r.url().endsWith('/settlement/manual-review'));
        await button(action).click();
        const r = await response;
        assert.equal(r.status(),200);
        const saved = (await r.json()).data;
        assert.equal(saved.status,expected);
        assert.equal(saved.settlementId,id);
        await page.getByRole('status').filter({hasText:expected}).waitFor();
        const remaining = (await (await pending).json()).data;
        assert.deepEqual(remaining.map(r=>r.settlementId),id===chargeId ? [releaseId] : []);
        await row(id).waitFor({state:'detached'});
        console.log('finance:',expected,'confirmed and removed from pending list');
      }
      const refresh = page.waitForResponse(r=>r.url().endsWith('/settlement/manual-review'));
      await page.reload();
      assert.deepEqual((await (await refresh).json()).data, []);
      await page.getByRole('button',{name:/^(刷新|Refresh)$/}).first().waitFor();
      assert.equal(writes,2);
      assert.equal(await page.getByRole('button',review).count(),0);
    }
    if (process.env.NETONAPI_TEST_CREDIT === "1") await testCredit(page,url,role);
    await page.close();
  }
} finally {
  await browser?.close();
  edge.close();
  edge.closeAllConnections();
  agent.destroy();
  next?.kill();
}
