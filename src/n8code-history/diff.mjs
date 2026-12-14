/* ------------------------------------------------------------------ */
/* Diff                                                                */
/* ------------------------------------------------------------------ */

function splitLines(text) {
  const lines = text.split("\n")
  if (lines.length > 0 && lines[lines.length - 1] === "") lines.pop()
  return lines
}

function diffCore(oldLines, newLines) {
  const n = oldLines.length
  const m = newLines.length
  if (n === 0) return newLines.map((text) => ({ type: "+", text }))
  if (m === 0) return oldLines.map((text) => ({ type: "-", text }))
  if (n * m > 250_000) {
    return [
      ...oldLines.map((text) => ({ type: "-", text })),
      ...newLines.map((text) => ({ type: "+", text })),
    ]
  }
  const table = Array.from({ length: n + 1 }, () => new Uint32Array(m + 1))
  for (let i = n - 1; i >= 0; i -= 1) {
    for (let j = m - 1; j >= 0; j -= 1) {
      table[i][j] =
        oldLines[i] === newLines[j]
          ? table[i + 1][j + 1] + 1
          : Math.max(table[i + 1][j], table[i][j + 1])
    }
  }
  const ops = []
  let i = 0
  let j = 0
  while (i < n && j < m) {
    if (oldLines[i] === newLines[j]) {
      ops.push({ type: " ", text: oldLines[i] })
      i += 1
      j += 1
    } else if (table[i + 1][j] >= table[i][j + 1]) {
      ops.push({ type: "-", text: oldLines[i] })
      i += 1
    } else {
      ops.push({ type: "+", text: newLines[j] })
      j += 1
    }
  }
  while (i < n) {
    ops.push({ type: "-", text: oldLines[i] })
    i += 1
  }
  while (j < m) {
    ops.push({ type: "+", text: newLines[j] })
    j += 1
  }
  return ops
}

function lineOps(oldText, newText) {
  const oldLines = splitLines(oldText)
  const newLines = splitLines(newText)
  let prefix = 0
  while (
    prefix < oldLines.length &&
    prefix < newLines.length &&
    oldLines[prefix] === newLines[prefix]
  ) {
    prefix += 1
  }
  let suffix = 0
  while (
    suffix < oldLines.length - prefix &&
    suffix < newLines.length - prefix &&
    oldLines[oldLines.length - 1 - suffix] === newLines[newLines.length - 1 - suffix]
  ) {
    suffix += 1
  }
  const ops = []
  for (let index = 0; index < prefix; index += 1) {
    ops.push({ type: " ", text: oldLines[index] })
  }
  const oldMiddle = oldLines.slice(prefix, oldLines.length - suffix)
  const newMiddle = newLines.slice(prefix, newLines.length - suffix)
  ops.push(...diffCore(oldMiddle, newMiddle))
  for (let index = oldLines.length - suffix; index < oldLines.length; index += 1) {
    ops.push({ type: " ", text: oldLines[index] })
  }
  return ops
}

function unifiedDiff(oldText, newText, fromLabel, toLabel, context = 3) {
  const ops = lineOps(oldText, newText)
  const changed = []
  for (let index = 0; index < ops.length; index += 1) {
    if (ops[index].type !== " ") changed.push(index)
  }
  if (changed.length === 0) return ""
  const groups = []
  for (const index of changed) {
    const last = groups[groups.length - 1]
    if (last && index - last.end <= context * 2) last.end = index
    else groups.push({ start: index, end: index })
  }
  const out = [`--- ${fromLabel}`, `+++ ${toLabel}`]
  for (const group of groups) {
    const start = Math.max(0, group.start - context)
    const end = Math.min(ops.length, group.end + context + 1)
    let oldLine = 1
    let newLine = 1
    for (let index = 0; index < start; index += 1) {
      if (ops[index].type !== "+") oldLine += 1
      if (ops[index].type !== "-") newLine += 1
    }
    const slice = ops.slice(start, end)
    const oldCount = slice.filter((op) => op.type !== "+").length
    const newCount = slice.filter((op) => op.type !== "-").length
    out.push(`@@ -${oldLine},${oldCount} +${newLine},${newCount} @@`)
    for (const op of slice) out.push(`${op.type}${op.text}`)
  }
  return `${out.join("\n")}\n`
}

