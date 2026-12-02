#!/usr/bin/env python3
"""Build a simulator app or unsigned device IPA with the embedded iOS toolchain."""
import argparse
import os
import pathlib
import plistlib
import shutil
import subprocess
import sys
import tarfile
import zipfile
import hashlib
import time
import gzip
import json
from build_sdk import select_sdk
from signing_profiles import load_profile, signing_plan

ROOT = pathlib.Path(__file__).resolve().parents[1]
APP_ENTITLEMENTS = ROOT / 'entitlements.plist'


def _resolve_entitlements():
    """把 entitlements 里的 Bundle ID 改成构建参数，避免换包名后钥匙串/权限不匹配。"""
    ent = plistlib.loads(APP_ENTITLEMENTS.read_bytes())
    if isinstance(ent.get('keychain-access-groups'), list):
        ent['keychain-access-groups'] = [args.bundle_id if 'Workbench' in str(v) else v
                                        for v in ent['keychain-access-groups']]
    if isinstance(ent.get('com.apple.security.application-groups'), list):
        ent['com.apple.security.application-groups'] = ['group.' + args.bundle_id]
    if isinstance(ent.get('application-identifier'), str):
        ent['application-identifier'] = ent['application-identifier'].replace('com.HuQing.Workbench', args.bundle_id)
    out = ROOT / 'build' / platform / 'app-entitlements.plist'
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_bytes(plistlib.dumps(ent))
    return out

parser = argparse.ArgumentParser()
parser.add_argument('--simulator', action='store_true')
parser.add_argument('--sdk-root', type=pathlib.Path, help='Real platform SDK used for compilation and linking (not the embedded tweak SDK)')
parser.add_argument('--identity', default='-')
parser.add_argument('--profile', type=pathlib.Path)
parser.add_argument('--share-profile', type=pathlib.Path, help='Provisioning profile for the Share Extension')
parser.add_argument('--activity-profile', type=pathlib.Path, help='Provisioning profile for the Live Activity Extension')
parser.add_argument('--bundle-id', default='com.HuQing.Workbench')
args = parser.parse_args()
profile_rights = None
if not args.simulator and args.identity != '-':
    if not all([args.profile, args.share_profile, args.activity_profile]):
        parser.error('证书签名必须提供 --profile、--share-profile 和 --activity-profile；主应用和扩展需要分别匹配的描述文件。')
    try:
        profile_rights = signing_plan(args.bundle_id, *[load_profile(p) for p in [args.profile, args.share_profile, args.activity_profile]])
    except (ValueError, subprocess.CalledProcessError, plistlib.InvalidFileException) as error:
        parser.error(str(error))
elif any([args.profile, args.share_profile, args.activity_profile]):
    parser.error('描述文件仅用于真实证书签名，请同时设置 --identity；模拟器/待重签名包不嵌入描述文件。')
platform = 'simulator' if args.simulator else 'device'
sdk = 'iphonesimulator' if args.simulator else 'iphoneos'
arch = 'x86_64' if args.simulator else 'arm64'
installed_sdk = pathlib.Path(subprocess.check_output(['xcrun', '--sdk', sdk, '--show-sdk-path'], text=True).strip())
bundled_sdk = pathlib.Path(os.environ.get('WORKBENCH_SDK_26_0', str(ROOT.parent / 'SDKDownloads/iOS-SDKs-26/iPhoneOS26.0.sdk')))
try:
    actual_sdk, sdk_settings = select_sdk(sdk, installed_sdk, bundled_sdk, args.sdk_root)
except ValueError as error:
    parser.error(str(error))
if actual_sdk != installed_sdk.resolve():
    args.sdk_root = actual_sdk
sysroot = str(actual_sdk)

app = ROOT / 'build' / platform / 'Workbench.app'
if app.exists():
    shutil.rmtree(app)
app.mkdir(parents=True, exist_ok=True)
shutil.copyfile(ROOT / 'LICENSE', app / 'Dylix-LICENSE.txt')
# 内置 SDK 只用于给 Theos 的 Toolchain/sdks 补一份 16.5（见上方 BundledToolchain 段），
# 不再往 App 里塞 SDK.zip：进程内编译已移除。
pinned_resources = json.loads((ROOT / 'Resources/DownloadResources.json').read_text())
pinned_sdk26 = next(row for row in pinned_resources if row['id'] == 'sdk26')
(app / 'SDK26Resource.plist').write_bytes(plistlib.dumps({'version': '26.0', 'sha256': pinned_sdk26['sha256']}))
resources = ['CompatibilityRules', 'ThirdPartyNotices', 'GitHelp', 'HelpArticles', 'Editor', 'GitDiff', 'RemoteWeb', 'Include', 'SampleProject', 'SampleObjectiveC', 'SampleMultiProject', 'FLEXProject', 'VendorFrameworks', 'Terminal']
if args.simulator:
    resources.append('SampleLogosGenerated')
    resources.append('SampleMultiObjectiveC')
# RemoteWeb / FLEXProject 体积大且改动少，仓库里以压缩包形式保存（Resources/BundledUIAssets.tar.gz），
# 构建时解到 build/assets 再按资源复制，避免仓库里几千个文件拖慢 checkout。
_assets_dir = ROOT / 'build' / 'assets'
_assets_tar = ROOT / 'Resources/BundledUIAssets.tar.gz'
if _assets_tar.is_file():
    if not (_assets_dir / 'Resources/RemoteWeb').is_dir():
        shutil.rmtree(_assets_dir, ignore_errors=True)
        _assets_dir.mkdir(parents=True, exist_ok=True)
        with tarfile.open(_assets_tar, 'r:gz') as _tf:
            _tf.extractall(_assets_dir)
_missing_res = []
for resource in resources:
    _src = ROOT / 'Resources' / resource
    if not _src.is_dir():
        _src = _assets_dir / 'Resources' / resource
    if not _src.is_dir():
        _missing_res.append(resource)
        continue
    shutil.copytree(_src, app / resource, dirs_exist_ok=True,
                    ignore=shutil.ignore_patterns('.git', '*.bundle', '*.dylib', '*.a', '*.o'))
if _missing_res:
    print('warn: 以下资源目录缺失，已跳过：' + ', '.join(_missing_res))
# 全内置的 Work1 工具链（Theos + OLLVM + 逆向工具 + SDK），由 CI 下载后放在 BundledToolchain/。
# 直接进 App 包，SPToolchainInstaller 会优先使用包内这份（不复制到 Documents）。
# 构建引擎随之走 Theos/make 新协议，不再回退进程内编译。
_bundled_tc = ROOT / 'BundledToolchain'
if _bundled_tc.is_dir() and any(_bundled_tc.iterdir()):
    _tc_dest = app / 'Toolchain'
    if _tc_dest.exists():
        shutil.rmtree(_tc_dest)
    _copy_started = time.time()
    _clone = subprocess.run(['cp', '-c', '-R', str(_bundled_tc), str(_tc_dest)],
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if _clone.returncode != 0:
        shutil.rmtree(_tc_dest, ignore_errors=True)
        shutil.copytree(_bundled_tc, _tc_dest, symlinks=True)
    print('Toolchain copy: %.1fs' % (time.time() - _copy_started))
    (_tc_dest / 'manifest.json').write_text(json.dumps({
        'builtAt': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()),
        'source': 'SparkTheosRuntimeV3',
    }, ensure_ascii=False))
    _sz = sum(f.stat().st_size for f in _bundled_tc.rglob('*') if f.is_file() and not f.is_symlink())
    # ---- Swift 工具链瘦身 ----
    # 原生产物约 1.2 GB（压缩后），整包会超过 GitHub Release 单文件 2 GB 上限。
    # 只保留「编译 iOS 目标」必需的部分：
    #   usr/bin          swiftc / swift-frontend / clang / ld …
    #   usr/lib/swift/host     编译器自身的运行时（@rpath 依赖在这里）
    #   usr/lib/swift/iphoneos 目标 stdlib（编译产物链接用）
    _swift = _tc_dest / 'swift-toolchain'
    if _swift.is_dir():
        _before = sum(f.stat().st_size for f in _swift.rglob('*') if f.is_file() and not f.is_symlink())
        for _rel in ('usr/lib/swift/macosx', 'usr/lib/swift/watchos', 'usr/lib/swift/tvos',
                     'usr/lib/swift/xros', 'usr/lib/swift/appletvsimulator',
                     'usr/lib/swift/watchsimulator', 'usr/lib/swift/maccatalyst',
                     'usr/lib/swift_static', 'usr/share', 'usr/lib/lldb',
                     'usr/lib/sourcekitdInProc.framework', 'usr/lib/libSourceKitdInProc.dylib',
                     'usr/lib/swift/linux', 'usr/lib/swift/android', 'usr/lib/swift/wasi'):
            _d = _swift / _rel
            if _d.exists():
                shutil.rmtree(_d, ignore_errors=True) if _d.is_dir() else _d.unlink(missing_ok=True)
        # 静态库 / 调试符号 / 文档：设备端链接用不到
        for _f in list(_swift.rglob('*.a')) + list(_swift.rglob('*.dSYM')):
            shutil.rmtree(_f, ignore_errors=True) if _f.is_dir() else _f.unlink(missing_ok=True)
        _after = sum(f.stat().st_size for f in _swift.rglob('*') if f.is_file() and not f.is_symlink())
        print('Swift toolchain pruned: %.0f MB -> %.0f MB' % (_before/1048576.0, _after/1048576.0))

    print('Bundled toolchain: %d files, %.1f MB (swiftc=%s)' % (
        sum(1 for _ in _tc_dest.rglob('*')), _sz / 1048576.0,
        'yes' if (_tc_dest / 'swift-toolchain/usr/bin/swiftc').exists() else 'no'))
    # Theos 需要 $THEOS/sdks 下有真实 SDK。运行时包没带时，用仓库里的 16.5 SDK 补上，
    # 保证「全内置」在离线环境也能直接 make。
    _sdks = _tc_dest / 'sdks'
    if not any(_sdks.glob('iPhoneOS*.sdk')):
        _sdks.mkdir(parents=True, exist_ok=True)
        with tarfile.open(ROOT / 'Resources/SDK16.5.tar.gz', 'r:gz') as _tf:
            _tf.extractall(_sdks)
        _inner = list(_sdks.glob('iPhoneOS*.sdk'))
        if len(_inner) == 1 and _inner[0].parent != _sdks:
            for _child in _inner[0].iterdir():
                shutil.move(str(_child), str(_sdks / _child.name))
            _inner[0].rmdir()
        print('Bundled SDK: %s' % ', '.join(p.name for p in _sdks.glob('iPhoneOS*.sdk')))

# Alpine userspace and signed offline developer kit used by the embedded runtime.
ish_rootfs = ROOT / 'Resources' / 'iSH'
if ish_rootfs.exists():
    for stem, helper in [('developer-tools','fetch_ish_packages.py'),('reverse-tools','fetch_reverse_tools.py')]:
        kit=ish_rootfs/(stem+'.tar');index=ish_rootfs/(stem+'.json')
        # Optional tool archives are downloaded after installation; validate local copies when present.
        if kit.is_file():
            manifest=json.loads(index.read_text())
            if manifest.get('architecture')!='aarch64' or hashlib.sha256(kit.read_bytes()).hexdigest()!=manifest.get('sha256'):
                raise SystemExit('Offline '+stem+' manifest/hash mismatch')
    shutil.copytree(ish_rootfs, app / 'iSH', dirs_exist_ok=True,
                    ignore=shutil.ignore_patterns('developer-tools.tar', 'reverse-tools.tar', 'GuestTools'))
from prepare_download_resources import prepare as prepare_optional_resources
(app / 'DownloadResources.json').write_text(json.dumps(prepare_optional_resources(), ensure_ascii=False, indent=2))
# FLEX 插件是可选资源：仓库精简后可能不随源码分发，
# 缺失时跳过而不是中断整个构建（App 本身不依赖它启动）。
flex_source = ROOT / 'Resources/FLEXPlugin'
if (flex_source / 'manifest.json').is_file():
    flex_manifest = json.loads((flex_source / 'manifest.json').read_text(encoding='utf-8'))
    flex_dest = app / 'FLEXPlugin'
    flex_dest.mkdir(exist_ok=True)
    for entry in flex_manifest['files'].values():
        source = flex_source / entry['name']
        if source.name != entry['name'] or hashlib.sha256(source.read_bytes()).hexdigest() != entry['sha256']:
            raise SystemExit('Bundled FLEX package is missing or does not match manifest: ' + str(source))
        shutil.copy2(source, flex_dest / source.name)
    shutil.copy2(flex_source / 'manifest.json', flex_dest / 'manifest.json')
else:
    print('warn: Resources/FLEXPlugin 缺失，跳过 FLEX 插件打包')
if args.profile:
    shutil.copy2(args.profile, app / 'embedded.mobileprovision')
# Precompressed offline editor assets reduce LAN transfer latency.
for asset in (app / 'RemoteWeb' / 'monaco').rglob('*'):
    if asset.suffix in ('.js', '.css') and asset.stat().st_size > 1024:
        asset.with_name(asset.name + '.gz').write_bytes(gzip.compress(asset.read_bytes(), compresslevel=6, mtime=0))

info = {
    'CFBundleExecutable': 'Workbench', 'CFBundleIdentifier': args.bundle_id,
    'CFBundleName': 'Workbench', 'CFBundleDisplayName': 'Workbench',
    'CFBundleDevelopmentRegion': 'zh-Hans', 'CFBundleLocalizations': ['zh-Hans', 'en'],
    'NSCameraUsageDescription': '拍摄照片用于项目文件、截图记录与问题反馈。', 'CFBundlePackageType': 'APPL', 'CFBundleShortVersionString': '1.4.61', 'CFBundleVersion': '366', 'WorkbenchEdition': 'opensource',
    'CFBundleDocumentTypes': [{'CFBundleTypeName':'Workbench Files','CFBundleTypeRole':'Editor','LSHandlerRank':'Alternate','LSItemContentTypes':['public.data','public.archive','public.source-code']}],
    'CFBundleURLTypes': [{'CFBundleURLName':'Workbench Incoming','CFBundleURLSchemes':['workbench', 'workbench']}],
    'BGTaskSchedulerPermittedIdentifiers': ['com.HuQing.Workbench.ai.processing'],
    # 工具链里有 600+ 个嵌套二进制，TrollStore 安装时逐个做 CoreTrust bypass 会失败（返回 185）。
    # CI 里用 ChOma 的 ct_bypass 预先处理完，并声明 TSPreAppliedExploitType，
    # TrollStore 就会走 fast path，安装时只解包、不再逐文件签名。
    **({'TSPreAppliedExploitType': 2} if (os.environ.get('WB_LDID') and os.environ.get('WB_CT_BYPASS')) else {}),
    'UIBackgroundModes': ['processing', 'audio'],
    'UIApplicationSceneManifest': {
        'UIApplicationSupportsMultipleScenes': False,
        'UISceneConfigurations': {
            'UIWindowSceneSessionRoleApplication': [{
                'UISceneConfigurationName': 'Workbench',
                'UISceneClassName': 'UIWindowScene',
                'UISceneDelegateClassName': 'WorkbenchSceneDelegate',
            }],
        },
    },
    'MinimumOSVersion': '15.0', 'UIDeviceFamily': [1, 2],
    'NSAppTransportSecurity': {'NSAllowsArbitraryLoads': True},
    'NSLocalNetworkUsageDescription': '开启局域网远程工作台时，允许同一 Wi-Fi 中经你配对的设备访问。',
    'UILaunchScreen': {}, 'UIFileSharingEnabled': True, 'LSSupportsOpeningDocumentsInPlace': True,
    'UISupportedInterfaceOrientations': ['UIInterfaceOrientationPortrait', 'UIInterfaceOrientationLandscapeLeft', 'UIInterfaceOrientationLandscapeRight'],
    'CFBundleSupportedPlatforms': ['iPhoneSimulator' if args.simulator else 'iPhoneOS'],
}
icon_info = ROOT / 'build' / platform / 'icons-info.plist'
asset_result = subprocess.run(['xcrun', 'actool', '--compile', str(app), '--platform', sdk,
                '--minimum-deployment-target', '15.0', '--app-icon', 'AppIcon',
                '--target-device', 'iphone', '--target-device', 'ipad',
                '--output-partial-info-plist', str(icon_info),
                str(ROOT / 'Resources/Assets.xcassets')])
if asset_result.returncode:
    previous_ipa = ROOT / 'build' / f"Workbench-1.0.5-build141-unsigned.ipa"
    catalog = ROOT / 'Resources/Assets.xcassets'
    newest_asset = max((p.stat().st_mtime for p in catalog.rglob('*') if p.is_file()), default=0)
    if not previous_ipa.exists() or previous_ipa.stat().st_mtime < newest_asset or not icon_info.exists():
        raise SystemExit('Asset catalog compilation failed and no current packaged assets are available')
    with zipfile.ZipFile(previous_ipa) as previous:
        (app / 'Assets.car').write_bytes(previous.read('Payload/Workbench.app/Assets.car'))
    print('actool failed; reused unchanged Assets.car from the previous IPA', flush=True)
info.update(plistlib.loads(icon_info.read_bytes()))
(app / 'Info.plist').write_bytes(plistlib.dumps(info))
if args.simulator:
    # Disposable ARM64 fixture is data only, used by offline AI tool regression.
    fixture = ROOT / 'build' / 'classdump-fixture.dylib'
    subprocess.run(['xcrun', '--sdk', 'iphoneos', 'clang', '-arch', 'arm64', '-miphoneos-version-min=15.0', '-fobjc-arc', '-dynamiclib', '-Wl,-no_objc_category_merging', '-framework', 'Foundation', str(ROOT / 'tests/TFClassDumpFixture.m'), '-o', str(fixture)], check=True)
    with zipfile.ZipFile(app / 'AIClassDumpFixture.ipa', 'w', zipfile.ZIP_DEFLATED) as archive:
        archive.write(fixture, 'Payload/Fixture.app/Fixture')
sdk_version = sdk_settings['Version']
if args.sdk_root and sdk not in sdk_settings.get('SupportedTargets', {}):
    parser.error('SDK platform does not match build target: ' + sdk)
info['DTSDKName'] = sdk + sdk_version
info['DTPlatformVersion'] = sdk_version
(app / 'Info.plist').write_bytes(plistlib.dumps(info))
print('Build SDK: ' + sysroot + ' (' + sdk_version + ')', flush=True)
gitlib = ROOT / 'build' / ('git-' + platform) / 'libgit2.a'
if not gitlib.exists():
    subprocess.run(['python3', str(ROOT / 'scripts/build_git.py'), '--platform', platform], check=True)
classdumplib = ROOT / 'build' / ('classdump-' + platform) / 'libworkbench_classdump.a'
subprocess.run(['python3', str(ROOT / 'scripts/build_classdump.py'), '--platform', platform], check=True)
cmd = ['xcrun', '--sdk', sdk, 'clang', '-arch', arch, '-isysroot', sysroot,
       '-mios-simulator-version-min=15.0' if args.simulator else '-miphoneos-version-min=15.0',
       '-fobjc-arc', '-fmodules', '-DNS_BLOCK_ASSERTIONS=1', '-framework', 'Network', '-framework', 'CoreImage', '-I' + str(ROOT / 'Vendor/libgit2/include'), '-weak_framework', 'BackgroundTasks', '-framework', 'AVFoundation', '-framework', 'UserNotifications', '-framework', 'AuthenticationServices', '-framework', 'Security', '-framework', 'CoreFoundation', '-liconv', '-framework', 'UIKit', '-framework', 'CoreGraphics', '-framework', 'QuartzCore', '-framework', 'Foundation', '-framework', 'UniformTypeIdentifiers', '-framework', 'WebKit', '-framework', 'JavaScriptCore', '-larchive',
       str(ROOT / 'App/main.m'), str(ROOT / 'App/RuntimeDiagnostics.m'), str(ROOT / 'App/WorkbenchHealth.m'), str(ROOT / 'App/WBTheosToolsController.m'), str(ROOT / 'App/WBToolsController.m'), str(ROOT / 'App/WBReverseController.m'), str(ROOT / 'App/WBRemoteController.m'), str(ROOT / 'App/SPJIT.m'), str(ROOT / 'App/SPJITService.m'), str(ROOT / 'App/SPRemoteServer.m'), str(ROOT / 'App/SPCompat.m'), str(ROOT / 'App/SPModels.m'), str(ROOT / 'App/SPSession.m'), str(ROOT / 'App/SPAOJIT.m'), str(ROOT / 'App/SPStore.m'), str(ROOT / 'App/SPOutputNaming.m'), str(ROOT / 'App/SPToolchain.m'), str(ROOT / 'App/SPToolchainInstaller.m'), str(ROOT / 'App/SPToolchainDownloader.m'), str(ROOT / 'App/SPProcessGuard.m'), str(ROOT / 'App/SPNetworkMonitor.m'), str(ROOT / 'App/SPBuilder.m'), str(ROOT / 'App/SPIShell.m'), str(ROOT / 'App/SPTrollStoreFix.m'), str(ROOT / 'App/WBCloudBuild.m'), str(ROOT / 'App/WBBuildCheck.m'), str(ROOT / 'App/WBWorkbenchController.m'), str(ROOT / 'App/ArchiveImport.m'), str(ROOT / 'App/TheosMakefile.m'), str(ROOT / 'App/DebPackage.m'), str(ROOT / 'App/OutputNaming.m'), str(ROOT / 'App/CompatibilityRepair.m'), str(ROOT / 'App/Studio.m'), str(ROOT / 'App/StorageSpace.m'), str(ROOT / 'App/ProjectSafety.m'), str(ROOT / 'App/ProjectTrash.m'), str(ROOT / 'App/GlassSupport.m'), str(ROOT / 'App/GitService.m'), str(ROOT / 'App/GitUI.m'), str(ROOT / 'App/GitHubRepositories.m'), str(ROOT / 'App/GitPATGuide.m'), str(ROOT / 'App/LinkSupport.m'), str(ROOT / 'App/HelpArticle.m'), str(ROOT / 'App/GitAutomation.m'), str(ROOT / 'App/GitDiffView.m'), str(gitlib), str(ROOT / 'Vendor/MBProgressHUD/MBProgressHUD.m'), '-o', str(app / 'Workbench')]
# iSH host objects are ARM64 only; never link macOS or device archives into a simulator.
ish_enabled = arch == 'arm64'
if ish_enabled:
    ish_dir = ROOT / 'build/ish' / platform
    manifest_path = ish_dir / 'manifest.json'
    from build_ish import source_digest
    cached = json.loads(manifest_path.read_text()) if manifest_path.exists() else {}
    if cached.get('sourceDigest') != source_digest():
        # iSH 沙盒是可选能力：需要 LLVM 的 ld.lld 链接 guest ELF。
        # CI runner 上没有该工具时，整体构建不应该因此失败 ——
        # App 主体（编译、Git、逆向、类导出）都不依赖它。
        try:
            subprocess.run(['python3', str(ROOT / 'scripts/build_ish.py'), '--platform', platform], check=True)
        except subprocess.CalledProcessError as _ish_err:
            print('warn: iSH 沙盒构建失败（缺 ld.lld？），跳过该组件：%s' % _ish_err)
            print('warn: App 仍可正常使用，但「终端」功能会提示沙盒未就绪')
    # iSH 构建可能整体降级：manifest 不存在时不要硬链接 iSH 库，
    # 也不要拷贝 runtime-manifest.json —— 之前这里直接 copy 会抛
    # FileNotFoundError 把整个构建打断（终端功能本该是可选的）。
    manifest = json.loads(manifest_path.read_text()) if manifest_path.exists() else {}
    if not manifest:
        print('warn: iSH manifest 缺失，本次构建不含终端沙盒（-DWORKBENCH_HAS_ISH=0）')
        cmd.append('-DWORKBENCH_HAS_ISH=0')
    else:
        if (manifest.get('platform') != sdk or manifest.get('architecture') != arch or manifest.get('jit') is not False):
            raise SystemExit('iSH platform/architecture manifest does not match app target')
        for name, digest in (manifest.get('libraries') or {}).items():
            library = ish_dir / name
            if hashlib.sha256(library.read_bytes()).hexdigest() != digest:
                raise SystemExit('iSH library digest mismatch: ' + name)
            cmd.append(str(library))
        cmd.extend(['-DWORKBENCH_HAS_ISH=1', '-I' + str(ROOT / 'Vendor/iSH'), '-I' + str(ish_dir / 'meson'), '-lsqlite3', '-lresolv'])
        for name, dest in [('LICENSE.md', 'iSH-LICENSE.md'),
                           ('LICENSE.IOS', 'iSH-LICENSE.IOS'),
                           ('DYLIX-NOTICE.md', 'iSH-NOTICE.md')]:
            source = ROOT / 'Vendor/iSH' / name
            if source.is_file():
                shutil.copy2(source, app / dest)
        shutil.copy2(manifest_path, app / 'iSH/runtime-manifest.json')
else:
    cmd.append('-DWORKBENCH_HAS_ISH=0')
cmd.extend(str(p) for p in sorted((ROOT / 'App/Runtime').rglob('*.m')))
if args.simulator:
    for regression in ['Integration165IOSRegression.m', 'AgentIOSRegression.m', 'ToolRegistryIOSRegression.m']:
        source = ROOT / 'tests' / regression
        if source.exists():
            cmd.append(str(source))
            if regression == 'Integration165IOSRegression.m':
                cmd.append('-DWORKBENCH_HAS_INTEGRATION165=1')
cmd.extend(str(p) for p in sorted((ROOT / 'App/Remote').glob('*.m')))
cmd.append(str(ROOT / 'App/SDKResources.m'))
cmd.extend(str(p) for p in sorted((ROOT / 'App/Incoming').glob('*.m')))
cmd.extend([str(classdumplib), '-framework', 'PhotosUI', '-framework', 'ImageIO'])
if args.sdk_root:
    # Xcode 16's module loader predates DarwinFoundation's SDK 26 module map.
    # Textual public headers work with this Objective-C app without SDK edits.
    cmd[cmd.index('-fmodules')] = '-fno-modules'
    subframeworks = pathlib.Path(sysroot) / 'System/Library/SubFrameworks'
    if subframeworks.exists():
        cmd.extend(['-F' + str(subframeworks)])
if args.simulator:
    # Simulator Security reads simulated iOS entitlements from this Mach-O section.
    # Keep the host macOS ad-hoc code signature free of restricted entitlements.
    simulated = ROOT / 'build' / 'simulator' / 'simulated-entitlements.plist'
    simulated.write_bytes(plistlib.dumps({
        'application-identifier': 'TMCLOCAL01.' + args.bundle_id,
        'keychain-access-groups': ['TMCLOCAL01.' + args.bundle_id],
    }))
    cmd.extend(['-Xlinker', '-sectcreate', '-Xlinker', '__TEXT', '-Xlinker', '__entitlements', '-Xlinker', str(simulated)])
subprocess.run(cmd, check=True)
# JIT 授权 helper：iOS 不允许进程同步调试自己，必须由独立进程对主 App
# 做 PT_ATTACHEXC / PT_DETACH（TrollStore RootHelper 同款）。源码见 Native/jitd。
# 缺失时不影响构建：SPJIT 会退回主进程 mmap 探测。
_jit_src = ROOT / 'Native/jitd/spark-jitd.c'
if _jit_src.is_file():
    _bin = app / 'bin'
    _bin.mkdir(parents=True, exist_ok=True)
    _helper = _bin / 'spark-jitd'
    subprocess.run(['xcrun', '--sdk', sdk, 'clang', '-arch', arch, '-isysroot', sysroot,
                    '-mios-simulator-version-min=15.0' if args.simulator else '-miphoneos-version-min=15.0',
                    '-O2', '-Wall', '-Wno-unused-result', str(_jit_src), '-o', str(_helper)], check=True)
    _helper.chmod(0o755)
    _helper_flags=[]
    if not args.simulator and APP_ENTITLEMENTS.is_file():
        _helper_flags=['--entitlements',str(_resolve_entitlements())]
    subprocess.run(['codesign', '--force', '--sign', args.identity, *_helper_flags, str(_helper)], check=True)
    print('JIT helper: ' + str(_helper))

# 包内 ldid：工具链展开到 Documents 后，里面的二进制带着 CI 打的 ad-hoc 签名，
# 在设备上不一定能 exec（errno 85 EBADEXEC）。TrollStore 安装时会给**整个 bundle**
# 用 ldid 重新签名，所以把 ldid 本身放进 app/bin/ldid 就能拿到一个「一定能跑」的签名器，
# 首启展开后再用它给工具链补签 —— 否则就是「ldid 跑不起来 → 谁也签不了」的鸡生蛋。
_ldid_candidates = [
    app / 'bin' / 'ldid',
    app / 'Toolchain' / 'helpers' / 'ldid',
    app / 'Toolchain' / 'theos-root' / 'usr' / 'bin' / 'ldid',
    app / 'Toolchain' / 'usr' / 'bin' / 'ldid',
]
_ldid_src = next((p for p in _ldid_candidates[1:] if p.is_file()), None)
if _ldid_src is not None:
    _ldid_dst = app / 'bin' / 'ldid'
    _ldid_dst.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(_ldid_src, _ldid_dst)
    _ldid_dst.chmod(0o755)
    # 不在这里签名：上游 ldid 是 ldid 自己签的，TrollStore 的 `ldid -s` 遇到它会命中
    # sputn 断言（安装返回 175）。下一步 strip_macho_signatures 会把它清成未签名，
    # 由 TrollStore 安装时统一签。
    print('Bundled ldid: ' + str(_ldid_dst) + ' (%.1f MB)' % (_ldid_dst.stat().st_size / 1048576.0))
else:
    print('warn: BundledToolchain 里没有 ldid，工具链解包后无法补签')
# Share Extension passes copied files through an explicitly entitled App Group.
# Re-signing must preserve matching group rights in both provisioning profiles.
share = app / 'PlugIns/WorkbenchShare.appex'
share.mkdir(parents=True, exist_ok=True)
share_info = {
 'CFBundleExecutable':'WorkbenchShare','CFBundleIdentifier':args.bundle_id + '.share',
 'CFBundleName':'WorkbenchShare','CFBundleDisplayName':'Workbench','CFBundlePackageType':'XPC!',
 'CFBundleShortVersionString':'1.2.0','CFBundleVersion':info['CFBundleVersion'],
 'MinimumOSVersion':'15.0','UIDeviceFamily':[1,2],
 'CFBundleSupportedPlatforms':info['CFBundleSupportedPlatforms'],
 'DTSDKName':info['DTSDKName'],'DTPlatformVersion':info['DTPlatformVersion'],
 'NSExtension':{'NSExtensionPointIdentifier':'com.apple.share-services',
 'NSExtensionPrincipalClass':'ShareViewController',
 'NSExtensionAttributes':{'NSExtensionActivationRule':{'NSExtensionActivationSupportsFileWithMaxCount':20}}},
}
(share / 'Info.plist').write_bytes(plistlib.dumps(share_info))
share_cmd=['xcrun','--sdk',sdk,'clang','-arch',arch,'-isysroot',sysroot,
 '-mios-simulator-version-min=15.0' if args.simulator else '-miphoneos-version-min=15.0',
 '-fobjc-arc','-fapplication-extension','-framework','UIKit','-framework','Foundation','-framework','UniformTypeIdentifiers',
 '-Wl,-e,_NSExtensionMain',str(ROOT / 'ShareExtension/ShareViewController.m'),str(ROOT / 'ShareExtension/TFShareLauncher.m'),str(ROOT / 'ShareExtension/TFShareFileProvider.m'),str(ROOT / 'ShareExtension/TFShareFolderArchive.m'),'-larchive',str(ROOT / 'App/Incoming/TFShareTransfer.m'),str(ROOT / 'App/Incoming/TFShareGroups.m'),'-o',str(share / 'WorkbenchShare')]
if args.sdk_root:
    share_cmd.append('-F' + str(pathlib.Path(sysroot) / 'System/Library/SubFrameworks'))
if args.share_profile:
    shutil.copy2(args.share_profile, share / 'embedded.mobileprovision')
subprocess.run(share_cmd,check=True)
share_entitlements=ROOT / 'build' / platform / 'share-entitlements.plist'
# 没有描述文件（TrollStore 构建）时，共享扩展的 app group 必须和主程序一致，
# 否则扩展无法访问共享容器。统一用 --bundle-id 派生，不再写死 dylix 时代的域名。
_share_group = 'group.' + args.bundle_id
share_entitlements.write_bytes(plistlib.dumps(profile_rights[1] if profile_rights else {'com.apple.security.application-groups': [_share_group]}))
sign_flags=[] if args.simulator else ['--entitlements',str(share_entitlements)]
subprocess.run(['codesign','--force','--sign',args.identity,*sign_flags,str(share)],check=True)
main_sign_flags=sign_flags
if profile_rights:
    main_rights=ROOT / 'build' / platform / 'main-entitlements.plist'
    main_rights.write_bytes(plistlib.dumps(profile_rights[0]))
    main_sign_flags=['--entitlements',str(main_rights)]
elif not args.simulator and APP_ENTITLEMENTS.is_file():
    # 无描述文件的 TrollStore 构建：必须带平台权限，否则装好后没有 root/persona，
    # 工具链子进程与 JIT 都会失败（Work1 同款 entitlements）。
    main_sign_flags=['--entitlements',str(_resolve_entitlements())]
def _fat_archive(path):
    """fat 归档（例如 SDK 的 libc++experimental.a）会让 ldid 报 Unknown header magic。"""
    try:
        with open(path, 'rb') as handle:
            head = handle.read(8)
            if len(head) < 8:
                return False
            magic = int.from_bytes(head[:4], 'big')
            if magic not in (0xCAFEBABE, 0xBEBAFECA):
                return False
            count = int.from_bytes(head[4:8], 'big')
            if not 0 < count <= 64:
                return False
            offset = int.from_bytes(head[16:20], 'big')
            handle.seek(offset)
            slice_magic = handle.read(4)
    except OSError:
        return False
    return slice_magic not in (b'\xcf\xfa\xed\xfe', b'\xce\xfa\xed\xfe',
                               b'\xfe\xed\xfa\xcf', b'\xfe\xed\xfa\xce')



def _macho_filetype(path):
    """返回单架构 Mach-O 的 filetype；fat/非 Mach-O 返回 None。"""
    try:
        with open(path, 'rb') as handle:
            head = handle.read(16)
    except OSError:
        return None
    if len(head) < 16:
        return None
    if head[:4] in (b'\xcf\xfa\xed\xfe', b'\xce\xfa\xed\xfe'):
        return int.from_bytes(head[12:16], 'little')
    if head[:4] in (b'\xfe\xed\xfa\xcf', b'\xfe\xed\xfa\xce'):
        return int.from_bytes(head[12:16], 'big')
    return None


# TrollStore 用 `ldid -s` 递归签名整个 bundle；遇到 MH_OBJECT / MH_DSYM 这类
# 非可执行 Mach-O 会直接报 “Unsupported Mach-O type” 并整包失败。
# 这里在打包前把它们清掉（都是构建中间产物 / 调试符号，运行时不需要）。
_SIGNABLE_FILETYPES = {2, 6, 8}  # MH_EXECUTE / MH_DYLIB / MH_BUNDLE


def _purge_unsupported_macho(base):
    removed = 0
    for path in sorted(base.rglob('*')):
        if path.is_symlink() or not path.is_file():
            continue
        if path.suffix in ('.o', '.d'):
            path.unlink()
            removed += 1
            continue
        filetype = _macho_filetype(path)
        if filetype is not None and filetype not in _SIGNABLE_FILETYPES:
            path.unlink()
            removed += 1
    for d in sorted(base.rglob('*.dSYM'), reverse=True):
        if d.is_dir():
            shutil.rmtree(d, ignore_errors=True)
            removed += 1
    if removed:
        print('purged unsignable Mach-O: %d' % removed)


def _defat_archives(base):
    thinned = dropped = 0
    for path in base.rglob('*'):
        if not path.is_file() or path.is_symlink() or not _fat_archive(path):
            continue
        temp = path.with_name(path.name + '.thin')
        result = subprocess.run(['xcrun', 'lipo', '-thin', 'arm64', str(path), '-output', str(temp)],
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if result.returncode == 0 and temp.exists():
            os.replace(temp, path)
            thinned += 1
        else:
            temp.unlink(missing_ok=True)
            path.unlink(missing_ok=True)
            dropped += 1
    print('fat archives: thinned=%d dropped=%d' % (thinned, dropped))


def _macho(path):
    try:
        with open(path, 'rb') as handle:
            magic = handle.read(4)
    except OSError:
        return False
    return magic in (b'\xcf\xfa\xed\xfe', b'\xfe\xed\xfa\xcf', b'\xca\xfe\xba\xbe', b'\xbe\xba\xfe\xca')

if not args.simulator:
    # TrollStore 安装时对**整个 bundle** 执行 `ldid -s`。只要包内还有任何一个
    # Mach-O 保留着构建机上打的 ad-hoc 签名，ldid 在扩容 LC_CODE_SIGNATURE 时
    # 就会命中 ldid.cpp(529) `stream.sputn(...) == writ` 断言，安装直接返回 175。
    #
    # 以前这里只处理 app/Toolchain，于是 Resources/VendorFrameworks、
    # Resources/FLEXPlugin/*.dylib、iSH/Terminal 等预编译二进制仍带签名，
    # 装包必然失败（日志里 WorkbenchShare 和 Workbench 都能签过，
    # 一到 `ldid -s <bundle>` 就 assert）。
    _sign_started = time.time()
    _purge_unsupported_macho(app / 'Toolchain')
    _defat_archives(app / 'Toolchain')

    # 工具链留在 bundle 里，**不再预先 ad-hoc 签名**：紧接着的
    # strip_macho_signatures 会把整个 app 目录里的 LC_CODE_SIGNATURE 截掉
    # （否则 TrollStore 安装时 ldid 扩容签名区会命中 sputt 断言，返回 175），
    # 先签再剥纯属白跑 656 个文件、多花一两分钟。签名统一交给
    # TrollStore 在安装时对 bundle 执行。
    #
    # 为什么不再打包成 Toolchain.tar.gz（1.4.35–1.4.50 的做法）：
    # 设备实测解包到 Documents 的二进制即使补了 ad-hoc 签名，
    # posix_spawn 仍返回 85 (Bad executable)；只有随 bundle 在安装时
    # 被签名的那批能执行。
    #
    # 设备实测：解包到 Documents 的二进制即使补了 ad-hoc 签名，posix_spawn 仍然返回
    # 85 (EBADEXEC) —— iOS 不允许从数据容器执行这种二进制。只有随 app bundle 一起
    # 被 TrollStore 安装时签名的二进制能跑（1.4.34 及更早的平铺布局验证过）。
    # 代价是 IPA 从 ~585MB 回到 ~1.05GB、安装时 TrollStore 要多签 656 个文件，
    # 但那是唯一能真正编译的方式。
    _tc_dir = app / 'Toolchain'
    if _tc_dir.is_dir():
        (app / 'Toolchain.version').write_text(time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()))
        _tc_mb = sum(f.stat().st_size for f in _tc_dir.rglob('*') if f.is_file() and not f.is_symlink()) / 1048576.0
        print('Toolchain kept in bundle: %.1f MB' % _tc_mb)
    # 关键：`codesign --remove-signature` 对「由 ldid 签过的」二进制会静默失败，
    # 这些文件随后会让 TrollStore 的 `ldid -s` 命中 sputn 断言（返回 175）。
    # 所以直接按 Mach-O 结构截断 LC_CODE_SIGNATURE（thin + fat 都支持）。
    _strip = ROOT / 'scripts' / 'strip_macho_signatures.py'
    # 这三个稍后由 codesign 重新签名，先跳过（否则截断后 codesign 可能报错）
    _excl = [str(app / 'bin' / 'spark-jitd'),
             str(share / 'WorkbenchShare'),
             str(app / ('Workbench'))]
    _r = subprocess.run([sys.executable, str(_strip), str(app)] + [e for e in _excl if os.path.exists(e)],
                        capture_output=True, text=True)
    print(_r.stdout.strip() or _r.stderr.strip() or 'strip_macho_signatures: 无输出')
    print('Mach-O unsigned (whole bundle) in %.1fs' % (time.time() - _sign_started))

    # ---- Theos 的 vendor 目录 ----
    # rules.mk 会检查 `$(THEOS)/vendor/include/.git` 和 `vendor/lib/.git` 是否存在，
    # 缺了就直接报「vendor/include and/or vendor/lib directories are missing」
    # （我们解包出来的运行时没有这两个子模块的 .git 标记）。
    for _rel in ('theos-full', 'theos', 'theos-root/theos'):
        _src = app / 'Toolchain' / _rel
        if not (_src / 'makefiles/common.mk').is_file():
            continue
        for _sub in ('include', 'lib'):
            _d = _src / 'vendor' / _sub
            _d.mkdir(parents=True, exist_ok=True)
            # 已有的 .git（可能是目录/真实子模块）别动，只补缺失的
            _mark = _d / '.git'
            if not _mark.exists():
                _mark.write_text('')

    # ---- 可执行位 / 缺失的 helpers ----
    # theos-full/bin 里的脚本（logos.pl / dm.pl…）解包后是 0644，make 直接 exec 会
    # Permission denied（诊断里 logos.pl exec=0 就是这个）。
    for _rel in ('helpers', 'theos-full/bin', 'theos-root/usr/bin', 'ollvm/bin',
                 'reverse/bin', 'bin-lld', 'ios-tools/usr/bin', 'swift-toolchain/usr/bin'):
        _d = app / 'Toolchain' / _rel
        if not _d.is_dir():
            continue
        for _f in _d.iterdir():
            if _f.is_file() and not _f.is_symlink():
                os.chmod(_f, 0o755)
    # helpers/perl：Theos 的脚本常按 helpers/perl 找解释器，包里没有就补软链（指向真实 perl）
    _hp = app / 'Toolchain/helpers/perl'
    if not _hp.exists():
        _perl = app / 'Toolchain/theos-root/usr/bin/perl'
        if _perl.exists():
            try:
                os.symlink('../theos-root/usr/bin/perl', _hp)
                print('helpers/perl -> theos-root/usr/bin/perl')
            except OSError:
                pass

    # ---- 签名 ----
    #
    # 两台机器：
    #   A. CI 装了 ldid + ChOma ct_bypass（WB_LDID / WB_CT_BYPASS）：
    #      在这里把整包做成「TrollStore 预签名」——每个 Mach-O 都带上 CoreTrust
    #      CMS 签名，Info.plist 里声明 TSPreAppliedExploitType=2。设备安装时
    #      TrollStore 走 fast path，只解包、不再逐文件 ldid/ct_bypass。
    #      （1.4.55 实测：安装卡在 TrollStore 对 Toolchain/ollvm/bin/clang 的
    #        bypass，返回 185，整包装不上。）
    #   B. 没有工具链：退回 macOS codesign，设备端由 TrollStore 重新签名。
    _ldid = os.environ.get('WB_LDID')
    _ctb = os.environ.get('WB_CT_BYPASS')
    _preapplied = False
    if _ldid and _ctb and pathlib.Path(_ldid).is_file() and pathlib.Path(_ctb).is_file():
        print('--- CoreTrust 预签名（ldid + ct_bypass）---', flush=True)
        ent = ROOT / 'entitlements.plist'
        # 1) 整包签名（结构 + CodeResources）。
        subprocess.run([_ldid, '-s', str(app)], check=True)
        _targets = [q for q in sorted(app.rglob('*'))
                    if q.is_file() and not q.is_symlink() and _macho(q)]
        # 2) **每个** Mach-O 都带上 entitlements。
        #    实测（1.4.56 诊断）：helpers/bash 只有 ad-hoc 签名、没有 entitlements 时，
        #    posix_spawn 能起，但内核随即 SIGKILL（rc=137）—— exec 要求二进制本身
        #    带 platform-application / no-sandbox 这类平台权限。TrollStore 自己的
        #    trollstorehelper 也是用 entitlements.plist 签的。
        for _q in _targets:
            subprocess.run([_ldid, '-S' + str(ent), str(_q)], check=True)
        # 3) 逐个 Mach-O 应用 CoreTrust 绕过
        print('ct_bypass: %d 个 Mach-O' % len(_targets), flush=True)
        _fails = []
        for _i, _q in enumerate(_targets):
            _r = subprocess.run([_ctb, '-i', str(_q), '-r'], capture_output=True, text=True)
            if _r.returncode != 0:
                _fails.append(_q)
                print('!! bypass 失败：%s' % _q.relative_to(app))
                print((_r.stdout or '')[-600:])
        if _fails:
            raise SystemExit('CoreTrust 预签名失败 %d 个（见上）' % len(_fails))
        # 4) 验收：主程序的 entitlements 不能丢（丢了就起不来 / 没有平台权限）
        _e = subprocess.run([_ldid, '-e', str(app / 'Workbench')], capture_output=True, text=True)
        _ent_text = _e.stdout or ''
        for _need in ('platform-application', 'no-sandbox', 'get-task-allow'):
            if _need not in _ent_text:
                raise SystemExit('主程序 entitlements 缺少 %s（ldid -S 被覆盖？）' % _need)
        print('主程序 entitlements 正常（%d 字节）' % len(_ent_text), flush=True)
        _preapplied = True
        print('CoreTrust 预签名完成', flush=True)
    else:
        # 剥离后重新签名需要携带 entitlements 的两个嵌套组件（主程序在下面统一签）。
        if '_helper' in globals() and pathlib.Path(_helper).is_file():
            subprocess.run(['codesign','--force','--sign',args.identity,*_helper_flags,str(_helper)],check=True)
        if share.is_dir():
            subprocess.run(['codesign','--force','--sign',args.identity,*sign_flags,str(share)],check=True)
if not globals().get('_preapplied'):
    subprocess.run(['codesign','--force','--sign',args.identity,*main_sign_flags,str(app)],check=True)
def _normalize_mtimes(base):
    """zip 不支持 1980 之前的时间戳；内置运行时有 epoch 0 的文件，统一改成当前时间。"""
    import time as _time
    floor = 315532800  # 1980-01-01
    now = _time.time()
    fixed = 0
    for path in base.rglob('*'):
        try:
            st = path.lstat()
        except OSError:
            continue
        if st.st_mtime < floor:
            try:
                os.utime(path, (now, now), follow_symlinks=False)
                fixed += 1
            except OSError:
                pass
    if fixed:
        print('mtime normalized: %d' % fixed)


if not args.simulator:
    _normalize_mtimes(app)
    package_kind = 'signed' if profile_rights else 'unsigned'
    ipa = ROOT / 'build' / f"Workbench-{info['CFBundleShortVersionString']}-build{info['CFBundleVersion']}-opensource-{package_kind}.ipa"
    with zipfile.ZipFile(ipa, 'w', zipfile.ZIP_DEFLATED) as out:
        for path in app.rglob('*'):
            if path.is_file(): out.write(path, pathlib.Path('Payload') / app.name / path.relative_to(app))
    print('IPA: %.1f MB, %d files' % (ipa.stat().st_size / 1048576.0, sum(1 for _ in app.rglob('*') if _.is_file())))
    print(ipa)
else:
    print(app)
