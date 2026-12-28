import assert from 'node:assert/strict';

// The harness creates a dedicated account. Only operate on that exact row.
export async function testCredit(page, base, role) {
  const row = page.getByRole('row').filter({hasText:'canary_manual_rc'});
  const credit = /^(手动入账|Manual credit)$/i;
  const gift = /^(赠送额度|Gift.*)$/i;
  const revoke = /^(撤回额度|Revoke.*)$/i;
  const endpoint = '/admin/pay/consumption-balance/';
  await page.goto(base+'/pay/user-balance');
  await page.locator('input[inputmode=numeric]').fill('941001');
  const list = page.waitForResponse(r=>r.url().includes(endpoint+'page?') && r.url().includes('userId=941001'));
  await page.locator('button[type=submit]').click();
  assert.equal((await (await list).json()).data.list[0].username,'canary_manual_rc');
  await row.waitFor();
  if (role==='readonly') {
    assert.equal(await row.getByRole('button',{name:credit}).count(),0);
    assert.equal(await row.locator('button').count(),1);
    console.log('readonly: balance and ledger only');
    return;
  }
  const dialog = page.getByRole('dialog');
  const refs = [];
  async function move(label, path, amount, ref, balance, status=200) {
    if(label===credit) await row.getByRole('button',{name:credit}).click();
    else {
      await row.locator('button[aria-label]').last().click();
      await page.getByRole('menuitem',{name:label}).click();
    }
    await dialog.waitFor();
    const submit=dialog.getByRole('button',{name:/确认提交|Confirm/i});
    const input=dialog.locator('input[inputmode=decimal]');
    await input.fill(amount);
    await dialog.locator('input[maxlength="122"]').fill(ref);
    assert.ok(await submit.isDisabled());
    await dialog.locator('input[maxlength="500"]').fill('fixture invoice '+ref);
    await input.fill('0.0000001');
    assert.ok(await submit.isDisabled());
    await input.fill(amount);
    const saved=page.waitForResponse(r=>r.url().endsWith(endpoint+path));
    const refreshed=status===200 ? page.waitForResponse(r=>r.url().includes(endpoint+'page?')) : null;
    await submit.click();
    const response=await saved;
    assert.equal(response.status(),status);
    if(status!==200) {
      await dialog.getByRole('button',{name:/取消|Cancel/i}).click();
      return;
    }
    const account=(await (await refreshed).json()).data.list.find(u=>u.userId==='941001');
    assert.equal(account.balance,balance);
    assert.equal(account.reservedBalance,'0');
    if(!refs.includes(ref)) refs.push(ref);
    await dialog.waitFor({state:'detached'});
  }
  await move(credit,'manual-credit','1.100001','rc-credit','1100001');
  await move(credit,'manual-credit','1.100001','rc-credit','1100001');
  await move(credit,'manual-credit','1.100002','rc-credit','1100001',409);
  await move(gift,'gift','0.05','rc-gift','1150001');
  await move(revoke,'revoke','0.149999','rc-revoke','1000002');
  await row.getByRole('button',{name:/查看流水|Transactions/i}).click();
  await dialog.getByText('admin:rc-credit',{exact:true}).waitFor();
  for (const ref of refs) {
    const entry=dialog.getByRole('row').filter({hasText:'admin:'+ref});
    assert.equal(await entry.count(),1);
    assert.ok((await entry.innerText()).includes('fixture invoice '+ref));
  }
  console.log('finance: manual credit, retry, conflict, gift, revoke, 3 ledger rows; balance 1000002');
}
