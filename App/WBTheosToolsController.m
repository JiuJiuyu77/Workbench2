//
//  WBTheosToolsController.m
//  Workbench —— Theos 工具链管理（dylix 界面风格）
//

#import "WBTheosToolsController.h"
#import "SPToolchainInstaller.h"
#import "SPToolchainDownloader.h"
#import "SPCompat.h"
#import "SPSession.h"
#import "GlassSupport.h"

@interface WBTheosToolsListController : UITableViewController
@property (nonatomic, strong) NSArray<SPComponentInfo *> *items;
@property (nonatomic, strong) NSDictionary *diagnostics;
@property (nonatomic, assign) BOOL busy;
- (void)reload;
- (void)refreshAll;
- (void)refreshVersions;
@end


#pragma mark - 版本

// iOS 没有 NSTask，统一走 SPSession 的子进程（与构建同一套工具链环境）。
//
// **必须后台执行**：SPSession 的 runSyncShell 会同步等待子进程结束，
// 主线程调用会被直接拒绝（stderr「内部错误：同步 Shell 不能在主线程调用」），
// 表现就是「当前版本全部显示内部错误」，而且界面会卡住。
// 这里改成：后台队列探测一次 → 结果缓存 → 主线程只读缓存并刷新。
static NSArray<NSString *> *WBVersionTools(void) {
    return @[@"clang", @"ld64", @"ld64.lld", @"ldid", @"make", @"perl", @"swiftc", @"r2"];
}

static NSArray<NSString *> *WBVersionCommands(void) {
    return @[@"clang --version", @"ld64 --version", @"ld64.lld --version", @"ldid -v",
             @"make --version", @"perl -e 'printf \"%vd\\n\", $^V'",
             @"swiftc --version", @"r2 -v"];
}

static NSMutableDictionary<NSString *, NSString *> *WBVersionCache(void) {
    static NSMutableDictionary *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; });
    return cache;
}

/// 只在主线程读写（避免并发探测）。
static BOOL gWBVersionProbing = NO;

/// 工具名 → 可能的相对路径（用于命令跑不起来时兜底判断「装没装」）
static NSArray<NSString *> *WBVersionFallbackPaths(NSString *tool) {
    NSArray<NSString *> *rel;
    if ([tool isEqualToString:@"clang"]) rel = @[@"ollvm/bin/clang", @"bin-lld/clang", @"theos-root/usr/bin/clang"];
    else if ([tool isEqualToString:@"ld64"]) rel = @[@"theos-root/usr/bin/ld64", @"bin-lld/ld64"];
    else if ([tool isEqualToString:@"ld64.lld"]) rel = @[@"bin-lld/ld64"];
    else if ([tool isEqualToString:@"ldid"]) rel = @[@"theos-root/usr/bin/ldid", @"helpers/ldid"];
    else if ([tool isEqualToString:@"make"]) rel = @[@"theos-root/usr/bin/make", @"helpers/make"];
    else if ([tool isEqualToString:@"perl"]) rel = @[@"helpers/perl", @"theos-root/usr/bin/perl"];
    else if ([tool isEqualToString:@"swiftc"]) rel = @[@"swift-toolchain/usr/bin/swiftc"];
    else if ([tool isEqualToString:@"r2"]) rel = @[@"reverse/bin/r2"];
    else rel = @[];
    NSString *root = [SPToolchainInstaller shared].installRoot;
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *r in rel) [out addObject:[root stringByAppendingPathComponent:r]];
    return out;
}

static NSString *WBVersionOutput(NSString *command) {
    SPCommandResult *result = [SPSession runSyncShell:command
                                          environment:[[SPToolchainInstaller shared] runtimeEnvironment]
                                                  cwd:NSTemporaryDirectory()
                                              timeout:20];
    NSString *text = [NSString stringWithFormat:@"%@%@", result.stdoutText ?: @"", result.stderrText ?: @""];
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        NSString *trimmed = [line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (trimmed.length) return trimmed;
    }
    // 命令跑不起来（子进程失败/超时）时别一律写「未安装」：
    // 只要二进制在，就说明装了，只是版本号读不到。
    NSString *tool = [command componentsSeparatedByString:@" "].firstObject;
    for (NSString *p in WBVersionFallbackPaths(tool)) {
        if ([NSFileManager.defaultManager isExecutableFileAtPath:p]) return @"已安装（版本读取失败）";
    }
    return @"未安装";
}

/// 后台探测所有工具的版本；completion 回到主线程。
static void WBVersionProbe(BOOL force, void (^completion)(void)) {
    if (gWBVersionProbing) return;
    if (!force && WBVersionCache().count >= WBVersionTools().count) {
        if (completion) completion();
        return;
    }
    gWBVersionProbing = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSArray<NSString *> *names = WBVersionTools();
        NSArray<NSString *> *commands = WBVersionCommands();
        NSMutableDictionary<NSString *, NSString *> *found = [NSMutableDictionary dictionary];
        for (NSUInteger i = 0; i < names.count && i < commands.count; i++) {
            @autoreleasepool {
                found[names[i]] = WBVersionOutput(commands[i]);
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [WBVersionCache() addEntriesFromDictionary:found];
            gWBVersionProbing = NO;
            if (completion) completion();
        });
    });
}

static NSArray<NSArray<NSString *> *> *WBInstalledVersions(void) {
    NSMutableArray<NSArray<NSString *> *> *rows = [NSMutableArray array];
    for (NSString *tool in WBVersionTools()) {
        NSString *value = WBVersionCache()[tool] ?: @"检测中…";
        [rows addObject:@[tool, value]];
    }
    return rows;
}

@implementation WBTheosToolsListController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Theos 工具链";
    self.tableView.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 60;

    UIBarButtonItem *refresh = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh
                             target:self action:@selector(refreshAll)];
    UIBarButtonItem *heal = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"wrench.and.screwdriver.fill"]
                style:UIBarButtonItemStylePlain target:self action:@selector(runSelfHeal)];
    heal.accessibilityLabel = @"自检并修复";
    self.navigationItem.rightBarButtonItems = @[refresh, heal];
    [self reload];
    [self refreshVersions];
}

- (void)reload {
    self.busy = YES;
    [self.tableView reloadData];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [[SPToolchainDownloader shared] reload];
        NSArray *list = [[SPToolchainDownloader shared] components];
        NSDictionary *diag = [[SPToolchainInstaller shared] diagnostics];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.items = list;
            self.diagnostics = diag;
            self.busy = NO;
            [self.tableView reloadData];
        });
    });
}

- (void)refreshAll {
    [self reload];
    [self refreshVersions];
}

- (void)refreshVersions {
    __weak typeof(self) weakSelf = self;
    WBVersionProbe(YES, ^{
        [weakSelf.tableView reloadData];
    });
}

#pragma mark - 数据源

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 4; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 1;
    if (section == 1) return [self.diagnostics[@"tools"] count];
    if (section == 2) return self.items.count;
    return WBInstalledVersions().count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return @"状态";
    if (section == 1) return @"关键可执行文件";
    if (section == 2) return @"可安装组件";
    return @"版本探测";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        return @"工具链解包在应用沙盒内，随 App 卸载删除。构建时通过 PATH 注入，不修改系统目录。"
               @"「需要修复」通常是解包被截断或二进制丢失签名（执行时报 EBADEXEC）——点右上角扳手补签/重装。";
    }
    if (section == 1) {
        return @"这里直接看文件系统的结论：文件在不在、有没有执行位、多大。"
               @"「文件在但不可执行」几乎都是签名问题，构建会以「退出码 -1 / 耗时 0 秒」失败。";
    }
    if (section == 2) {
        return @"构建只需「Theos 基础」一项；OLLVM / 逆向工具按需下载，SDK 17 与 26 仅在项目选择对应版本时需要。";
    }
    return @"版本由各工具自己 --version 输出；「已安装（版本读取失败）」表示二进制在、但执行没返回内容。";
}

#pragma mark - 渲染

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *cid = @"WBTheosCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cid];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:cid];
    }
    cell.textLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
    cell.textLabel.textColor = UIColor.labelColor;
    cell.detailTextLabel.font = [UIFont systemFontOfSize:12];
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.detailTextLabel.numberOfLines = 0;
    cell.accessoryView = nil;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;

    if (indexPath.section == 0) return [self statusCell:cell];
    if (indexPath.section == 1) return [self toolCell:cell row:indexPath.row];
    if (indexPath.section == 3) return [self versionCell:cell row:indexPath.row];
    return [self componentCell:cell row:indexPath.row];
}

- (UITableViewCell *)statusCell:(UITableViewCell *)cell {
    NSDictionary *d = self.diagnostics ?: @{};
    BOOL installed = [d[@"installed"] boolValue];
    BOOL shellOK = [d[@"shellOK"] boolValue];
    NSString *state = !installed ? @"未安装" : (shellOK ? @"已就绪" : @"需要修复");
    UIColor *color = !installed ? UIColor.systemOrangeColor
                                : (shellOK ? UIColor.systemGreenColor : UIColor.systemRedColor);
    NSString *version = d[@"version"] ?: @"";
    double freeGB = [d[@"freeGB"] doubleValue];
    NSString *detail = [NSString stringWithFormat:@"%@%@可用空间 %.1f GB",
                        version.length ? [NSString stringWithFormat:@"版本 %@ · ", version] : @"",
                        freeGB >= 0 ? @"" : @"未知 · ", freeGB];
    if (freeGB < 0) detail = version.length ? [NSString stringWithFormat:@"版本 %@", version] : @"";
    cell.textLabel.text = state;
    cell.textLabel.textColor = color;
    cell.textLabel.font = [UIFont systemFontOfSize:20 weight:UIFontWeightSemibold];
    cell.detailTextLabel.text = detail;
    cell.imageView.image = [UIImage systemImageNamed:shellOK ? @"checkmark.seal.fill" : @"exclamationmark.triangle.fill"];
    cell.imageView.tintColor = color;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    return cell;
}

- (UITableViewCell *)toolCell:(UITableViewCell *)cell row:(NSInteger)row {
    NSArray *tools = self.diagnostics[@"tools"];
    if (row < 0 || row >= (NSInteger)tools.count) return cell;
    NSDictionary *t = tools[(NSUInteger)row];
    NSString *name = [t[@"path"] lastPathComponent];
    NSString *path = t[@"path"] ?: @"";
    BOOL exists = [t[@"exists"] boolValue];
    BOOL exec = [t[@"exec"] boolValue];
    long long size = [t[@"size"] longLongValue];
    cell.textLabel.text = name;
    cell.textLabel.textColor = UIColor.labelColor;
    if (!exists) {
        cell.detailTextLabel.text = [NSString stringWithFormat:@"缺失 · %@", path];
        cell.imageView.image = [UIImage systemImageNamed:@"xmark.octagon.fill"];
        cell.imageView.tintColor = UIColor.systemRedColor;
    } else if (!exec) {
        cell.detailTextLabel.text = [NSString stringWithFormat:@"文件在但不可执行 · %.1f MB · %@", size / 1048576.0, path];
        cell.imageView.image = [UIImage systemImageNamed:@"exclamationmark.triangle.fill"];
        cell.imageView.tintColor = UIColor.systemOrangeColor;
    } else {
        cell.detailTextLabel.text = [NSString stringWithFormat:@"可执行 · %.1f MB · %@", size / 1048576.0, path];
        cell.imageView.image = [UIImage systemImageNamed:@"checkmark.circle.fill"];
        cell.imageView.tintColor = UIColor.systemGreenColor;
    }
    return cell;
}

- (UITableViewCell *)versionCell:(UITableViewCell *)cell row:(NSInteger)row {
    NSArray<NSArray<NSString *> *> *versions = WBInstalledVersions();
    if (row < 0 || row >= (NSInteger)versions.count) return cell;
    NSArray<NSString *> *line = versions[(NSUInteger)row];
    cell.textLabel.text = line[0];
    cell.detailTextLabel.text = line[1];
    cell.imageView.image = [UIImage systemImageNamed:@"number.circle"];
    BOOL detected = ![line[1] isEqualToString:@"未安装"] && ![line[1] isEqualToString:@"检测中…"];
    cell.imageView.tintColor = detected ? UIColor.systemGreenColor : UIColor.systemOrangeColor;
    return cell;
}

- (UITableViewCell *)componentCell:(UITableViewCell *)cell row:(NSInteger)row {
    if (row < 0 || row >= (NSInteger)self.items.count) return cell;
    SPComponentInfo *info = self.items[(NSUInteger)row];
    cell.textLabel.text = info.title;
    cell.textLabel.textColor = UIColor.labelColor;
    cell.detailTextLabel.text = info.detail;
    cell.imageView.image = [UIImage systemImageNamed:info.symbol];
    cell.imageView.tintColor = UIColor.systemBlueColor;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    UILabel *badge = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 76, 28)];
    badge.textAlignment = NSTextAlignmentRight;
    badge.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    if (info.isInstalled) {
        badge.text = @"已安装";
        badge.textColor = UIColor.systemGreenColor;
    } else {
        badge.text = [NSString stringWithFormat:@"%.0f MB", info.approxSize / 1048576.0];
        badge.textColor = UIColor.secondaryLabelColor;
    }
    cell.accessoryView = badge;
    return cell;
}

#pragma mark - 操作

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.busy) return;

    if (indexPath.section == 0) {
        [self showToolchainActions];
        return;
    }
    if (indexPath.section == 1) {
        NSArray *tools = self.diagnostics[@"tools"];
        if (indexPath.row < (NSInteger)tools.count) {
            NSString *rel = tools[(NSUInteger)indexPath.row][@"path"];
            UIPasteboard.generalPasteboard.string = [[[SPToolchainInstaller shared] installRoot]
                                                     stringByAppendingPathComponent:rel ?: @""];
        }
        return;
    }
    if (indexPath.section == 3) return;
    if (indexPath.row >= (NSInteger)self.items.count) return;
    SPComponentInfo *info = self.items[(NSUInteger)indexPath.row];
    if (info.isInstalled) [self confirmRemove:info];
    else [self download:info];
}

/// 状态卡：重新展开 / 补签 / 复制诊断。
- (void)showToolchainActions {
    SPToolchainInstaller *inst = [SPToolchainInstaller shared];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"工具链操作"
                                                                  message:inst.isInstalled ? inst.installRoot : @"工具链尚未展开"
                                                           preferredStyle:UIAlertControllerStyleActionSheet];
    if (inst.isInstalled) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"重新展开（删除后重装）" style:UIAlertActionStyleDestructive
                                                handler:^(UIAlertAction *a) { [self reinstallToolchain]; }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"只补签（保留文件）" style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *a) { [self resignOnly]; }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"复制诊断信息" style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *a) {
            UIPasteboard.generalPasteboard.string = [self diagnosticsText];
        }]];
    } else {
        [sheet addAction:[UIAlertAction actionWithTitle:@"展开内置工具链" style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *a) { [self confirmInstall]; }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect = [self.tableView rectForRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:0]];
    [self presentViewController:sheet animated:YES completion:nil];
}

- (NSString *)diagnosticsText {
    NSDictionary *d = self.diagnostics ?: @{};
    NSMutableString *s = [NSMutableString string];
    [s appendFormat:@"root=%@\n", d[@"root"] ?: @""];
    [s appendFormat:@"installed=%@ version=%@ bundled=%@\n", d[@"installed"], d[@"version"], d[@"bundledVersion"]];
    [s appendFormat:@"shellOK=%@ ldid=%@ freeGB=%@\n", d[@"shellOK"], d[@"ldid"], d[@"freeGB"]];
    for (NSDictionary *t in d[@"tools"] ?: @[]) {
        [s appendFormat:@"%@ exists=%@ exec=%@ size=%@\n", t[@"path"], t[@"exists"], t[@"exec"], t[@"size"]];
    }
    for (NSDictionary *sdk in d[@"sdks"] ?: @[]) {
        [s appendFormat:@"sdk %@ (%@) complete=%@\n", sdk[@"name"], sdk[@"dir"], sdk[@"complete"]];
    }
    return s;
}

- (void)resignOnly {
    self.busy = YES;
    SPToolchainInstaller *inst = [SPToolchainInstaller shared];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSInteger n = [inst resignToolchainAtRoot:inst.installRoot progress:nil];
        BOOL shellOK = [inst shellRunsAtRoot:inst.installRoot];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.busy = NO;
            [self reload];
            NSString *msg = n < 0 ? @"找不到可执行的 ldid（包内 bin/ldid 也没有），无法补签。建议整包重新安装。"
                                  : [NSString stringWithFormat:@"已补签 %ld 个文件；shell %@。",
                                     (long)n, shellOK ? @"可执行" : @"仍不可执行"];
            UIAlertController *a = [UIAlertController alertControllerWithTitle:shellOK ? @"补签完成" : @"补签未解决"
                                                                      message:msg
                                                               preferredStyle:UIAlertControllerStyleAlert];
            [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:a animated:YES completion:nil];
        });
    });
}

- (void)reinstallToolchain {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"重新展开工具链"
                                                              message:@"会删除 Documents/Workbench/Toolchain 后重新解包（约 1.2GB 空间、1–2 分钟）。项目与设置不受影响。"
                                                       preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"重新展开" style:UIAlertActionStyleDestructive
                                        handler:^(UIAlertAction *act) {
        self.busy = YES;
        [[SPToolchainInstaller shared] reinstallWithProgress:^(CGFloat f, NSString *status) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self.title = [NSString stringWithFormat:@"%@ %.0f%%", status ?: @"展开中", f * 100];
            });
        } completion:^(BOOL ok, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self.busy = NO;
                self.title = @"Theos 工具链";
                [self reload];
                if (!ok) {
                    UIAlertController *e = [UIAlertController alertControllerWithTitle:@"展开失败"
                        message:error.localizedDescription ?: @"未知错误" preferredStyle:UIAlertControllerStyleAlert];
                    [e addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
                    [self presentViewController:e animated:YES completion:nil];
                }
            });
        }];
    }]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)runSelfHeal {
    if (self.busy) return;
    self.busy = YES;
    SPToolchainInstaller *inst = [SPToolchainInstaller shared];
    [inst selfHealWithProgress:^(CGFloat fraction, NSString *status) {
        dispatch_async(dispatch_get_main_queue(), ^{ self.title = status ?: @"自检中…"; });
    } completion:^(BOOL ok, NSArray<NSString *> *repairs, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self.busy = NO;
            self.title = @"Theos 工具链";
            [self reload];
            [self refreshVersions];
            NSString *body;
            if (!ok) body = error.localizedDescription ?: @"自检失败";
            else body = repairs.count ? [repairs componentsJoinedByString:@"\n"] : @"没有发现问题。";
            UIAlertController *a = [UIAlertController alertControllerWithTitle:ok ? @"自检完成" : @"自检失败"
                message:body preferredStyle:UIAlertControllerStyleAlert];
            [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:a animated:YES completion:nil];
        });
    }];
}

- (void)confirmInstall {
    SPToolchainInstaller *inst = [SPToolchainInstaller shared];
    if (!inst.hasBundledToolchain) {
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"未内置工具链"
            message:@"这个包没有附带工具链。请先在「可安装组件」里下载「Theos 基础」。"
            preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:a animated:YES completion:nil];
        return;
    }
    self.busy = YES;
    [inst installWithProgress:^(CGFloat fraction, NSString *status) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self.title = [NSString stringWithFormat:@"%@ %.0f%%", status ?: @"安装中", fraction * 100];
        });
    } completion:^(BOOL ok, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self.busy = NO;
            self.title = @"Theos 工具链";
            [self reload];
            if (!ok) {
                UIAlertController *a = [UIAlertController alertControllerWithTitle:@"安装失败"
                    message:error.localizedDescription ?: @"未知错误"
                    preferredStyle:UIAlertControllerStyleAlert];
                [a addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleDefault handler:nil]];
                [self presentViewController:a animated:YES completion:nil];
            }
        });
    }];
}

- (void)download:(SPComponentInfo *)info {
    self.busy = YES;
    [[SPToolchainDownloader shared] download:info.component progress:^(CGFloat fraction, NSString *status) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self.title = [NSString stringWithFormat:@"%@ %.0f%%", info.title, fraction * 100];
        });
    } completion:^(BOOL ok, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self.busy = NO;
            self.title = @"Theos 工具链";
            [self reload];
            if (!ok) {
                UIAlertController *a = [UIAlertController alertControllerWithTitle:@"下载失败"
                    message:error.localizedDescription ?: @"请检查网络后重试"
                    preferredStyle:UIAlertControllerStyleAlert];
                [a addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleDefault handler:nil]];
                [self presentViewController:a animated:YES completion:nil];
            }
        });
    }];
}

- (void)confirmRemove:(SPComponentInfo *)info {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"移除组件"
        message:[NSString stringWithFormat:@"确定移除「%@」？删除后需要重新下载。", info.title]
        preferredStyle:UIAlertControllerStyleActionSheet];
    [a addAction:[UIAlertAction actionWithTitle:@"移除" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *act) {
        [[SPToolchainDownloader shared] remove:info.component];
        [self reload];
    }]];
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    a.popoverPresentationController.sourceView = self.view;
    a.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2,
                                                           self.view.bounds.size.height / 2, 1, 1);
    [self presentViewController:a animated:YES completion:nil];
}

@end

UIViewController *WBTheosToolsController(void) {
    return [[TMCNavigationController alloc] initWithRootViewController:[WBTheosToolsListController new]];
}
