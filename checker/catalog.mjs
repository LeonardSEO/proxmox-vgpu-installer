const columns = { 'gpu_info.psv': 6, 'drivers.tsv': 9 }

export function rows(file, text) {
  const records = text.split(/\r?\n/).filter(line => line.trim() && !line.startsWith('#'))
    .map(line => line.split('|'))
  if (!records.length || records.some(row => row.length !== columns[file])) {
    throw new Error(`Invalid catalog format: ${file}`)
  }
  return records
}

export function newestFirst(a, b) {
  return b.localeCompare(a, 'en', { numeric: true })
}

export function releases(gpu, drivers, kernel) {
  if (gpu[3] === 'No') return []
  const branches = gpu[4].split(';')
  return drivers.filter(([release, , max]) =>
    branches.includes(release.split('.')[0]) && (!kernel || (max && newestFirst(max, kernel) <= 0)))
}

export function matches([vendor, id, model, , , chip], query) {
  const term = query.toLowerCase().trim().replace(/^\[|\]$/g, '')
  if (term.includes(':')) return term === vendor + ':' + id
  const compact = term.replace(/\s/g, '')
  return id.includes(compact) || chip.toLowerCase().includes(compact)
    || model.toLowerCase().replace(/\s/g, '').includes(compact)
}
