#import "SDKResources.h"
#import "SPToolchainInstaller.h"
#import "ArchiveImport.h"
#import <CommonCrypto/CommonDigest.h>

// SDK 位置随工具链布局变化过三代：
//   ① 旧：Workbench.app/Toolchain/sdks（包内平铺，1.4.34 及更早）
//   ② 新：Documents/Workbench/Toolchain/theos-full/sdks（tar.gz 展开后，
//      实际构建用的就是这里 —— 日志里 "SDK 已找到：…/theos-full/sdks/iPhoneOS26.5.sdk"）
//   ③ 组件下载：theos/sdks、theos-runtime/sdks
// 以前这里只看 ①，工具链搬到 Documents 之后永远「找不到 SDK」，
// 界面就表现为「编译 SDK：配置有误」「最低系统：配置有误」——用户报的就是这个。
//
// 完整性判据与 SPToolchainInstaller 自检保持一致：只认 SDKSettings.json/plist。
// 不能要求 usr/include（不同版本 SDK 的布局不同，很多是指向 InsideSDK 的软链）。

static NSError *SDKError(NSString *message) {
    return [NSError errorWithDomain:@"WorkbenchSDK" code:4 userInfo:@{NSLocalizedDescriptionKey: message}];
}

static NSString *const kSDKSettingsJSON = @"SDKSettings.json";
static NSString *const kSDKSettingsPlist = @"SDKSettings.plist";

static NSArray<NSString *> *TMCSDKDirectories(void) {
    NSMutableArray<NSString *> *dirs = [NSMutableArray array];
    NSFileManager *fm = NSFileManager.defaultManager;

    SPToolchainInstaller *inst = [SPToolchainInstaller shared];
    NSString *root = inst.installRoot;
    NSMutableArray<NSString *> *cands = [NSMutableArray array];
    if (inst.theosPath.length) [cands addObject:[inst.theosPath stringByAppendingPathComponent:@"sdks"]];
    for (NSString *rel in @[@"theos-full/sdks", @"sdks", @"theos/sdks", @"theos-root/theos/sdks"]) {
        if (root.length) [cands addObject:[root stringByAppendingPathComponent:rel]];
    }
    // 旧布局（包内 Toolchain/sdks），保留兼容
    [cands addObject:[NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Toolchain/sdks"]];

    for (NSString *d in cands) {
        if ([fm fileExistsAtPath:d] && ![dirs containsObject:d]) [dirs addObject:d];
    }
    if (!dirs.count && root.length) [dirs addObject:[root stringByAppendingPathComponent:@"theos-full/sdks"]];
    return dirs;
}

static BOOL TMCSDKDirectoryIsComplete(NSString *sdkPath) {
    NSFileManager *fm = NSFileManager.defaultManager;
    return [fm fileExistsAtPath:[sdkPath stringByAppendingPathComponent:kSDKSettingsJSON]]
        || [fm fileExistsAtPath:[sdkPath stringByAppendingPathComponent:kSDKSettingsPlist]];
}

/// 已安装（且完整）的 SDK 版本，升序。超过 200 个目录也不会有问题：这里只读一遍。
static NSArray<NSString *> *TMCInstalledSDKVersions(void) {
    NSMutableArray<NSString *> *versions = [NSMutableArray array];
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *dir in TMCSDKDirectories()) {
        for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:NULL] ?: @[]) {
            if (![name hasPrefix:@"iPhoneOS"] || ![name hasSuffix:@".sdk"]) continue;
            NSString *version = [name substringWithRange:NSMakeRange(8, name.length - 12)];
            if (!version.length || [versions containsObject:version]) continue;
            if (!TMCSDKDirectoryIsComplete([dir stringByAppendingPathComponent:name])) continue;
            [versions addObject:version];
        }
    }
    return [versions sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        return [a compare:b options:NSNumericSearch];
    }];
}

NSArray<NSString *> *TMCAvailableSDKVersions(void) {
    return TMCInstalledSDKVersions();
}

/// 找到某个版本的 SDK 目录（完整才算）。
static NSString *TMCSDKPathForVersion(NSString *version) {
    if (!version.length) return nil;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *name = [NSString stringWithFormat:@"iPhoneOS%@.sdk", version];
    for (NSString *dir in TMCSDKDirectories()) {
        NSString *p = [dir stringByAppendingPathComponent:name];
        if (TMCSDKDirectoryIsComplete(p)) return p;
    }
    return nil;
}

/// 选一个可用的版本：请求的版本在就用它；不在就退到已安装的最高版本（并说明）。
static NSString *TMCNormalizedVersion(NSString *version, NSError **error) {
    NSArray<NSString *> *installed = TMCInstalledSDKVersions();
    if (!installed.count) {
        if (error) *error = SDKError(@"没有找到可用的 iPhoneOS SDK。请先在「Theos 工具链」页确认工具链已展开、或导入 SDK。");
        return nil;
    }
    NSString *wanted = [version isKindOfClass:NSString.class] ? version : nil;
    if ([wanted isEqualToString:@"16.4"]) wanted = @"16.5";   // 历史默认值
    if (wanted.length && [installed containsObject:wanted]) return wanted;
    // 请求的版本不在（例如老配置里写着 16.5，而内置只有 26.5）：
    // 不要直接报错让用户以为装坏了 —— 回退到已安装的最高版本，界面会显示实际值。
    return installed.lastObject;
}

static BOOL TMCVersionPatternOK(NSString *v) {
    static NSRegularExpression *rx;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        rx = [NSRegularExpression regularExpressionWithPattern:@"^[0-9]{1,2}\\.[0-9]{1,2}(?:\\.[0-9]{1,2})?$"
                                                       options:0 error:nil];
    });
    if (![v isKindOfClass:NSString.class] || !v.length) return NO;
    return [rx firstMatchInString:v options:0 range:NSMakeRange(0, v.length)] != nil;
}

NSDictionary *TMCSDKBuildSettings(NSDictionary *config, NSUserDefaults *defaults, NSError **error) {
    id sdk = config[@"sdkVersion"] ?: [defaults objectForKey:@"StudioSDKVersion"] ?: @"";
    id minimum = config[@"deploymentTarget"] ?: [defaults objectForKey:@"StudioDeploymentTarget"] ?: @"15.0";
    NSString *normalized = TMCNormalizedVersion((NSString *)sdk, error);
    if (!normalized) return nil;
    if (!TMCVersionPatternOK(minimum)) {
        if (error) *error = SDKError(@"最低系统版本格式如 15.0、16.5 或 26.5");
        return nil;
    }
    if ([minimum compare:@"15.0" options:NSNumericSearch] == NSOrderedAscending ||
        [minimum compare:normalized options:NSNumericSearch] == NSOrderedDescending) {
        if (error) *error = SDKError([NSString stringWithFormat:
            @"最低系统版本应在 15.0 到 %@ 之间（当前使用的 SDK 是 iPhoneOS%@）。", normalized, normalized]);
        return nil;
    }
    return @{@"sdkVersion": normalized, @"deploymentTarget": minimum};
}

NSString *TMCPrepareSDK(NSBundle *bundle, NSString *cacheRoot, NSError **error) {
    return TMCPrepareSelectedSDK(bundle, cacheRoot, nil, error);
}

NSString *TMCPrepareSelectedSDK(NSBundle *bundle, NSString *cacheRoot, NSString *version, NSError **error) {
    NSString *normalized = TMCNormalizedVersion(version, error);
    if (!normalized) return nil;
    NSString *path = TMCSDKPathForVersion(normalized);
    if (!path) {
        if (error) *error = SDKError([NSString stringWithFormat:
            @"SDK iPhoneOS%@ 不完整（缺少 SDKSettings.json/plist）。", normalized]);
        return nil;
    }
    return path;
}

BOOL TMCSDKIsInstalled(NSBundle *bundle, NSString *cacheRoot, NSString *version) {
    if (![version isKindOfClass:NSString.class] || !version.length) return NO;
    NSString *v = [version isEqualToString:@"16.4"] ? @"16.5" : version;
    return TMCSDKPathForVersion(v) != nil;
}
