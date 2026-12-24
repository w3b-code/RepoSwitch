#!/usr/bin/env python3
from pathlib import Path
import hashlib

root = Path(__file__).resolve().parents[1]
project = root / 'RepoSwitch.xcodeproj'
shared = project / 'xcshareddata' / 'xcschemes'
shared.mkdir(parents=True, exist_ok=True)
objects = {}
def uid(name): return hashlib.sha256(name.encode()).hexdigest()[:24].upper()
def refs(names): return '(' + ', '.join(uid(x) for x in names) + ',)'
def add(name, body): objects[name] = body

files = sorted(p.relative_to(root).as_posix() for p in (root / 'Sources').glob('*.swift'))
asset = 'Assets.xcassets'
add('Info.plist', 'isa = PBXFileReference; lastKnownFileType = text.plist.xml; path = Info.plist; sourceTree = "<group>";')
add(asset, 'isa = PBXFileReference; lastKnownFileType = folder.assetcatalog; path = Assets.xcassets; sourceTree = "<group>";')
add('build:assets', f'isa = PBXBuildFile; fileRef = {uid(asset)};')
for f in files:
    add(f, f'isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = "{f}"; sourceTree = "<group>";')
    add(f'build:{f}', f'isa = PBXBuildFile; fileRef = {uid(f)};')
add('product', 'isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = RepoSwitch.app; sourceTree = BUILT_PRODUCTS_DIR;')
ui_file = 'Tests/FolderUITests.swift'
add(ui_file, 'isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = "Tests/FolderUITests.swift"; sourceTree = "<group>";')
add('uiBuild', f'isa = PBXBuildFile; fileRef = {uid(ui_file)};')
add('uiSources', f'isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = {refs(["uiBuild"])}; runOnlyForDeploymentPostprocessing = 0;')
add('uiProduct', 'isa = PBXFileReference; explicitFileType = wrapper.cfbundle; includeInIndex = 0; path = FolderUITests.xctest; sourceTree = BUILT_PRODUCTS_DIR;')
add('uiProxy', f'isa = PBXContainerItemProxy; containerPortal = {uid("project")}; proxyType = 1; remoteGlobalIDString = {uid("target")}; remoteInfo = RepoSwitch;')
add('uiDependency', f'isa = PBXTargetDependency; target = {uid("target")}; targetProxy = {uid("uiProxy")};')
add('ui', f'isa = PBXNativeTarget; name = FolderUITests; productName = FolderUITests; productReference = {uid("uiProduct")}; productType = "com.apple.product-type.bundle.ui-testing"; buildConfigurationList = {uid("uiconfig")}; buildPhases = {refs(["uiSources"])}; buildRules = (); dependencies = {refs(["uiDependency"])};')
add('main', f'isa = PBXGroup; children = {refs(["Info.plist"] + files + [ui_file, asset, "products"])}; sourceTree = "<group>";')
add('products', f'isa = PBXGroup; children = {refs(["product", "uiProduct"])}; name = Products; sourceTree = "<group>";')
for group, kind, members in [('sources', 'Sources', ['build:' + p for p in files]), ('frameworks', 'Frameworks', []), ('resources', 'Resources', ['build:assets'])]:
    add(group, f'isa = PBX{kind}BuildPhase; buildActionMask = 2147483647; files = {refs(members) if members else "()"}; runOnlyForDeploymentPostprocessing = 0;')
for flavor in ('project', 'target', 'ui'):
    for config in ('Debug', 'Release'):
        settings = 'ALWAYS_SEARCH_USER_PATHS = NO; SDKROOT = iphoneos; IPHONEOS_DEPLOYMENT_TARGET = 16.0; SWIFT_VERSION = 5.0;'
        if flavor == 'target':
            settings += ' ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon; GENERATE_INFOPLIST_FILE = YES; INFOPLIST_KEY_CFBundleDisplayName = RepoSwitch; INFOPLIST_KEY_LSApplicationCategoryType = "public.app-category.developer-tools"; INFOPLIST_KEY_UILaunchScreen_Generation = YES; INFOPLIST_KEY_UIApplicationSceneManifest_Generation = YES; PRODUCT_NAME = RepoSwitch; PRODUCT_BUNDLE_IDENTIFIER = "io.reposwitch.mobile"; TARGETED_DEVICE_FAMILY = 1; MARKETING_VERSION = 1.3.5; CURRENT_PROJECT_VERSION = 11; INFOPLIST_FILE = Info.plist;'
        if flavor == 'ui':
            settings += ' GENERATE_INFOPLIST_FILE = YES; PRODUCT_NAME = FolderUITests; PRODUCT_BUNDLE_IDENTIFIER = "io.reposwitch.mobile.uitests"; TARGETED_DEVICE_FAMILY = 1; TEST_TARGET_NAME = RepoSwitch;'
        if config == 'Debug':
            settings += ' SWIFT_OPTIMIZATION_LEVEL = "-Onone";'
        add(flavor + config, f'isa = XCBuildConfiguration; name = {config}; buildSettings = {{ {settings} }};')
    add(flavor + 'config', f'isa = XCConfigurationList; buildConfigurations = {refs([flavor + "Debug", flavor + "Release"])}; defaultConfigurationIsVisible = 0; defaultConfigurationName = Release;')
add('target', f'isa = PBXNativeTarget; name = RepoSwitch; productName = RepoSwitch; productReference = {uid("product")}; productType = "com.apple.product-type.application"; buildConfigurationList = {uid("targetconfig")}; buildPhases = {refs(["sources", "frameworks", "resources"])}; buildRules = (); dependencies = ();')
add('project', f'isa = PBXProject; attributes = {{ LastUpgradeCheck = 1640; }}; buildConfigurationList = {uid("projectconfig")}; compatibilityVersion = "Xcode 14.0"; developmentRegion = ru; knownRegions = (ru, en, Base); mainGroup = {uid("main")}; productRefGroup = {uid("products")}; projectDirPath = ""; projectRoot = ""; targets = {refs(["target", "ui"])};')
rows = '\n'.join(f'\t\t{uid(k)} = {{ {v} }};' for k,v in objects.items())
(project / 'project.pbxproj').write_text('// !$*UTF8*$!\n{\n\tarchiveVersion = 1;\n\tclasses = {};\n\tobjectVersion = 56;\n\tobjects = {\n' + rows + '\n\t};\n\trootObject = ' + uid('project') + ';\n}\n')
(shared / 'RepoSwitch.xcscheme').write_text(f'''<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="1640" version="1.7">
  <BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES">
    <BuildActionEntries>
      <BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">
        <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{uid('target')}" BuildableName="RepoSwitch.app" BlueprintName="RepoSwitch" ReferencedContainer="container:RepoSwitch.xcodeproj"/>
      </BuildActionEntry>
      <BuildActionEntry buildForTesting="YES" buildForRunning="NO" buildForProfiling="NO" buildForArchiving="NO" buildForAnalyzing="NO">
        <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{uid('ui')}" BuildableName="FolderUITests.xctest" BlueprintName="FolderUITests" ReferencedContainer="container:RepoSwitch.xcodeproj"/>
      </BuildActionEntry>
    </BuildActionEntries>
  </BuildAction>
  <TestAction buildConfiguration="Debug" shouldUseLaunchSchemeArgsEnv="YES">
    <Testables>
      <TestableReference skipped="NO" parallelizable="NO">
        <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{uid('ui')}" BuildableName="FolderUITests.xctest" BlueprintName="FolderUITests" ReferencedContainer="container:RepoSwitch.xcodeproj"/>
      </TestableReference>
    </Testables>
  </TestAction>
  <LaunchAction buildConfiguration="Debug">
    <BuildableProductRunnable runnableDebuggingMode="0">
      <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{uid('target')}" BuildableName="RepoSwitch.app" BlueprintName="RepoSwitch" ReferencedContainer="container:RepoSwitch.xcodeproj"/>
    </BuildableProductRunnable>
  </LaunchAction>
  <ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"/>
</Scheme>
''')
