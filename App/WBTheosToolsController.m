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
#import "WBBuildCheck.h"
#import "WorkbenchHealth.h"

@interface WBTheosToolsListController : UITableViewController
@property (nonatomic, strong) NSArray<SPComponentInfo *> *items;
@property (nonatomic, strong) NSDictionary *diagnostics;
@property (nonatomic, assign) BOOL busy;
@property (nonatomic, strong) UIImageView *headerIcon;
@property (nonatomic, strong) UILabel *headerTitle;
@property (nonatomic, strong) UILabel *headerDetail;
@property (nonatomic, strong) UIProgressView *headerProgress;
@property (nonatomic, strong) UIButton *headerPrimary;
@property (nonatomic, strong) UIButton *headerHeal;
- (void)reload;
- (void)refreshAll;
- (void)refreshVersions;
- (void)buildHeader;
- (void)layoutHeader;
- (void)updateHeader;
- (void)primaryAction;
- (void)secondaryAction;
- (BOOL)bundleRootNow;
- (void)resignOnly;
- (void)runInstall;
- (void)reinstallToolchain;
- (void)copyDiagnostics;
- (void)confirmInstall;
- (void)runSelfHeal;
- (void)setBusy:(BOOL)busy progress:(CGFloat)progress status:(NSString *)status;
- (BOOL)toolchainIsStale;
- (void)confirmLegacyCleanup;
- (unsigned long long)legacyBytes;
- (NSInteger)buildCheckRow;
- (void)runBuildCheck;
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
    self.tableView.estimatedRowHeight = 56;

    UIBarButtonItem *refresh = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh
                             target:self action:@selector(refreshAll)];
    UIBarButtonItem *copy = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"doc.on.doc"]
                style:UIBarButtonItemStylePlain target:self action:@selector(copyDiagnostics)];
    copy.accessibilityLabel = @"复制诊断信息";
    self.navigationItem.rightBarButtonItems = @[refresh, copy];

    [self buildHeader];
    [self reload];
    [self refreshVersions];
}

#pragma mark - 顶部状态卡

- (void)buildHeader {
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake(0, 0, self.tableView.bounds.size.width, 250)];
    card.backgroundColor = UIColor.clearColor;

    UIView *box = [UIView new];
    box.translatesAutoresizingMaskIntoConstraints = NO;
    box.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    box.layer.cornerRadius = 16;
    [card addSubview:box];

    self.headerIcon = [[UIImageView alloc] init];
    self.headerIcon.translatesAutoresizingMaskIntoConstraints = NO;
    self.headerIcon.contentMode = UIViewContentModeScaleAspectFit;

    self.headerTitle = [UILabel new];
    self.headerTitle.font = [UIFont systemFontOfSize:21 weight:UIFontWeightBold];
    self.headerTitle.numberOfLines = 1;

    self.headerDetail = [UILabel new];
    self.headerDetail.font = [UIFont systemFontOfSize:13];
    self.headerDetail.textColor = UIColor.secondaryLabelColor;
    self.headerDetail.numberOfLines = 0;

    self.headerProgress = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    self.headerProgress.hidden = YES;
    self.headerProgress.progress = 0;

    self.headerPrimary = [UIButton buttonWithType:UIButtonTypeSystem];
    self.headerPrimary.configuration = TMCButtonConfiguration(YES);
    [self.headerPrimary addTarget:self action:@selector(primaryAction) forControlEvents:UIControlEventTouchUpInside];

    UIButton *heal = [UIButton buttonWithType:UIButtonTypeSystem];
    // configuration 的 getter 返回副本：必须整体赋值回去，逐字段改会被丢掉。
    UIButtonConfiguration *healCfg = TMCButtonConfiguration(NO);
    healCfg.title = @"自检并修复";
    heal.configuration = healCfg;
    [heal addTarget:self action:@selector(secondaryAction) forControlEvents:UIControlEventTouchUpInside];
    self.headerHeal = heal;

    UIStackView *buttons = [[UIStackView alloc] initWithArrangedSubviews:@[self.headerPrimary, heal]];
    buttons.axis = UILayoutConstraintAxisHorizontal;
    buttons.spacing = 10;
    buttons.distribution = UIStackViewDistributionFillEqually;

    UIStackView *text = [[UIStackView alloc] initWithArrangedSubviews:@[self.headerTitle, self.headerDetail]];
    text.axis = UILayoutConstraintAxisVertical;
    text.spacing = 4;

    UIStackView *v = [[UIStackView alloc] initWithArrangedSubviews:@[text, self.headerProgress, buttons]];
    v.axis = UILayoutConstraintAxisVertical;
    v.spacing = 14;
    v.translatesAutoresizingMaskIntoConstraints = NO;
    [box addSubview:v];

    self.headerIcon.translatesAutoresizingMaskIntoConstraints = NO;
    [box addSubview:self.headerIcon];

    [NSLayoutConstraint activateConstraints:@[
        [box.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16],
        [box.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16],
        [box.topAnchor constraintEqualToAnchor:card.topAnchor constant:8],
        [box.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-8],

        [self.headerIcon.leadingAnchor constraintEqualToAnchor:box.leadingAnchor constant:16],
        [self.headerIcon.topAnchor constraintEqualToAnchor:box.topAnchor constant:18],
        [self.headerIcon.widthAnchor constraintEqualToConstant:28],
        [self.headerIcon.heightAnchor constraintEqualToConstant:28],

        [v.leadingAnchor constraintEqualToAnchor:self.headerIcon.trailingAnchor constant:12],
        [v.trailingAnchor constraintEqualToAnchor:box.trailingAnchor constant:-16],
        [v.topAnchor constraintEqualToAnchor:box.topAnchor constant:16],
        [v.bottomAnchor constraintEqualToAnchor:box.bottomAnchor constant:-16],
    ]];

    self.tableView.tableHeaderView = card;
    [self layoutHeader];
}

- (void)layoutHeader {
    UIView *header = self.tableView.tableHeaderView;
    if (!header) return;
    CGFloat width = self.tableView.bounds.size.width;
    if (width <= 0) width = UIScreen.mainScreen.bounds.size.width;
    CGSize size = [header systemLayoutSizeFittingSize:CGSizeMake(width, 0)
                       withHorizontalFittingPriority:UILayoutPriorityRequired
                             verticalFittingPriority:UILayoutPriorityFittingSizeLevel];
    CGRect frame = header.frame;
    frame.size = CGSizeMake(width, MAX(180, size.height));
    header.frame = frame;
    self.tableView.tableHeaderView = header;
}

- (void)updateHeader {
    NSDictionary *d = self.diagnostics ?: @{};
    BOOL installed = [d[@"installed"] boolValue];
    BOOL shellOK = [d[@"shellOK"] boolValue];
    BOOL stale = [self toolchainIsStale];

    NSString *state;
    UIColor *color;
    NSString *icon;
    if (!installed) {
        state = @"未安装"; color = UIColor.systemOrangeColor; icon = @"tray.and.arrow.down.fill";
    } else if (stale) {
        state = @"需要展开"; color = UIColor.systemOrangeColor; icon = @"arrow.triangle.2.circlepath";
    } else if (!shellOK) {
        state = @"需要修复"; color = UIColor.systemRedColor; icon = @"exclamationmark.triangle.fill";
    } else {
        state = @"已就绪"; color = UIColor.systemGreenColor; icon = @"checkmark.seal.fill";
    }
    self.headerTitle.text = state;
    self.headerTitle.textColor = color;
    self.headerIcon.image = [UIImage systemImageNamed:icon];
    self.headerIcon.tintColor = color;

    NSString *have = d[@"version"] ?: @"—";
    NSString *want = d[@"bundledVersion"] ?: @"—";
    double freeGB = [d[@"freeGB"] doubleValue];
    NSMutableString *detail = [NSMutableString string];
    if (stale) {
        [detail appendFormat:@"包内工具链 %@，当前装的是 %@。\n展开后会重新解包并用包内 ldid 补签（约 1–2 分钟）。", want, have];
    } else if (!installed) {
        [detail appendFormat:@"包内工具链 %@，还没有展开。", want];
    } else {
        [detail appendFormat:@"版本 %@ · 来源 %@",
            have, [d[@"rootKind"] isEqualToString:@"bundle"] ? @"App 内置（随安装签名）" : @"Documents 解包"];
        if (!shellOK) {
            NSString *why = d[@"shellError"];
            [detail appendFormat:@"\n%@", why.length ? why : @"shell 不能执行：构建会以「退出码 -1」失败"];
        }
    }
    if (freeGB >= 0) [detail appendFormat:@"\n可用空间 %.1f GB", freeGB];
    self.headerDetail.text = detail;

    // 包内工具链（bundle）没有「展开/重新展开」：它随 App 安装、随安装签名，
    // 旧文案「重新展开」点了只会走一遍空的安装流程，属于骗人的按钮。
    BOOL bundleRoot = [self bundleRootNow];

    NSString *primary;
    if (self.busy) primary = @"处理中…";
    else if (!installed || stale) primary = bundleRoot ? @"立即自检" : @"展开内置工具链";
    else if (!shellOK) primary = bundleRoot ? @"查看修复建议" : @"立即修复（补签）";
    else primary = bundleRoot ? @"自检并修复" : @"重新展开";
    UIButtonConfiguration *cfg = TMCButtonConfiguration(YES);
    cfg.title = primary;
    self.headerPrimary.configuration = cfg;
    self.headerPrimary.enabled = !self.busy;

    // 次按钮：内置布局下「自检并修复」已在主按钮，次按钮改成复制诊断。
    UIButtonConfiguration *healCfg = TMCButtonConfiguration(NO);
    healCfg.title = bundleRoot ? @"复制诊断" : @"自检并修复";
    self.headerHeal.configuration = healCfg;
    self.headerHeal.enabled = !self.busy;
    [self layoutHeader];
}

- (BOOL)toolchainIsStale {
    SPToolchainInstaller *inst = [SPToolchainInstaller shared];
    if (!inst.isInstalled) return NO;
    // 包内已经是「目录」时不存在展开这件事：它随 App 一起安装、一起签名。
    BOOL isDir = NO;
    NSString *bundled = inst.bundledRoot;
    if (bundled.length &&
        [[NSFileManager defaultManager] fileExistsAtPath:bundled isDirectory:&isDir] && isDir) return NO;
    NSString *want = inst.bundledVersion;
    NSString *have = inst.installedVersion;
    return want.length && ![want isEqualToString:have];
}

#pragma mark - 数据

- (void)reload {
    [self.tableView reloadData];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [[SPToolchainDownloader shared] reload];
        NSArray *list = [[SPToolchainDownloader shared] components];
        NSDictionary *diag = [[SPToolchainInstaller shared] diagnostics];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.items = list;
            self.diagnostics = diag;
            [self updateHeader];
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

- (void)copyDiagnostics {
    NSDictionary *d = self.diagnostics ?: @{};
    NSMutableString *s = [NSMutableString string];
    [s appendFormat:@"root=%@\n", d[@"root"] ?: @""];
    [s appendFormat:@"installed=%@ version=%@ bundled=%@\n", d[@"installed"], d[@"version"], d[@"bundledVersion"]];
    [s appendFormat:@"shellOK=%@ shellError=%@\n", d[@"shellOK"], d[@"shellError"] ?: @""];
    [s appendFormat:@"ldid=%@ freeGB=%@\n", d[@"ldid"], d[@"freeGB"]];
    for (NSDictionary *t in d[@"tools"] ?: @[]) {
        [s appendFormat:@"%@ exists=%@ exec=%@ size=%@\n", t[@"path"], t[@"exists"], t[@"exec"], t[@"size"]];
    }
    for (NSDictionary *sdk in d[@"sdks"] ?: @[]) {
        [s appendFormat:@"sdk %@ (%@) complete=%@\n", sdk[@"name"], sdk[@"dir"], sdk[@"complete"]];
    }
    UIPasteboard.generalPasteboard.string = s;
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"已复制"
                                                              message:@"诊断信息已复制到剪贴板。"
                                                       preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

#pragma mark - 数据源

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 4; }

- (unsigned long long)legacyBytes {
    return [self.diagnostics[@"legacyBytes"] unsignedLongLongValue];
}

/// section 0 里「构建自检」永远在最后一行。
- (NSInteger)buildCheckRow {
    return (NSInteger)[self.diagnostics[@"tools"] count] + ([self legacyBytes] ? 1 : 0);
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return [self buildCheckRow] + 1;
    if (section == 1) return self.items.count;
    if (section == 3) return 1;          // 环境自检
    return WBInstalledVersions().count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return @"关键文件";
    if (section == 1) return @"可安装组件";
    if (section == 3) return @"诊断";
    return @"版本探测";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        NSString *err = self.diagnostics[@"shellError"];
        NSMutableString *footer = [NSMutableString stringWithString:
            @"「文件在但不可执行」就是构建失败的根源：签名缺失或解包被截断，posix_spawn 会返回 85 (EBADEXEC)。"];
        if ([err length]) [footer appendFormat:@"\n最近一次执行检查：%@", err];
        return footer;
    }
    if (section == 1) {
        return @"构建只需「Theos 基础」一项；OLLVM / 逆向工具按需下载。";
    }
    if (section == 3) return nil;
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

    if (indexPath.section == 0) return [self toolCell:cell row:indexPath.row];
    if (indexPath.section == 2) return [self versionCell:cell row:indexPath.row];
    if (indexPath.section == 3) {
        cell.textLabel.text = @"环境自检";
        cell.detailTextLabel.text = @"工具链 / 运行时 / 运行环境 / 磁盘的分项检查，每项给修复建议";
        cell.imageView.image = [UIImage systemImageNamed:@"checkmark.seal.fill"];
        cell.imageView.tintColor = UIColor.systemGreenColor;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }
    return [self componentCell:cell row:indexPath.row];
}

- (UITableViewCell *)toolCell:(UITableViewCell *)cell row:(NSInteger)row {
    NSArray *tools = self.diagnostics[@"tools"];
    if (row == [self buildCheckRow]) {
        cell.textLabel.text = @"构建自检";
        cell.textLabel.textColor = UIColor.labelColor;
        cell.detailTextLabel.text = @"生成最小 Theos 插件并真的编译一次；结果写 buildcheck.log";
        cell.imageView.image = [UIImage systemImageNamed:@"wrench.and.screwdriver"];
        cell.imageView.tintColor = UIColor.systemBlueColor;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        return cell;
    }
    if ([self legacyBytes] && row == (NSInteger)tools.count) {
        // 包内已经是目录，Documents 里那份旧解包副本完全没用了，白占一两个 G。
        cell.textLabel.text = @"清理旧解包副本";
        cell.textLabel.textColor = UIColor.systemRedColor;
        cell.detailTextLabel.text = [NSString stringWithFormat:@"Documents 里还有 %.1f GB 旧工具链，已经不会被使用",
                                     [self legacyBytes] / 1073741824.0];
        cell.imageView.image = [UIImage systemImageNamed:@"trash"];
        cell.imageView.tintColor = UIColor.systemRedColor;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        return cell;
    }
    if (row < 0 || row >= (NSInteger)tools.count) return cell;
    NSDictionary *t = tools[(NSUInteger)row];
    NSString *path = t[@"path"] ?: @"";
    BOOL exists = [t[@"exists"] boolValue];
    BOOL exec = [t[@"exec"] boolValue];
    double mb = [t[@"size"] longLongValue] / 1048576.0;
    cell.textLabel.text = path.lastPathComponent;
    if (!exists) {
        cell.detailTextLabel.text = [NSString stringWithFormat:@"缺失 · %@", path];
        cell.imageView.image = [UIImage systemImageNamed:@"xmark.octagon.fill"];
        cell.imageView.tintColor = UIColor.systemRedColor;
    } else if (!exec) {
        cell.detailTextLabel.text = [NSString stringWithFormat:@"文件在但不可执行 · %.1f MB · %@", mb, path];
        cell.imageView.image = [UIImage systemImageNamed:@"exclamationmark.triangle.fill"];
        cell.imageView.tintColor = UIColor.systemOrangeColor;
    } else {
        cell.detailTextLabel.text = [NSString stringWithFormat:@"可执行 · %.1f MB · %@", mb, path];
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
        NSArray *tools = self.diagnostics[@"tools"];
        if (indexPath.row == [self buildCheckRow]) {
            [self runBuildCheck];
            return;
        }
        if ([self legacyBytes] && indexPath.row == (NSInteger)tools.count) {
            [self confirmLegacyCleanup];
            return;
        }
        if (indexPath.row < (NSInteger)tools.count) {
            UIPasteboard.generalPasteboard.string = [[SPToolchainInstaller shared].installRoot
                                                     stringByAppendingPathComponent:tools[(NSUInteger)indexPath.row][@"path"] ?: @""];
        }
        return;
    }
    if (indexPath.section == 3) {
        // 环境自检入口并入工具链页（原来在「工作台」列表里）
        UIViewController *page = WBHealthController();
        if ([page isKindOfClass:UINavigationController.class]) page = ((UINavigationController *)page).viewControllers.firstObject;
        [self.navigationController pushViewController:page animated:YES];
        return;
    }
    if (indexPath.section == 2) return;
    if (indexPath.row >= (NSInteger)self.items.count) return;
    SPComponentInfo *info = self.items[(NSUInteger)indexPath.row];
    if (info.isInstalled) [self confirmRemove:info];
    else [self download:info];
}

/// 工具链是否直接用 App 包内那份（运行期只读，不能展开/补签）。
- (BOOL)bundleRootNow {
    NSString *root = [SPToolchainInstaller shared].installRoot ?: @"";
    NSString *bundle = [NSBundle mainBundle].bundlePath;
    return root.length && bundle.length && [root hasPrefix:bundle];
}

- (void)secondaryAction {
    if ([self bundleRootNow]) { [self copyDiagnostics]; return; }
    [self runSelfHeal];
}

/// 状态卡主按钮：没装/过期 → 展开；没签名 → 补签；都正常 → 重新展开。
/// 包内布局没有展开这回事，改走自检/建议。
- (void)primaryAction {
    SPToolchainInstaller *inst = [SPToolchainInstaller shared];
    if (!inst.isInstalled || [self toolchainIsStale]) {
        // 包内目录版工具链不需要「展开」：install 是空操作，直接自检更有意义。
        if ([self bundleRootNow] && inst.isInstalled) { [self runSelfHeal]; return; }
        [self confirmInstall];
        return;
    }
    if (![self.diagnostics[@"shellOK"] boolValue]) {
        if ([self bundleRootNow]) {
            // 包内二进制运行期不可写：补签只能针对 Documents 里的副本，
            // 这里给出可执行的下一步，而不是再跑一次注定的失败。
            UIAlertController *a = [UIAlertController alertControllerWithTitle:@"包内二进制不能执行"
                message:@"工具链在 App 内部，运行期无法重新签名。请用 TrollStore 重新安装本 App（安装时会重新给整个 bundle 签名）；如果重装后仍然这样，请点右上角「复制诊断」发回日志。"
                preferredStyle:UIAlertControllerStyleAlert];
            [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:a animated:YES completion:nil];
            return;
        }
        [self resignOnly];
        return;
    }
    if ([self bundleRootNow]) { [self runSelfHeal]; return; }
    [self reinstallToolchain];
}

- (void)setBusy:(BOOL)busy progress:(CGFloat)progress status:(NSString *)status {
    self.busy = busy;
    self.headerProgress.hidden = !busy;
    self.headerProgress.progress = (float)progress;
    if (busy && status.length) self.headerDetail.text = status;
    [self updateHeader];
}

- (void)resignOnly {
    [self setBusy:YES progress:0.1 status:@"正在用包内 ldid 补签…"];
    SPToolchainInstaller *inst = [SPToolchainInstaller shared];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSInteger n = [inst resignToolchainAtRoot:inst.installRoot progress:^(CGFloat f, NSString *status) {
            dispatch_async(dispatch_get_main_queue(), ^{ [self setBusy:YES progress:f status:status]; });
        }];
        BOOL ok = [inst shellRunsAtRoot:inst.installRoot];
        dispatch_async(dispatch_get_main_queue(), ^{
            [self setBusy:NO progress:0 status:nil];
            [self reload];
            NSString *msg = n < 0 ? @"找不到可执行的 ldid（包内 bin/ldid 也跑不起来），只能整包重装。"
                                  : [NSString stringWithFormat:@"已补签 %ld 个文件；shell %@。",
                                     (long)n, ok ? @"可执行" : @"仍然不可执行"];
            UIAlertController *a = [UIAlertController alertControllerWithTitle:ok ? @"修复完成" : @"修复未解决"
                                                                      message:msg
                                                               preferredStyle:UIAlertControllerStyleAlert];
            [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:a animated:YES completion:nil];
        });
    });
}

- (void)runBuildCheck {
    if (self.busy) return;
    [self setBusy:YES progress:0.1 status:@"构建自检：生成最小工程…"];
    WBBuildCheckRun(^(NSString *status) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self setBusy:YES progress:0.4 status:status];
        });
    }, ^(BOOL ok, NSString *report) {
        [self setBusy:NO progress:0 status:nil];
        [self reload];
        // 结论在前，弹窗里只放前 700 字，完整报告可复制 / 在文件里。
        NSString *head = report.length > 700 ? [[report substringToIndex:700] stringByAppendingString:@"\n…"] : report;
        UIAlertController *a = [UIAlertController alertControllerWithTitle:(ok ? @"构建自检通过" : @"构建自检失败")
                                                                  message:head
                                                           preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"复制报告" style:UIAlertActionStyleDefault handler:^(UIAlertAction *act) {
            UIPasteboard.generalPasteboard.string = report;
        }]];
        [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:a animated:YES completion:nil];
    });
}

- (void)confirmLegacyCleanup {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"清理旧解包副本"
        message:[NSString stringWithFormat:@"会删除 Documents/Workbench/Toolchain 下约 %.1f GB 的旧工具链文件。\n下载过的组件（带 .installed 的目录）会保留。",
                 [self legacyBytes] / 1073741824.0]
        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"清理" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *act) {
        SPToolchainInstaller *inst = [SPToolchainInstaller shared];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            BOOL ok = [inst removeLegacyExtraction];
            dispatch_async(dispatch_get_main_queue(), ^{
                [self reload];
                UIAlertController *r = [UIAlertController alertControllerWithTitle:ok ? @"已清理" : @"没有可清理的内容"
                    message:ok ? @"旧解包副本已删除。" : @"当前没有旧的解包副本。"
                    preferredStyle:UIAlertControllerStyleAlert];
                [r addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
                [self presentViewController:r animated:YES completion:nil];
            });
        });
    }]];
    [self presentViewController:a animated:YES completion:nil];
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
    BOOL overwrite = inst.isInstalled;
    UIAlertController *ask = [UIAlertController alertControllerWithTitle:overwrite ? @"重新展开工具链" : @"展开内置工具链"
        message:[NSString stringWithFormat:@"%@\n约 1–2 分钟，展开后会自动用包内 ldid 补签。", overwrite ? @"会先删除 Documents/Workbench/Toolchain（项目与设置不受影响）。" : @"解包到 Documents/Workbench/Toolchain。"]
        preferredStyle:UIAlertControllerStyleAlert];
    [ask addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [ask addAction:[UIAlertAction actionWithTitle:@"开始" style:UIAlertActionStyleDefault handler:^(UIAlertAction *act) {
        [self runInstall];
    }]];
    [self presentViewController:ask animated:YES completion:nil];
}

- (void)runInstall {
    SPToolchainInstaller *inst = [SPToolchainInstaller shared];
    [self setBusy:YES progress:0 status:@"准备展开…"];
    [inst installWithProgress:^(CGFloat f, NSString *status) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self setBusy:YES progress:f status:status]; });
    } completion:^(BOOL ok, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self setBusy:NO progress:0 status:nil];
            [self reload];
            [self refreshVersions];
            if (!ok) {
                UIAlertController *a = [UIAlertController alertControllerWithTitle:@"展开失败"
                    message:error.localizedDescription ?: @"未知错误"
                    preferredStyle:UIAlertControllerStyleAlert];
                [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
                [self presentViewController:a animated:YES completion:nil];
            }
        });
    }];
}

- (void)reinstallToolchain {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"重新展开工具链"
                                                              message:@"会删除 Documents/Workbench/Toolchain 后重新解包（约 1.2GB 空间、1–2 分钟）。项目与设置不受影响。"
                                                       preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"重新展开" style:UIAlertActionStyleDestructive
                                        handler:^(UIAlertAction *act) { [self runInstall]; }]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)runSelfHeal {
    if (self.busy) return;
    SPToolchainInstaller *inst = [SPToolchainInstaller shared];
    [self setBusy:YES progress:0.2 status:@"自检中…"];
    [inst selfHealWithProgress:^(CGFloat fraction, NSString *status) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self setBusy:YES progress:fraction status:status]; });
    } completion:^(BOOL ok, NSArray<NSString *> *repairs, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self setBusy:NO progress:0 status:nil];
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

- (void)download:(SPComponentInfo *)info {
    self.busy = YES;
    [self updateHeader];
    [[SPToolchainDownloader shared] download:info.component progress:^(CGFloat fraction, NSString *status) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self.headerProgress.hidden = NO;
            self.headerProgress.progress = (float)fraction;
            self.headerDetail.text = [NSString stringWithFormat:@"%@ %.0f%%", info.title, fraction * 100];
        });
    } completion:^(BOOL ok, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self.busy = NO;
            self.headerProgress.hidden = YES;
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
