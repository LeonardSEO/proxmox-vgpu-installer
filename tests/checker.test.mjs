import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { matches, newestFirst, releases, rows } from '../checker/catalog.mjs'

const load = name => rows(name, readFileSync(new URL('../data/' + name, import.meta.url), 'utf8'))
const gpus = load('gpu_info.psv')
const drivers = load('drivers.tsv')

test('load driver rows with a populated or empty SHA256 column', () => {
  const withHash = drivers.find(row => row[8])
  assert.match(withHash[8], /^[a-f0-9]{64}$/i)
  const emptyHash = [...withHash.slice(0, 8), '']
  assert.deepEqual(rows('drivers.tsv', emptyHash.join('|')), [emptyHash])
  assert.throws(() => rows('drivers.tsv', withHash.slice(0, 8).join('|')), /Invalid catalog format/)
})

test('match exact PCI IDs and preserve ambiguous model names', () => {
  for (const gpu of gpus) assert.ok(matches(gpu, '[' + gpu[0] + ':' + gpu[1] + ']'))
  const t4 = gpus.find(gpu => gpu[1] === '1eb8')
  for (const query of ['TESLA T4', '1EB8', 'tu104']) assert.ok(matches(t4, query))
  assert.ok(!matches(t4, '1002:1eb8'))
  assert.ok(gpus.some(gpu => matches(gpu, 'A100') && gpu[2].includes('A100')))
})

test('compare kernel and release components numerically and exclude unknown ceilings', () => {
  const versions = [['16.9', '', '6.8'], ['16.10', '', '6.11'], ['16.4', '', ''], ['17.0', '', '7.0']]
  const gpu = ['', '', '', 'Yes', '16']
  assert.deepEqual(releases(gpu, versions, '6.11'), [versions[1]])
  assert.equal(releases(gpu, versions, '').length, 3)
  assert.deepEqual(['16.9', '16.10'].sort(newestFirst), ['16.10', '16.9'])
  assert.deepEqual(releases(['', '', '', 'No', '16'], versions, ''), [])
})

test('every release shown belongs to a listed branch of a supported device', () => {
  for (const gpu of gpus) {
    for (const [release] of releases(gpu, drivers, '')) {
      assert.notEqual(gpu[3], 'No')
      assert.ok(gpu[4].split(';').includes(release.split('.')[0]))
    }
  }
})
