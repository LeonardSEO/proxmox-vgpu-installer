import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { chromium } from 'playwright-core'

const records = readFileSync('_site/data/gpu_info.psv', 'utf8')
  .split(/\r?\n/).filter(line => line.trim() && !line.startsWith('#'))
const total = records.length.toLocaleString('en')
const browser = await chromium.launch({ channel: 'chrome' })

try {
  const page = await browser.newPage()
  const errors = []
  page.on('pageerror', error => errors.push(error.message))
  page.on('console', message => {
    if (message.type() === 'error') errors.push(message.text())
  })

  await page.goto('http://127.0.0.1:4173/proxmox-vgpu-installer/')
  const count = page.locator('output')
  const rows = page.locator('#results summary')
  await count.filter({ hasText: / of |Catalog unavailable/ }).waitFor()
  assert.deepEqual(errors, [])
  assert.equal(await count.innerText(), total + ' of ' + total)
  assert.ok(await rows.first().isVisible(), 'Expected a visible GPU catalog')

  const search = page.getByRole('searchbox')
  await search.fill('10de:1eb8')
  assert.equal(await count.innerText(), '1 of ' + total)
  assert.match(await rows.innerText(), /Tesla T4/)
  await rows.click()
  const driver = page.locator('details[open] tbody tr').first()
  await driver.waitFor({ state: 'visible' })
  assert.match(await driver.innerText(), /\d+\.\d+\s+\d+\.\d+\.\d+/)

  await page.getByRole('combobox', { name: 'vGPU support' }).selectOption('No')
  assert.equal(await count.innerText(), '0 of ' + total)
  await search.fill('10de:2684')
  assert.match(await rows.innerText(), /RTX 4090/)
  await page.getByRole('button', { name: 'Clear filters' }).click()
  assert.equal(await count.innerText(), total + ' of ' + total)
  assert.deepEqual(errors, [])
  console.log('Chrome passed: ' + total + ' GPUs, PCI search, host drivers, support filter and reset')
} finally {
  await browser.close()
}
