#import <Foundation/Foundation.h>

// Call on the build worker. SDK data is extracted locally, never executed.
NSString *TMCPrepareSDK(NSBundle *bundle, NSString *cacheRoot, NSError **error);

// Supported embedded SDK IDs and project overrides; nil settings means validation failed.
NSDictionary *TMCSDKBuildSettings(NSDictionary *config, NSUserDefaults *defaults, NSError **error);
NSString *TMCPrepareSelectedSDK(NSBundle *bundle, NSString *cacheRoot, NSString *version, NSError **error);

// Status only: never downloads or extracts on the UI thread.
BOOL TMCSDKIsInstalled(NSBundle *bundle, NSString *cacheRoot, NSString *version);

// 已安装且完整的 SDK 版本（升序）。SDK 目录来自实际工具链：
// theos-full/sdks、theos/sdks、旧包内 Toolchain/sdks。
NSArray<NSString *> *TMCAvailableSDKVersions(void);
