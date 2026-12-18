import { rows, matches, newestFirst, releases } from './catalog.mjs'

const find = selector => document.querySelector(selector)
const search = find('input')
const support = find('#support')
const kernel = find('#kernel')
const results = find('#results')
const more = find('#more')
const reset = find('#reset')
const labels = { Native: 'Native', Yes: 'Community', No: 'Unsupported' }

async function load(file, columns) {
  const response = await fetch('data/' + file)
  if (!response.ok) throw new Error(file + ' unavailable')
  return rows(await response.text(), columns)
}

function element(tag, text, className) {
  const node = document.createElement(tag)
  node.textContent = text
  if (className) node.className = className
  return node
}

function renderRow([vendor, id, name, status, , chip], versions) {
  const row = element('details', '')
  const summary = element('summary', '')
  summary.append(element('strong', name.replace(/^NVIDIA /, '')),
    element('span', vendor + ':' + id, 'mono'), element('span', chip, 'mono chip'),
    element('span', labels[status], 'status ' + status),
    element('span', versions[0]?.[0] || '', 'version'))
  row.append(summary)
  row.addEventListener('toggle', () => {
    const info = element('div', '', 'info')
    let message = status === 'No' ? 'The GPU database lists this device as unsupported for vGPU.'
      : status === 'Yes' ? 'Community support requires vgpu_unlock and a matching patch. Patch availability is not checked here.'
      : 'The GPU database lists native vGPU support.'
    if (status !== 'No' && !versions.length) message += ' No matching release in the driver catalog.'
    info.append(element('p', chip + ' · ' + message))
    if (versions.length) {
      const table = document.createElement('table')
      const head = table.createTHead().insertRow()
      for (const title of ['Release', 'Host driver', 'Max kernel']) head.append(element('th', title))
      const body = table.createTBody()
      for (const [release, host, max] of versions) {
        body.insertRow().append(element('td', release), element('td', host), element('td', max || 'Unknown'))
      }
      info.append(table)
    }
    row.append(info)
  }, { once: true })
  return row
}

function start(gpus, drivers) {
  drivers.sort((a, b) => newestFirst(a[0], b[0]))
  const series = new Set(drivers.map(row => row[2]).filter(Boolean))
  for (const k of [...series].sort(newestFirst)) kernel.add(new Option('Kernel ' + k, k))

  // Lead with representative models, then keep the catalog in model order.
  const featured = ['1eb8', '2236', '1b38', '1b06', '2684']
  const rank = gpu => featured.includes(gpu[1]) ? featured.indexOf(gpu[1]) : featured.length
  gpus.sort((a, b) => rank(a) - rank(b) || a[2].localeCompare(b[2], 'en', { numeric: true }))

  function update() {
    const filtered = []
    for (const gpu of gpus) {
      if (support.value && support.value !== gpu[3]) continue
      if (!matches(gpu, search.value)) continue
      const versions = releases(gpu, drivers, kernel.value)
      if (!kernel.value || versions.length) filtered.push([gpu, versions])
    }
    reset.hidden = !(search.value || support.value || kernel.value)
    find('#hint').hidden = !kernel.value
    find('output').textContent = filtered.length.toLocaleString('en') + ' of ' + gpus.length.toLocaleString('en')
    results.replaceChildren()
    if (!filtered.length) results.append(element('p', 'No matches. Check the PCI ID or clear the filters.', 'empty'))
    let offset = 0
    function next() {
      const page = filtered.slice(offset, offset + 25)
      for (const [gpu, versions] of page) results.append(renderRow(gpu, versions))
      offset += page.length
      more.hidden = offset >= filtered.length
    }
    next()
    more.onclick = () => {
      const first = offset
      next()
      results.children[first].querySelector('summary').focus()
    }
  }

  find('form').onsubmit = event => event.preventDefault()
  find('form').oninput = update
  function selectExample(value) {
    support.value = kernel.value = ''
    search.value = value
    update()
    search.focus()
  }
  reset.onclick = () => selectExample('')
  for (const button of document.querySelectorAll('.examples button')) {
    button.onclick = () => selectExample(button.textContent)
  }
  update()
}

try {
  start(...await Promise.all([load('gpu_info.psv', 6), load('drivers.tsv', 8)]))
} catch (error) {
  console.error(error)
  find('output').textContent = 'Catalog unavailable'
  results.append(element('p', 'Could not load the databases. Reload the page or use the source links below.', 'empty'))
}
