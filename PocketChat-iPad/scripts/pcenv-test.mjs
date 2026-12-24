import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { argon2Sync, createDecipheriv } from 'node:crypto'

const read = name => readFileSync(new URL(name, import.meta.url), 'utf8')
const tests = read('../Tests/PocketBrowserCoreTests/EnvironmentArchiveTests.swift')
const [, text] = tests.match(/let kotlinFixture = "(PCENV\.v2\.[A-Za-z0-9_.-]+)"/)
const expected = read('./fixtures/environment-v2.json').trim()

function open(envelope, password) {
  const [format, version, salt, nonce, encrypted, ...rest] = envelope.split('.')
  assert.equal(format + '.' + version, 'PCENV.v2')
  assert.equal(rest.length, 0)
  const [s, iv, data] = [salt, nonce, encrypted].map(value => Buffer.from(value, 'base64url'))
  assert.equal(s.length, 16)
  assert.equal(iv.length, 12)
  const key = argon2Sync('argon2id', {
    message: Buffer.from(password), nonce: s, parallelism: 1,
    tagLength: 32, memory: 19456, passes: 2
  })
  const cipher = createDecipheriv('aes-256-gcm', key, iv)
  cipher.setAAD(Buffer.from('PCENV.v2'))
  cipher.setAuthTag(data.subarray(-16))
  return Buffer.concat([cipher.update(data.subarray(0, -16)), cipher.final()]).toString('utf8')
}

assert.equal(open(text, 'demo-短语'), expected)
assert.throws(() => open(text, 'demo-短语 '))
assert.throws(() => open(text.slice(0, 49) + (text[49] === 'A' ? 'B' : 'A') + text.slice(50), 'demo-短语'))
assert.equal(JSON.parse(expected).schema, 'pocketchat.environment.v2')
console.log('PASS PCENV.v2 Kotlin/JNA fixture with independent Node Argon2id + AES-GCM, wrong passphrase and tamper rejection.')
