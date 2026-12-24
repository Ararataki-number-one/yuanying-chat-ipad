// Validate the embedded JavaScript, then check the public XCTest fixtures independently.
// The native WebKit/Keychain adapters and Swift OTP algorithm still require the Mac tests.
import vm from 'node:vm'
import { readFileSync } from 'node:fs'
import { createHmac } from 'node:crypto'
import assert from 'node:assert/strict'
const read=path=>readFileSync(new URL('../'+path,import.meta.url),'utf8')
const js=read('PocketChatIPad/Core/Vault.swift').match(/let script = """\s*([\s\S]*?)\s*"""/)[1]
const program=new vm.Script('(function(){\n'+js+'\n})()')
const expected='https://accounts.example.org'
function check(scenario,allowed){
  const origin=scenario==='wrong-origin'?'https://example.org':expected
  const form={getAttribute(){return scenario==='cross-action'?'https://example.net/login':'/login'}}
  class Input {
    constructor(type){Object.assign(this,{type,form,isConnected:true,autocomplete:''})}
    getClientRects(){return [1]}
    set value(v){this.saved=v}
    dispatchEvent(){}
  }
  const fields=[new Input('email'),new Input('password')]
  if(scenario==='multiple')fields.push(new Input('password'))
  const context={
    HTMLInputElement:Input,URL,Event,window:{origin},location:{origin,href:origin+'/'},
    getComputedStyle(){return {visibility:'visible',opacity:'1'}},
    document:{baseURI:origin,querySelectorAll(){return fields}},
    isSecureContext:scenario!=='insecure',expected,account:'fixture',secret:'fixture value'
  }
  assert.equal(program.runInNewContext(context,{timeout:1000}),allowed)
  assert.equal(fields[1].saved,allowed?context.secret:undefined)
  assert.equal(fields[0].saved,allowed?context.account:undefined)
}
check('match',true)
for(const negative of ['wrong-origin','cross-action','multiple','insecure'])check(negative,false)
const base32='ABCDEFGHIJKLMNOPQRSTUVWXYZ234567'
const vectors=read('Tests/PocketBrowserCoreTests/OTPTests.swift').matchAll(/\(\.(sha\d+), "([A-Z2-7]+)", "(\d+)", "(\d+)"\)/g)
let count=0
for (const [,algorithm,seed,first,last] of vectors) {
  const bits=[...seed].map(v=>base32.indexOf(v).toString(2).padStart(5,'0')).join('')
  const key=Buffer.from(bits.match(/.{8}/g).map(v=>parseInt(v,2)))
  for(const [time,wanted] of [[59,first],[20_000_000_000,last]]){
    const counter=Buffer.alloc(8)
    counter.writeBigUInt64BE(BigInt(Math.floor(time/30)))
    const h=createHmac(algorithm,key).update(counter).digest()
    const otp=(h.readUInt32BE(h.at(-1)&15)&0x7fffffff)%100_000_000
    assert.equal(String(otp).padStart(8,'0'),wanted)
    count++
  }
}
assert.equal(count,6)
console.log('PASS autofill script: 1 intended origin + 4 denials. RFC 6238 fixture cross-check: 6 HMAC vectors.')
