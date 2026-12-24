// Structural audit of the explicit PBX graph. This deliberately does not import
// the generator: path discovery, reference ownership and syntax are independent.
import { readFileSync, readdirSync } from 'node:fs'
import { dirname, posix, resolve } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..')
const app = 'PocketChatIPad'
const tests = 'PocketBrowserCoreTests'
const bundle = app + '.xcodeproj'
const uuid = /^[A-F0-9]{24}$/
const check = (ok, message) => { if (!ok) throw Error('PBX: ' + message) }
const dictionary = value => value !== null && typeof value === 'object' && !Array.isArray(value)
const read = file => readFileSync(resolve(root, file), 'utf8')

function same(actual, expected, where) {
  check(Array.isArray(actual), where + ' must be an array')
  const got = new Set(actual)
  check(got.size === actual.length, 'duplicate in ' + where)
  const want = new Set(expected)
  for (const item of want) check(got.has(item), where + ' missing ' + item)
  for (const item of got) check(want.has(item), where + ' unexpected ' + item)
}

// Recursive-descent parser for OpenStep project dictionaries, lists, quoted and
// bare strings. A dictionary is checked for duplicate keys before assignment.
export function parseOpenStep(text) {
  let position = 0
  const punctuation = '{}()=;,'
  function requireSyntax(ok, detail) {
    if (!ok) {
      const prefix = text.slice(0, position)
      throw SyntaxError('OpenStep line ' + prefix.split('\n').length + ', column ' +
        (position - prefix.lastIndexOf('\n')) + ': ' + detail)
    }
  }
  function next() {
    while (position < text.length) {
      if (/\s/.test(text[position])) { position++; continue }
      if (text.startsWith('//', position)) {
        const end = text.indexOf('\n', position + 2)
        position = end === -1 ? text.length : end + 1
        continue
      }
      if (text.startsWith('/*', position)) {
        const end = text.indexOf('*/', position + 2)
        requireSyntax(end !== -1, 'unclosed comment')
        position = end + 2
        continue
      }
      break
    }
    if (position === text.length) return { type: 'end' }
    const start = position
    const c = text[position++]
    if (punctuation.includes(c)) return { type: c }
    if (c === '"') {
      let value = ''
      while (position < text.length) {
        const ch = text[position++]
        if (ch === '"') return { type: 'string', value }
        if (ch !== '\\') { value += ch; continue }
        const escaped = text[position++]
        requireSyntax(escaped !== undefined, 'unterminated escape')
        const escapes = { n: '\n', r: '\r', t: '\t', b: '\b', f: '\f', '"': '"', '\\': '\\' }
        if (Object.hasOwn(escapes, escaped)) value += escapes[escaped]
        else if (escaped === 'U' || escaped === 'u') {
          const hex = text.slice(position, position + 4)
          requireSyntax(/^[a-f0-9]{4}$/i.test(hex), 'invalid Unicode escape')
          position += 4
          value += String.fromCharCode(parseInt(hex, 16))
        } else if (/[0-7]/.test(escaped)) {
          const octal = /^[0-7]{1,3}/.exec(text.slice(position - 1, position + 2))[0]
          position += octal.length - 1
          value += String.fromCharCode(parseInt(octal, 8))
        } else requireSyntax(false, 'invalid string escape')
      }
      requireSyntax(false, 'unterminated string')
    }
    const bare = /[A-Za-z0-9_.$/+-]/
    requireSyntax(bare.test(c), 'invalid token ' + c)
    while (position < text.length && bare.test(text[position]) &&
           !text.startsWith('/*', position) && !text.startsWith('//', position)) position++
    return { type: 'string', value: text.slice(start, position) }
  }
  let token = next()
  function consume(kind) {
    requireSyntax(token.type === kind, 'expected ' + kind + ', got ' + token.type)
    const value = token.value
    token = next()
    return value
  }
  function value(depth) {
    requireSyntax(depth < 100, 'excessive nesting')
    if (token.type === '{') {
      consume('{')
      const object = Object.create(null)
      while (token.type !== '}') {
        const key = consume('string')
        requireSyntax(!Object.hasOwn(object, key), 'duplicate key ' + key)
        consume('=')
        object[key] = value(depth + 1)
        consume(';')
      }
      consume('}')
      return object
    }
    if (token.type === '(') {
      consume('(')
      const result = []
      while (token.type !== ')') {
        result.push(value(depth + 1))
        if (token.type !== ')') consume(',')
      }
      consume(')')
      return result
    }
    return consume('string')
  }
  const result = value(0)
  requireSyntax(token.type === 'end', 'trailing content')
  return result
}

function diskFiles() {
  const files = new Map()
  function visit(folder, inCatalog = false) {
    for (const item of readdirSync(resolve(root, folder), { withFileTypes: true })) {
      const path = posix.join(folder, item.name)
      check(!item.isSymbolicLink(), 'symlink: ' + path)
      if (item.isDirectory()) {
        const catalog = item.name.endsWith('.xcassets')
        if (catalog && !inCatalog) files.set(path, 'folder.assetcatalog')
        visit(path, inCatalog || catalog)
      } else if (path.endsWith('.swift')) {
        check(!inCatalog, 'Swift source inside asset catalog: ' + path)
        files.set(path, 'sourcecode.swift')
      } else if (!inCatalog && item.name !== '.DS_Store') {
        const type = { '.xcprivacy': 'text.xml', '.plist': 'text.plist.xml',
          '.entitlements': 'text.plist.entitlements' }[posix.extname(path)]
        check(type, 'unknown file in target directory: ' + path)
        files.set(path, type)
      }
    }
  }
  visit(app)
  visit('Tests')
  return files
}

function checkScheme(ids) {
  const xml = read(bundle + '/xcshareddata/xcschemes/' + app + '.xcscheme').replace(/<!--[\s\S]*?-->/g, '')
  const names = { [app]: app + '.app', [tests]: tests + '.xctest' }
  const nodes = [...xml.matchAll(/<BuildableReference\b([^>]+)>/g)]
  check(nodes.length >= 5, 'missing scheme buildable references')
  for (const [, raw] of nodes) {
    const attrs = Object.create(null)
    for (const [, key, val] of raw.matchAll(/(\w+)\s*=\s*"([^"]*)"/g)) {
      check(!Object.hasOwn(attrs, key), 'duplicate scheme attribute ' + key)
      attrs[key] = val
    }
    const name = attrs.BlueprintName
    check(Object.hasOwn(ids, name) && attrs.BlueprintIdentifier === ids[name] &&
      attrs.BuildableIdentifier === 'primary' && attrs.BuildableName === names[name] &&
      attrs.ReferencedContainer === 'container:' + bundle, 'incorrect scheme reference ' + name)
  }
  for (const [tag, expected] of Object.entries({
    BuildAction: [app, tests], TestableReference: [tests], LaunchAction: [app], ProfileAction: [app]
  })) {
    const part = new RegExp('<' + tag + '\\b[\\s\\S]*?</' + tag + '>').exec(xml)?.[0] ?? ''
    same([...part.matchAll(/BlueprintIdentifier\s*=\s*"([^"]+)"/g)].map(m => m[1]),
      expected.map(name => ids[name]), 'scheme ' + tag)
    if (tag === 'TestableReference') check(!/skipped\s*=\s*"YES"/.test(part), 'tests skipped')
  }
  const entries = [...xml.matchAll(/<BuildActionEntry\b([^>]+)>([\s\S]*?)<\/BuildActionEntry>/g)]
  check(entries.length === 2, 'expected one scheme build entry per target')
  for (const [, flags, content] of entries) {
    const isApp = content.includes('BlueprintIdentifier="' + ids[app] + '"')
    check(flags.includes('buildForTesting="YES"'), 'testing disabled in scheme')
    for (const kind of ['Running', 'Archiving', 'Profiling']) {
      check(flags.includes('buildFor' + kind + '="' + (isApp ? 'YES' : 'NO') + '"'), 'scheme buildFor' + kind)
    }
  }
  return nodes.length
}

export function auditProject() {
  const p = parseOpenStep(read(bundle + '/project.pbxproj'))
  check(dictionary(p) && p.archiveVersion === '1' && dictionary(p.classes) &&
    /^\d+$/.test(p.objectVersion) && dictionary(p.objects), 'invalid OpenStep project root')
  const objects = p.objects
  const keys = Object.keys(objects)
  for (const key of keys) {
    check(uuid.test(key) && dictionary(objects[key]) && typeof objects[key].isa === 'string', 'invalid object ' + key)
  }
  let references = 0
  function inspect(value) {
    if (typeof value === 'string' && uuid.test(value)) {
      references++
      check(Object.hasOwn(objects, value), 'dangling UUID ' + value)
    } else if (Array.isArray(value)) value.forEach(inspect)
    else if (dictionary(value)) {
      for (const [key, entry] of Object.entries(value)) {
        if (value !== objects) inspect(key)
        inspect(entry)
      }
    }
  }
  inspect(p)

  // Only ownership edges traverse the graph. Auxiliary links such as an
  // object's productReference are validated separately and cannot hide orphans.
  const owner = new Map()
  function ref(id, kinds, parent) {
    check(typeof id === 'string' && uuid.test(id) && Object.hasOwn(objects, id), 'missing object ' + id)
    const object = objects[id]
    check([kinds].flat().includes(object.isa), id + ' is ' + object.isa + ', expected ' + kinds)
    if (parent) {
      check(!owner.has(id), id + ' owned twice by ' + owner.get(id) + ' and ' + parent)
      owner.set(id, parent)
    }
    return object
  }
  const project = ref(p.rootObject, 'PBXProject', 'rootObject')
  check(!project.projectDirPath && !project.projectRoot, 'external project root')
  check(project.packageReferences.length === 1, 'expected one local support package')
  const [packageID] = project.packageReferences
  const packageRef = ref(packageID, 'XCLocalSwiftPackageReference', p.rootObject)
  check(packageRef.relativePath === 'RustCore', 'unexpected Swift package location')
  const manifest = read('RustCore/Package.swift')
  for (const term of ['.library(name: "PocketCoreSupport"', '.binaryTarget(name: "PocketCoreFFI"',
    '.target(name: "CArgon2"', 'sources: ["PocketCore.swift"]']) {
    check(manifest.includes(term), 'missing local Swift package declaration: ' + term)
  }
  const ids = Object.create(null)
  for (const id of project.targets) {
    const target = ref(id, 'PBXNativeTarget', p.rootObject)
    check(!Object.hasOwn(ids, target.name), 'duplicate target ' + target.name)
    ids[target.name] = id
  }
  same(Object.keys(ids), [app, tests], 'project targets')
  const attributes = project.attributes.TargetAttributes
  same(Object.keys(attributes), Object.values(ids), 'target attributes')
  check(attributes[ids[tests]].TestTargetID === ids[app], 'wrong test host ID')

  const files = new Map()
  const products = new Set()
  const disk = diskFiles()
  function visitGroup(id, parent, path) {
    const group = ref(id, 'PBXGroup', parent)
    check(group.sourceTree === '<group>', 'unexpected group source tree ' + id)
    const segment = group.path || ''
    check(!segment.includes('\\') && !posix.isAbsolute(segment) && !segment.split('/').includes('..') &&
      !segment.includes(':'), 'outside group ' + segment)
    const folder = posix.join(path, segment)
    for (const child of group.children) {
      if (objects[child]?.isa === 'PBXGroup') {
        check(id !== project.productRefGroup, 'group inside Products')
        visitGroup(child, id, folder)
        continue
      }
      const file = ref(child, 'PBXFileReference', id)
      if (id === project.productRefGroup) {
        check(file.sourceTree === 'BUILT_PRODUCTS_DIR', 'invalid product source tree')
        products.add(child)
      } else {
        check(file.sourceTree === '<group>' && file.path === posix.basename(file.path), 'invalid file path ' + file.path)
        const name = posix.join(folder, file.path)
        check(disk.has(name), 'missing file ' + name)
        check(disk.get(name) === file.lastKnownFileType, 'incorrect file type ' + name)
        files.set(child, name)
      }
    }
  }
  visitGroup(project.mainGroup, p.rootObject, '')
  check(owner.get(project.productRefGroup) === project.mainGroup, 'Products group is not in main group')
  same([...files.values()], disk.keys(), 'PBX file paths')

  function configs(id) {
    const list = ref(objects[id].buildConfigurationList, 'XCConfigurationList', id)
    const settings = Object.create(null)
    for (const configID of list.buildConfigurations) {
      const config = ref(configID, 'XCBuildConfiguration', objects[id].buildConfigurationList)
      check(dictionary(config.buildSettings) && !config.baseConfigurationReference, 'invalid build settings')
      check(!Object.hasOwn(settings, config.name), 'duplicate configuration ' + config.name)
      settings[config.name] = config.buildSettings
    }
    same(Object.keys(settings), ['Debug', 'Release'], 'configurations of ' + id)
    check(Object.hasOwn(settings, list.defaultConfigurationName), 'unknown default configuration')
    return settings
  }
  const base = configs(p.rootObject)
  for (const variant of ['Debug', 'Release']) {
    check(base[variant].IPHONEOS_DEPLOYMENT_TARGET === '17.0' && base[variant].SWIFT_VERSION === '5.0',
      'project deployment ' + variant)
    check(base[variant]['POCKET_SLICE[sdk=iphoneos*]'] === 'ios-arm64' &&
      base[variant]['POCKET_SLICE[sdk=iphonesimulator*]'] === 'ios-arm64_x86_64-simulator',
      'device/simulator XCFramework selection ' + variant)
    same(base[variant].SWIFT_INCLUDE_PATHS, [
      '$(inherited)', '$(SRCROOT)/RustCore/CArgon2/include',
      '$(SRCROOT)/RustCore/PocketCore.xcframework/$(POCKET_SLICE)/Headers'
    ], 'module search paths ' + variant)
  }
  const bundleIDs = new Set()
  const compiled = new Set()
  const phaseTypes = ['PBXSourcesBuildPhase', 'PBXFrameworksBuildPhase', 'PBXResourcesBuildPhase']
  const counts = {}
  for (const name of [app, tests]) {
    const id = ids[name]
    const target = objects[id]
    const isApp = name === app
    check(target.productName === name && target.productType === 'com.apple.product-type.' +
      (isApp ? 'application' : 'bundle.unit-test'), 'invalid product type for ' + name)
    const product = ref(target.productReference, 'PBXFileReference')
    check(products.delete(target.productReference) && product.path === name + (isApp ? '.app' : '.xctest') &&
      product.explicitFileType === (isApp ? 'wrapper.application' : 'wrapper.cfbundle'), 'invalid product ' + name)
    same(target.buildRules, [], 'unexpected custom build rules')
    check(target.dependencies.length === (isApp ? 0 : 1), 'invalid dependency count')
    check(target.packageProductDependencies.length === (isApp ? 1 : 0), 'invalid package product count')
    const [supportID] = target.packageProductDependencies
    if (isApp) {
      const support = ref(supportID, 'XCSwiftPackageProductDependency', id)
      check(support.package === packageID && support.productName === 'PocketCoreSupport', 'wrong local product')
    }
    if (!isApp) {
      const dependency = ref(target.dependencies[0], 'PBXTargetDependency', id)
      const proxy = ref(dependency.targetProxy, 'PBXContainerItemProxy', target.dependencies[0])
      check(dependency.target === ids[app] && proxy.remoteGlobalIDString === ids[app] &&
        proxy.proxyType === '1' && proxy.containerPortal === p.rootObject && proxy.remoteInfo === app, 'test dependency')
    }

    const targetConfigs = configs(id)
    check(targetConfigs.Debug.PRODUCT_BUNDLE_IDENTIFIER === targetConfigs.Release.PRODUCT_BUNDLE_IDENTIFIER,
      'inconsistent bundle identifier for ' + name)
    check(attributes[id].ProvisioningStyle === 'Automatic', 'expected automatic signing on ' + name)
    for (const variant of ['Debug', 'Release']) {
      const s = { ...base[variant], ...targetConfigs[variant] }
      const label = name + ' ' + variant
      check(s.SDKROOT === 'iphoneos' && s.IPHONEOS_DEPLOYMENT_TARGET === '17.0' &&
        s.TARGETED_DEVICE_FAMILY === '1,2' && s.SWIFT_VERSION === '5.0', 'deployment ' + label)
      same(s.SUPPORTED_PLATFORMS.split(/\s+/), ['iphoneos', 'iphonesimulator'], 'platforms ' + label)
      check(s.CODE_SIGN_STYLE === 'Automatic' && !s.DEVELOPMENT_TEAM && !s.PROVISIONING_PROFILE &&
        !s.PROVISIONING_PROFILE_SPECIFIER && s.CODE_SIGNING_ALLOWED !== 'NO' &&
        /^[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+$/.test(s.PRODUCT_BUNDLE_IDENTIFIER), 'signing ' + label)
      check(!s.EXCLUDED_SOURCE_FILE_NAMES && !s.INCLUDED_SOURCE_FILE_NAMES, 'source filtering ' + label)
      bundleIDs.add(s.PRODUCT_BUNDLE_IDENTIFIER)
      if (isApp) {
        check(s.INFOPLIST_FILE === app + '/Info.plist' && s.CODE_SIGN_ENTITLEMENTS === app + '/' + app + '.entitlements' &&
          s.ASSETCATALOG_COMPILER_APPICON_NAME === 'AppIcon' && s.GENERATE_INFOPLIST_FILE === 'NO' &&
          s.PRODUCT_MODULE_NAME === app && s.MARKETING_VERSION && s.CURRENT_PROJECT_VERSION, 'application ' + label)
        if (variant === 'Debug') check(s.ENABLE_TESTABILITY === 'YES', 'Debug testability')
      } else {
        check(s.GENERATE_INFOPLIST_FILE === 'YES' && s.BUNDLE_LOADER === '$(TEST_HOST)' &&
          s.TEST_HOST === '$(BUILT_PRODUCTS_DIR)/' + app + '.app/' + app, 'test loader ' + label)
      }
    }
    const expectedSources = [...disk.keys()].filter(path => path.endsWith('.swift') &&
      path.startsWith(isApp ? app + '/' : 'Tests/'))
    const resources = isApp ? [app + '/Resources/Assets.xcassets', app + '/Resources/PrivacyInfo.xcprivacy'] : []
    check(expectedSources.length > 0, 'no sources for ' + name)
    counts[name] = expectedSources.length
    same(target.buildPhases.map(key => objects[key]?.isa), phaseTypes, 'build phases ' + name)
    for (const phaseID of target.buildPhases) {
      const phase = ref(phaseID, phaseTypes, id)
      check(phase.runOnlyForDeploymentPostprocessing === '0' && phase.buildActionMask === '2147483647', 'phase mask ' + phaseID)
      const paths = phase.files.map(key => {
        const build = ref(key, 'PBXBuildFile', phaseID)
        if (build.productRef) {
          check(isApp && phase.isa === 'PBXFrameworksBuildPhase' && build.productRef === supportID &&
            !build.fileRef, 'invalid Swift package link ' + key)
          return 'PocketCoreSupport'
        }
        ref(build.fileRef, 'PBXFileReference')
        check(files.has(build.fileRef) && !compiled.has(build.fileRef), 'invalid or repeated build of ' + build.fileRef)
        compiled.add(build.fileRef)
        return files.get(build.fileRef)
      })
      const wanted = phase.isa === phaseTypes[0] ? expectedSources : phase.isa === phaseTypes[2] ? resources :
        isApp ? ['PocketCoreSupport'] : []
      same(paths, wanted, name + ' ' + phase.isa)
    }
  }
  check(bundleIDs.size === 2 && products.size === 0, 'bundle IDs or unclaimed products')
  same([...files].filter(([id]) => !compiled.has(id)).map(([, path]) => path),
    [app + '/Info.plist', app + '/' + app + '.entitlements'], 'non-phase files')
  same([...owner.keys()], keys, 'owned PBX objects')
  const schemeRefs = checkScheme(ids)
  console.log('PASS OpenStep: ' + keys.length + ' objects, ' + references + ' UUID references, ' +
    counts[app] + ' app + ' + counts[tests] + ' test sources, 2 resources, 4 target configurations, ' +
    schemeRefs + ' scheme references. No duplicate, missing, orphaned or misassigned objects.')
}

if (process.argv[1] && pathToFileURL(process.argv[1]).href === import.meta.url) auditProject()
