import assert from 'node:assert/strict'
import { readFileSync, readdirSync } from 'node:fs'
import { execFileSync } from 'node:child_process'
import { fileURLToPath } from 'node:url'
import { crc32, inflateSync } from 'node:zlib'
import { auditProject } from './audit-project.mjs'
process.chdir(fileURLToPath(new URL('..', import.meta.url)))
const read = file => readFileSync(file,'utf8')
const app = 'PocketChatIPad'
function walk(dir) {
  return readdirSync(dir, {withFileTypes:true}).flatMap(entry => {
    if(entry.name.startsWith('.') || ['DerivedData','build','node_modules','xcuserdata','PocketCore.xcframework'].includes(entry.name)) return []
    const path = (dir ? dir+'/' : '')+entry.name
    return entry.isDirectory() ? walk(path) : [path]
  })
}

// Skip nested comments and Swift normal, raw and multiline strings, but lex each interpolation as code.
function lex(source, path) {
  const out = Array.from({length:source.length}, (_,i) => source[i] === '\n' ? '\n' : ' ')
  const fail = message => { throw Error(path+':'+source.slice(0,i).split('\n').length+' '+message) }
  let i=0
  const at = text => source.startsWith(text,i)
  const pairs = {'(':')','[':']','{':'}'}
  function string() {
    const start = i
    while(at('#')) i++
    const hashes = source.slice(start,i)
    if(!at('"')){ i=start; return false }
    const delim = at('"""') ? '"""' : '"'
    i+=delim.length
    while (i<source.length) {
      if(at(delim+hashes)) { i+=delim.length+hashes.length; return true }
      if(at('\n') && delim.length===1) fail('newline in string')
      if(at('\\'+hashes)) {
        i+=1+hashes.length
        if(at('(')){ i++; code(')',true) }
        else i++
      } else i++
    }
    fail('unclosed string')
  }
  function code(stop, interpolating=false) {
    while(i<source.length) {
      if(at('//')){while(i<source.length && !at('\n'))i++; continue}
      if(at('/*')){
        i+=2
        let depth=1
        while(i<source.length && depth) {
          if(at('/*')){ depth++;i+=2 }
          else if(at('*/')){ depth--;i+=2 }
          else i++
        }
        if(depth)fail('unclosed block comment')
        continue
      }
      if((at('#')||at('"'))&&string())continue
      const c=source[i]
      if(')]}'.includes(c)){
        if(c!==stop) fail('unexpected '+c)
        if(!interpolating)out[i]=c
        i++
        return
      }
      out[i++]=c
      if(pairs[c])code(pairs[c])
    }
    if(stop)fail('expected '+stop)
  }
  code(null)
  return out.join('')
}

function verifySwift() {
  const paths=walk('.').filter(p=>p.endsWith('.swift')).map(x=>x.replace(/^\.\//,''))
  const sources=new Map(), names=new Map()
  const modules = new Set('Foundation SwiftUI UIKit Combine WebKit CryptoKit Network Security UniformTypeIdentifiers LocalAuthentication XCTest PackageDescription PocketBrowserCore PocketChatIPad PocketCore PocketCoreFFI CArgon2'.split(' '))
  const imported=new Set()
  let branches=0
  for(const path of paths) {
    const generated = path === 'RustCore/PocketCore.swift'
    const manifest = /^RustCore\/Package(?:@swift-6)?\.swift$/.test(path)
    assert(generated||manifest||path==='Package.swift'||/^(PocketChatIPad|Tests\/PocketBrowserCoreTests)\//.test(path),'Unexpected uncompiled Swift file '+path)
    const raw=read(path), text=lex(raw,path)
    // UniFFI generates its own ABI guards. Check the exact guards without
    // admitting arbitrary fatalError calls into app or test sources.
    const checked = generated ? raw.replace(/fatalError\("(?:Cancellation not supported yet|UniFFI (?:contract version|API checksum) mismatch: try cleaning and rebuilding your project)"\)/g,'') : raw
    if (!generated) sources.set(path,text)
    assert(!/\b(TODO|FIXME|PLACEHOLDER|fatalError|preconditionFailure|notImplemented|YOUR_API_KEY)\b/i.test(checked),path+' unfinished code')
    assert(!/(?:-----BEGIN [A-Z ]*PRIVATE KEY-----|(?:sk-[A-Za-z0-9_-]{22,}|ghp_\w{26,}|AKIA[A-Z0-9]{16})|https?:\/\/[^\s/:]+:[^@\s]+@)/.test(raw),path+' possible credential')
    if(path.startsWith(app)) assert(!/\b(password|apiKey|accessToken|secret|subscriptionURL)\s*=\s*"[^"\\]+"/i.test(text.split('\n').map((line,j)=>/\b(password|apiKey|accessToken|secret|subscriptionURL)\s*=/.test(line)?raw.split('\n')[j]:'').join('\n')),path+' literal secret')
    for(const [,name] of text.matchAll(/\bimport\s+(\w+)/g)){
      assert(modules.has(name),path+' unrecognized import '+name)
      if(['PocketChatIPad','PocketBrowserCore','XCTest'].includes(name)) assert(path.startsWith('Tests/'),path+' invalid test import')
      if(path.includes('/Portable/'))assert(['Foundation','CryptoKit','CArgon2','PocketCore'].includes(name),path+' nonportable import')
      imported.add(name)
    }
    for(const [,name] of text.matchAll(/\b(?:struct|class|enum|typealias|actor|protocol)\s+([A-Z]\w*)/g)) {
      if(!names.has(name))names.set(name,new Set())
      names.get(name).add(path)
    }
    const directives=[]
    for(const [,token] of text.matchAll(/^\s*#(if|else|elseif|endif)\b/gm)){
      if(token==='if')directives.push(token)
      else {
        assert(directives.length>0,path+' orphan #'+token)
        if(token==='endif')directives.pop()
        else {
          assert(directives.at(-1)!=='else',path+' #'+token+' after #else')
          directives[directives.length-1]=token
        }
      }
    }
    assert.equal(directives.length,0,path+' conditional compilation')
    for(const match of text.matchAll(/#available\s*\(\s*iOS\s+26\.0\s*,\s*\*\s*\)\s*\{/g)) {
      const before=text.slice(0,match.index)
      assert(/#if\s+compiler\(>=6\.2\)\s+if\s+$/.test(before),path+' missing SDK guard')
      let j=match.index+match[0].length, balance=1
      while(balance&&j<text.length){if(text[j]==='{')balance++; if(text[j]==='}')balance--;j++}
      assert(/^\s*else\s*\{\s*\w+[^}]*}\s*#else\s+\w+[^#]*#endif/.test(text.slice(j)),path+' missing fallback')
      branches++
    }
  }
  assert(branches>=2)
  const manifest=read('Package.swift')
  for(const term of ['PocketBrowserCore','PocketBrowserCoreTests','PocketChatIPad/Core/Portable']) assert(manifest.includes('"'+term+'"'))
  const sdk=new Set((
    'WKUIDelegate WKSecurityOrigin WKFrameInfo WKMediaCaptureType WKPermissionDecision CheckedContinuation '+
    'Context GCM Host Options Port ReadConfiguration RedirectPolicy SHA1 SealedBox SecItemAdd SecItemCopyMatching SecItemDelete SecItemUpdate WriteConfiguration '+
    'Self Any AnyObject Void Bool String Int UInt UInt8 UInt16 UInt32 UInt64 Int64 Double Float CGFloat UTF8 Unicode Character Substring Set Array Dictionary Optional Range Result Error Codable Encodable Decodable Equatable Hashable Identifiable CaseIterable Sendable Task Never MainActor Sendable SWIFT_PACKAGE '+
    'UUID Data URL URLRequest URLComponents URLQueryItem URLResponse HTTPURLResponse URLSession URLSessionTask URLSessionTaskDelegate URLSessionConfiguration Date DateFormatter Locale TimeZone CharacterSet NSRegularExpression NSRange Notification NSObject NSNumber NSError NSURLErrorCancelled NSNull CFTypeRef CFDictionary OSStatus FileManager FileHandle FileWrapper FileProtectionType ByteCountFormatter Progress ProcessInfo ContinuousClock JSONDecoder JSONEncoder JSONSerialization Decoder Encoder CodingKey LocalizedError URLError HTTPCookie HTTPCookiePropertyKey Bundle DispatchQueue CancellationError '+
    'Observable ObservationIgnored Environment EnvironmentValues EnvironmentKey State AppStorage FocusState Binding ViewBuilder ViewModifier View App Scene WindowGroup Color ColorScheme Shape Circle Capsule RoundedRectangle LinearGradient Rectangle Text Label Image ScrollView LazyVStack LazyVGrid GridItem HStack VStack ZStack Divider Spacer Group DisclosureGroup ViewThatFits ForEach Button TextField SecureField Menu Picker Form Section List LabeledContent NavigationStack ToolbarItem ToolbarItemGroup TimelineView ProgressView GeometryReader ScrollViewReader ContentUnavailableView PasteButton Toggle Stepper ShareLink FileDocument UTType UIViewRepresentable UIImage GlassEffectContainer AnyCancellable '+
    'WKWebView WKWebViewConfiguration WKWebsiteDataStore WKHTTPCookieStore WKUserContentController WKUserScript WKNavigationDelegate WKNavigation WKNavigationAction WKNavigationResponse WKNavigationActionPolicy WKNavigationResponsePolicy WKWebpagePreferences WKSnapshotConfiguration WKContentRuleListStore WKContentRuleList WKDownload WKDownloadDelegate ProxyConfiguration NWEndpoint NWProtocolTLS IPv4Address IPv6Address LAContext AES SymmetricKey SHA256 SHA512 HMAC Insecure '+
    'UserDefaults UIPasteboard UIApplication NSLock Scalar URLResourceValues Calendar DateComponents Int32 '+
    'Target Nonce UnsafeRawBufferPointer UnsafeMutableRawBufferPointer POCKET_EXPECT_SWIFT POCKET_EXPECT_RUST '+
    'Package XCTestCase XCTAssert XCTAssertEqual XCTAssertFalse XCTAssertTrue XCTAssertNotNil XCTAssertNil XCTAssertThrowsError XCTAssertNoThrow XCTAssertNotEqual XCTUnwrap XCTFail'
  ).split(/\s+/))
  const binding = read('RustCore/PocketCore.swift')
  for (const file of ['PocketCore.swift', 'PocketCoreFFI.h', 'PocketCoreFFI.modulemap']) {
    assert(readFileSync('RustCore/' + file).equals(readFileSync('../pocket-core/bindings/swift/' + file)),
      'Binding differs from vendored pocket-core: ' + file)
  }
  for (const [,name] of binding.matchAll(/^public (?:enum|struct) ([A-Z]\w*)\b/gm)) sdk.add(name)
  for (const [,name] of binding.matchAll(/^\s*case ([A-Z]\w*)\(message:/gm)) sdk.add(name)
  const api = [...binding.matchAll(/^public func (\w+)\(/gm)]
    .map(match => match[1]).filter(name => !name.startsWith('FfiConverter') && name !== 'uniffiEnsurePocketCoreInitialized')
  assert.equal(api.length, 31)
  const portable = [...sources].filter(([path]) => path.includes('/Portable/')).map(([,code]) => code).join('\n')
  for (const name of api) assert(portable.includes('PocketCore.'+name+'('), 'Missing API bridge: '+name)
  const unknown=new Set()
  for(const [file,text] of sources) {
    const publicNames=new Set([...names].filter(([,locations])=>[...locations].some(path=>file.startsWith('Tests/') || !path.startsWith('Tests/'))).map(([name])=>name))
    const generics=new Set([...text.matchAll(/\b\w+<([A-Z]\w*)\s*:/g)].map(m=>m[1]))
    for (const [,type] of text.matchAll(/\bfunc\s+\w+<([A-Z]\w*)>\s*\(/g)) generics.add(type)
    if(text.includes(': ViewModifier'))generics.add('Content')
    for(const [,term] of text.matchAll(/\b([A-Z]\w*)\b/g)){
      if(!sdk.has(term)&&!publicNames.has(term)&&!modules.has(term)&&!generics.has(term))unknown.add(term)
    }
  }
  assert.equal(unknown.size,0,'Unresolved upper-case symbols: '+[...unknown].sort().join(' '))
  console.log('PASS Swift scan: '+paths.length+' units, '+names.size+' declared type names, '+imported.size+' known imports, '+branches+' double-guarded iOS 26 branches, balanced delimiters and strings. No unfinished markers or known secret patterns.')
  console.log('Scope: symbol spelling against project declarations and explicit SDK allowlist. Apple SDK type checking requires Xcode.')
}

function verifyAssets(){
  const root=app+'/Resources/Assets.xcassets'
  const entries=walk(root).filter(p=>p.endsWith('Contents.json'))
  assert(entries.length>=2)
  for(const path of entries)assert.equal(JSON.parse(read(path)).info.version,1)
  const set=root+'/AppIcon.appiconset/'
  const entry=JSON.parse(read(set+'Contents.json')).images[0]
  assert.equal(entry.size,'1024x1024')
  const png=readFileSync(set+entry.filename)
  assert.equal(png.subarray(0,8).toString('hex'),'89504e470d0a1a0a')
  assert.deepEqual([png.readUInt32BE(16),png.readUInt32BE(20),png[24],png[25]],[1024,1024,8,2])
  const chunks=[]
  let end=false
  for(let i=8; i<png.length;) {
    const n=png.readUInt32BE(i),kind=png.toString('ascii',i+4,i+8)
    assert.equal(crc32(png.subarray(i+4,i+8+n)),png.readUInt32BE(i+8+n))
    if(kind==='IDAT')chunks.push(png.subarray(i+8,i+8+n))
    if(kind==='IEND')end=true
    i+=n+12
  }
  assert(end&&inflateSync(Buffer.concat(chunks)).length===1024*3073)
  const xml=[app+'/Info.plist',app+'/'+app+'.entitlements',app+'/Resources/PrivacyInfo.xcprivacy',app+'.xcodeproj/xcshareddata/xcschemes/'+app+'.xcscheme']
  const check='import sys,xml.etree.ElementTree as ET;[ET.parse(x) for x in sys.argv[1:]]'
  if(process.platform==='win32')execFileSync('powershell.exe',['-NoProfile','-Command',
    "$ErrorActionPreference='Stop';foreach($path in @("+xml.map(path=>"'"+path+"'").join(',')+")){[xml]$doc=Get-Content -Raw -Encoding UTF8 -LiteralPath $path;if(!$doc.DocumentElement){throw $path}}"])
  else execFileSync('python3',['-c',check,...xml])
  console.log('PASS asset JSON, opaque RGB 1024px icon + PNG CRC, 4 XML documents.')
}
auditProject()
verifySwift()
verifyAssets()
await import('./fingerprint-test.mjs')
await import('./vault-test.mjs')
await import('./pcenv-test.mjs')
