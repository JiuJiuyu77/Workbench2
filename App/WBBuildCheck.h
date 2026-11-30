//
//  WBBuildCheck.h
//  Workbench —— 构建自检
//
//  在设备上真的生成一个最小 Theos 插件工程（control + Makefile + Tweak.xm），
//  用 App 自己的工具链跑一次 `make package`，把每一步的结果写进报告。
//
//  目的：构建失败时不用猜 —— 报告里能直接看到是哪一步断了
//  （shell 起不来 / make 不在 PATH / SDK 找不到 / logos.pl 不能执行 / 编译器不可用）。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 进度回调（主线程不一定，调用方自己切）。
typedef void (^WBBuildCheckProgress)(NSString *status);
/// 完成回调：ok = 最小工程真的编译成功；report = 纯文本报告（可直接复制）。
typedef void (^WBBuildCheckCompletion)(BOOL ok, NSString *report);

/// 报告文件路径（Documents/Workbench/buildcheck.log）
FOUNDATION_EXPORT NSString *WBBuildCheckReportPath(void);

/// 运行构建自检（阻塞，必须在后台队列调用；回调在主线程）。
FOUNDATION_EXPORT void WBBuildCheckRun(WBBuildCheckProgress _Nullable progress,
                                       WBBuildCheckCompletion completion);

NS_ASSUME_NONNULL_END
