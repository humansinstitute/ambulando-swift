import { readFileSync } from 'node:fs'
import assert from 'node:assert/strict'
import vm from 'node:vm'

const source = readFileSync(new URL('../../Ambulando/Views/QuickDataPort.swift', import.meta.url), 'utf8')
const js = source.split('#"""')[1].split('"""#')[0]
const calls = []
const window = { webkit: { messageHandlers: { ambQuickData: {
  async postMessage(body) {
    const request = JSON.parse(body)
    calls.push(request)
    if (request.op === 'delete') throw Error('denied')
    if (request.op === 'update') return JSON.stringify({seq:request.seq, error:'Conflict'})
    return JSON.stringify({seq:request.seq, result:{id:'one', version:4, data:request.data ?? 'old'}})
  }
}}}}
vm.runInNewContext(js, { window, setTimeout, clearTimeout })
const data = window.ambulando.data
assert.equal(await data.set('title', 'new'), 'new')
assert.deepEqual(calls[1], {op:'set', key:'title', data:'new', version:4, seq:2})
const responses = data.collection('responses')
const row = await responses.add({choice:'B'})
await assert.rejects(responses.update(row.id, {choice:'A'}), /Conflict/)
assert.equal(calls[3].version, 4)
await assert.rejects(responses.delete(row.id), /Quick Data unavailable/)
