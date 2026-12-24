// Regenerate the explicit, stable Xcode project from the application and test trees.
// No package installation or platform-specific tools are needed.
import { createHash } from 'node:crypto'
import { mkdirSync, readdirSync, writeFileSync } from 'node:fs'
import { posix, dirname, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..')
const app = 'PocketChatIPad'
const tests = 'PocketBrowserCoreTests'
const project = resolve(root, app + '.xcodeproj')
const objects = new Map()
const targets = [app, tests]
const phaseFiles = new Map(targets.map(name => [name, { Sources: [], Frameworks: [], Resources: [] }]))

// The same logical object keeps its ID across machines, filesystems and repeated runs.
function id(isa, key) {
  return createHash('sha256').update(isa + ':' + key).digest('hex').slice(0, 24).toUpperCase()
}
function add(isa, key, fields) {
  const uuid = id(isa, key)
  if (objects.has(uuid)) throw Error('Duplicate project ID for ' + key)
  objects.set(uuid, { isa, ...fields })
  return uuid
}
// SwiftPM owns both the C fallback and the optional static XCFramework.
// The test bundle resolves application symbols through its existing TEST_HOST.
const localPackage = add('XCLocalSwiftPackageReference', 'RustCore', { relativePath: 'RustCore' })
const support = add('XCSwiftPackageProductDependency', 'PocketCoreSupport', {
  package: localPackage, productName: 'PocketCoreSupport'
})
phaseFiles.get(app).Frameworks.push(add('PBXBuildFile', 'PocketCoreSupport', { productRef: support }))
const fileTypes = {
  '.swift': ['sourcecode.swift', 'Sources'],
  '.xcassets': ['folder.assetcatalog', 'Resources'],
  '.xcprivacy': ['text.xml', 'Resources'],
  '.plist': ['text.plist.xml', null],
  '.entitlements': ['text.plist.entitlements', null]
}
function group(path, target) {
  const children = []
  const files = readdirSync(resolve(root, path), { withFileTypes: true })
    .filter(item => !item.name.startsWith('.')).sort((a, b) => a.name < b.name ? -1 : 1)
  for (const entry of files) {
    const child = posix.join(path, entry.name)
    const ext = posix.extname(child)
    if (entry.isSymbolicLink()) throw Error('Unexpected symbolic link ' + child)
    if (entry.isDirectory() && ext !== '.xcassets') {
      children.push(group(child, target))
      continue
    }
    if (!fileTypes[ext]) throw Error('Add a file type and build phase for ' + child)
    const [lastKnownFileType, phase] = fileTypes[ext]
    const fileRef = add('PBXFileReference', child, { lastKnownFileType, path: entry.name, sourceTree: '<group>' })
    children.push(fileRef)
    if (phase) phaseFiles.get(target)[phase].push(add('PBXBuildFile', child, { fileRef }))
  }
  return add('PBXGroup', path, { children, path: posix.basename(path), sourceTree: '<group>' })
}

const products = new Map()
products.set(app, app + '.app')
products.set(tests, tests + '.xctest')
const productRefs = targets.map(name => add('PBXFileReference', products.get(name), {
  explicitFileType: name === app ? 'wrapper.application' : 'wrapper.cfbundle',
  includeInIndex: 0, path: products.get(name), sourceTree: 'BUILT_PRODUCTS_DIR'
}))
const productRefGroup = add('PBXGroup', 'Products', { children: productRefs, name: 'Products', sourceTree: '<group>' })
const mainGroup = add('PBXGroup', '/', {
  children: [group(app, app), group('Tests', tests), productRefGroup],
  sourceTree: '<group>'
})

const shared = {
  ALWAYS_SEARCH_USER_PATHS: 'NO',
  CLANG_ENABLE_MODULES: 'YES',
  CLANG_ENABLE_OBJC_ARC: 'YES',
  CLANG_WARN_QUOTED_INCLUDE_IN_FRAMEWORK_HEADER: 'YES',
  COPY_PHASE_STRIP: 'NO',
  ENABLE_USER_SCRIPT_SANDBOXING: 'YES',
  GCC_C_LANGUAGE_STANDARD: 'gnu17',
  IPHONEOS_DEPLOYMENT_TARGET: '17.0',
  'POCKET_SLICE[sdk=iphoneos*]': 'ios-arm64',
  'POCKET_SLICE[sdk=iphonesimulator*]': 'ios-arm64_x86_64-simulator',
  SWIFT_INCLUDE_PATHS: [
    '$(inherited)', '$(SRCROOT)/RustCore/CArgon2/include',
    '$(SRCROOT)/RustCore/PocketCore.xcframework/$(POCKET_SLICE)/Headers'
  ],
  SDKROOT: 'iphoneos',
  SWIFT_VERSION: '5.0'
}
const debug = {
  DEBUG_INFORMATION_FORMAT: 'dwarf',
  ENABLE_TESTABILITY: 'YES',
  GCC_OPTIMIZATION_LEVEL: 0,
  ONLY_ACTIVE_ARCH: 'YES',
  SWIFT_ACTIVE_COMPILATION_CONDITIONS: 'DEBUG $(inherited)',
  SWIFT_OPTIMIZATION_LEVEL: '-Onone'
}
const release = {
  DEBUG_INFORMATION_FORMAT: 'dwarf-with-dsym',
  SWIFT_COMPILATION_MODE: 'wholemodule',
  SWIFT_OPTIMIZATION_LEVEL: '-O',
  VALIDATE_PRODUCT: 'YES'
}
const application = {
  ASSETCATALOG_COMPILER_APPICON_NAME: 'AppIcon',
  CODE_SIGN_ENTITLEMENTS: app + '/' + app + '.entitlements',
  GENERATE_INFOPLIST_FILE: 'NO',
  INFOPLIST_FILE: app + '/Info.plist',
  LD_RUNPATH_SEARCH_PATHS: ['$(inherited)', '@executable_path/Frameworks'],
  PRODUCT_MODULE_NAME: app
}
const hostedTests = {
  BUNDLE_LOADER: '$(TEST_HOST)',
  GENERATE_INFOPLIST_FILE: 'YES',
  LD_RUNPATH_SEARCH_PATHS: ['$(inherited)', '@executable_path/Frameworks', '@loader_path/Frameworks'],
  TEST_HOST: '$(BUILT_PRODUCTS_DIR)/' + products.get(app) + '/' + app
}
function configurationList(owner) {
  const buildConfigurations = ['Debug', 'Release'].map(name => {
    const buildSettings = owner === 'Project' ? {
      ...shared, ...(name === 'Debug' ? debug : release)
    } : {
      CODE_SIGN_STYLE: 'Automatic',
      CURRENT_PROJECT_VERSION: 1,
      IPHONEOS_DEPLOYMENT_TARGET: '17.0',
      MARKETING_VERSION: '1.0',
      PRODUCT_BUNDLE_IDENTIFIER: 'app.pocketchat.' + owner,
      PRODUCT_NAME: '$(TARGET_NAME)',
      SUPPORTED_PLATFORMS: 'iphoneos iphonesimulator',
      SUPPORTS_MACCATALYST: 'NO',
      TARGETED_DEVICE_FAMILY: '1,2',
      SWIFT_VERSION: '5.0',
      ...(owner === app ? application : hostedTests)
    }
    return add('XCBuildConfiguration', owner + '/' + name, { buildSettings, name })
  })
  return add('XCConfigurationList', owner, {
    buildConfigurations, defaultConfigurationIsVisible: 0, defaultConfigurationName: 'Release'
  })
}

const appID = id('PBXNativeTarget', app)
const testID = id('PBXNativeTarget', tests)
const targetProxy = add('PBXContainerItemProxy', app, {
  containerPortal: id('PBXProject', app), proxyType: 1, remoteGlobalIDString: appID, remoteInfo: app
})
const dependency = add('PBXTargetDependency', app, { target: appID, targetProxy })
const targetRefs = targets.map((name, index) => {
  const buildPhases = Object.entries(phaseFiles.get(name)).map(([phase, files]) =>
    add('PBX' + phase + 'BuildPhase', name, {
      buildActionMask: 2147483647, files, runOnlyForDeploymentPostprocessing: 0
    })
  )
  return add('PBXNativeTarget', name, {
    buildConfigurationList: configurationList(name), buildPhases, buildRules: [],
    dependencies: name === app ? [] : [dependency], name, productName: name,
    packageProductDependencies: name === app ? [support] : [],
    productReference: productRefs[index],
    productType: 'com.apple.product-type.' + (name === app ? 'application' : 'bundle.unit-test')
  })
})
const rootObject = add('PBXProject', app, {
  attributes: {
    BuildIndependentTargetsInParallel: 'YES',
    LastSwiftUpdateCheck: 2600,
    LastUpgradeCheck: 2600,
    TargetAttributes: {
      [appID]: { CreatedOnToolsVersion: '16.0', ProvisioningStyle: 'Automatic' },
      [testID]: { CreatedOnToolsVersion: '16.0', ProvisioningStyle: 'Automatic', TestTargetID: appID }
    }
  },
  buildConfigurationList: configurationList('Project'),
  compatibilityVersion: 'Xcode 14.0',
  developmentRegion: 'zh-Hans',
  hasScannedForEncodings: 0,
  knownRegions: ['zh-Hans', 'Base', 'en'],
  packageReferences: [localPackage],
  mainGroup, productRefGroup, projectDirPath: '', projectRoot: '', targets: targetRefs
})

// OpenStep property list. Never treat build setting expansion as a bare token.
function atom(value) {
  return /^[a-zA-Z0-9_./]+$/.test(value) ? String(value) : JSON.stringify(value)
}
function format(value, depth) {
  if (typeof value !== 'object') return atom(value)
  const indent = '\t'.repeat(depth)
  const child = '\n' + indent + '\t'
  if (Array.isArray(value)) {
    if (!value.length) return '()'
    return '(' + value.map(it => child + format(it, depth + 1) + ',').join('') + '\n' + indent + ')'
  }
  const entries = Object.entries(value)
  if (!entries.length) return '{}'
  return '{' + entries.map(([key, it]) => child + atom(key) + ' = ' + format(it, depth + 1) + ';').join('') + '\n' + indent + '}'
}

const sections = [...new Set(Array.from(objects.values(), object => object.isa))].sort()
const lines = [
  '// !$*UTF8*$!', '{', '\tarchiveVersion = 1;', '\tclasses = {};', '\tobjectVersion = 56;', '\tobjects = {'
]
for (const isa of sections) {
  lines.push('', '/* Begin ' + isa + ' section */')
  for (const [uuid, object] of objects) {
    if (object.isa === isa) lines.push('\t\t' + uuid + ' = ' + format(object, 2) + ';')
  }
  lines.push('/* End ' + isa + ' section */')
}
lines.push('\t};', '\trootObject = ' + rootObject + ';', '}', '')

const schemeDir = resolve(project, 'xcshareddata/xcschemes')
mkdirSync(schemeDir, { recursive: true })
writeFileSync(resolve(project, 'project.pbxproj'), lines.join('\n'))

function reference(name) {
  const uuid = id('PBXNativeTarget', name)
  return `<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="${uuid}" BuildableName="${products.get(name)}" BlueprintName="${name}" ReferencedContainer="container:${app}.xcodeproj"/>`
}
const scheme = `<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="2600" version="1.7">
   <BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES">
      <BuildActionEntries>
         <BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">
            ${reference(app)}
         </BuildActionEntry>
         <BuildActionEntry buildForTesting="YES" buildForRunning="NO" buildForProfiling="NO" buildForArchiving="NO" buildForAnalyzing="NO">
            ${reference(tests)}
         </BuildActionEntry>
      </BuildActionEntries>
   </BuildAction>
   <TestAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB" shouldUseLaunchSchemeArgsEnv="YES">
      <MacroExpansion>
         ${reference(app)}
      </MacroExpansion>
      <Testables>
         <TestableReference skipped="NO" parallelizable="NO">
            ${reference(tests)}
         </TestableReference>
      </Testables>
   </TestAction>
   <LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES" debugServiceExtension="internal" allowLocationSimulation="YES">
      <BuildableProductRunnable runnableDebuggingMode="0">
         ${reference(app)}
      </BuildableProductRunnable>
   </LaunchAction>
   <ProfileAction buildConfiguration="Release" shouldUseLaunchSchemeArgsEnv="YES" savedToolIdentifier="" useCustomWorkingDirectory="NO" debugDocumentVersioning="YES">
      <BuildableProductRunnable runnableDebuggingMode="0">
         ${reference(app)}
      </BuildableProductRunnable>
   </ProfileAction>
   <AnalyzeAction buildConfiguration="Debug"/>
   <ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"/>
</Scheme>
`
writeFileSync(resolve(schemeDir, app + '.xcscheme'), scheme)
console.log(`Wrote ${objects.size} PBX objects, ${phaseFiles.get(app).Sources.length} app and ${phaseFiles.get(tests).Sources.length} test sources, ${phaseFiles.get(app).Resources.length} resources.`)
