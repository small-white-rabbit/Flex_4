//
//  FLEXingUsageViewController.m
//  FLEXingManager
//
//  设置页的「使用说明」入口：完整功能说明文档，而不是弹窗式提示。
//

#import "FLEXingUsageViewController.h"

@interface FLEXingUsageViewController ()
@property (nonatomic, strong) UITextView *textView;
@end

@implementation FLEXingUsageViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"使用说明";
    self.view.backgroundColor = UIColor.systemBackgroundColor;

    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemAction
                             target:self
                             action:@selector(shareDocument)];

    self.textView = [[UITextView alloc] initWithFrame:self.view.bounds];
    self.textView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.textView.editable = NO;
    self.textView.selectable = YES;
    self.textView.alwaysBounceVertical = YES;
    self.textView.textContainerInset = UIEdgeInsetsMake(20, 18, 40, 18);
    self.textView.attributedText = [self documentText];
    [self.view addSubview:self.textView];
}

#pragma mark - 文档内容

- (NSAttributedString *)documentText {
    NSMutableAttributedString *document = [[NSMutableAttributedString alloc] init];

    UIFont *titleFont = [UIFont systemFontOfSize:24.0 weight:UIFontWeightBold];
    UIFont *headingFont = [UIFont systemFontOfSize:18.0 weight:UIFontWeightSemibold];
    UIFont *bodyFont = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    UIFont *codeFont = [UIFont monospacedSystemFontOfSize:14.0 weight:UIFontWeightRegular];

    void (^append)(NSString *, UIFont *, UIColor *, CGFloat) =
    ^(NSString *text, UIFont *font, UIColor *color, CGFloat spacing) {
        NSMutableParagraphStyle *style = [[NSMutableParagraphStyle alloc] init];
        style.paragraphSpacing = spacing;
        style.lineSpacing = 3.0;
        [document appendAttributedString:[[NSAttributedString alloc] initWithString:text
                                                                        attributes:@{
            NSFontAttributeName: font,
            NSForegroundColorAttributeName: color,
            NSParagraphStyleAttributeName: style,
        }]];
    };

    UIColor *primary = UIColor.labelColor;
    UIColor *secondary = UIColor.secondaryLabelColor;

    append(@"FLEXing 使用说明\n", titleFont, primary, 6);
    append(@"FLEXing 由「管理 App」和「目标 App 内的 FLEX 面板」两部分组成。管理 App 负责收集规则、开关应用、导入导出；目标 App 里的 FLEX 面板负责在运行时定位界面和创建规则。\n\n",
           bodyFont, secondary, 14);

    append(@"一、首页\n", headingFont, primary, 4);
    append(@"· 顶部展示运行状态、已启用 App 数量、规则总数、已启用规则和订阅规则数量。\n"
           @"· 「已启用 App」= 至少有一条启用规则、且该应用补丁开关为打开状态的应用数量。\n"
           @"· 「已添加应用」按首次添加顺序列出应用：图标、名称、开关。开关控制该应用的「去广告 / Hook 规则」，关闭后该应用的所有规则停止生效。\n"
           @"· 右上角「+」进入应用选择页，搜索或点击应用即可添加。添加后需要打开目标 App 才能选取元素或加载 FLEX 面板。\n\n",
           bodyFont, secondary, 14);

    append(@"二、测试台\n", headingFont, primary, 4);
    append(@"顶部 App 图标滚轮只列出有规则的 App，正中间的图标即选中项，左右两侧图标以它为中心对称。App 多到能占满一屏时首尾相接循环滚动、可以一直往任意方向滑；App 少到占不满一屏时不循环，整组水平居中对称平铺，点选即切换；再点一次当前已选中的图标会直接启动该 App。滚轮下方有可收起的 FLEX 快速开关，切换 App 自动同步，并与「首页 → 点 App → 基本控制」的 FLEX 状态共用配置。默认停在最近添加规则的 App，下方只显示该 App 的规则（应用名 + 已启用/总数 + 箭头 + 应用操作菜单），默认展开不收纳。规则行副标题依次展示：命中统计、条件、置顶、动作、目标、层级、安装状态。\n"
           @"· 左滑规则可删除或置顶；置顶后固定在应用分组最前面，并用浅橙色标识，避免误删。\n"
           @"· 命中统计来自目标 App 的本次运行：至少启动一次目标 App 并触发对应代码后才会增长；重启目标 App 后重新计数。\n"
           @"· 安装状态：已安装 / 类未加载 / 方法不存在 / Hook 失败 / 签名不一致 / 需重启生效。\n"
           @"· 规则类型：L1 方法级（返回值、改参数、跳过方法），L2 视图级（隐藏、透明、禁用交互、移除），L3 布局级（回收约束 / 行高 / Frame）。\n"
           @"· 搜索框支持空格分层：多个词按「窗口 → 祖先链 → 类 → 方法 → 名称」由外到内依次命中（可跳级、不可倒序），例如「feed table」；也可直接粘贴 A>B>C 祖先路径。大小写不敏感，单词时与原来一致。\n"
           @"· 搜索范围仅限当前选中 App 已添加的规则，切换顶部滚轮会清空关键词。全站其它搜索框（应用选择、导出范围、类/方法选择器、全局类扫描、AI 关注目标）使用同一套语法。\n\n",
           bodyFont, secondary, 14);

    append(@"三、智能识别中心\n", headingFont, primary, 4);
    append(@"在目标 App 的 FLEX 面板中选中一个界面元素后，点「智能识别中心（概览 / 地图 / 方法 / 全局类 / SDK）」即可一站式完成识别，无需再逐个入口试：\n"
           @"· 概览：类名 / 位置 / 自身评分 / 兄弟关系，已有规则时直接显示「已有规则」状态，可一键查看规则列表。\n"
           @"· 元素地图：父链 → 当前 → 子树关键点一张图展示，点击 ⓘ 可展开 / 折叠子节点；已加过规则的元素会标「已添加」。\n"
           @"· 方法候选：只展示相关度最高的前 8 条，可进入完整 METHODS 选择器批量添加。\n"
           @"· 全局类：主程序 / 内嵌 Framework / 广告 SDK 三组深度扫描（不再限制 150 条），支持搜索、分批加载、扫描中随时停止。\n"
           @"· 广告 SDK：默认只显示当前 App 真实集成且尚未添加的预设；已添加的显示数量，停用过的可一键重新启用。\n"
           @"· 联动：同一元素 / 方法 / 全局类 / SDK 添加过规则后，再次识别会标「已添加（启用中 / 已停用）」，重复添加不会产生重复规则，而是更新或重新启用。\n\n",
           bodyFont, secondary, 14);

    append(@"四、信息流随机广告\n", headingFont, primary, 4);
    append(@"广告与普通内容共用一个 cell 类和同一个数据源时，优先按下面的顺序处理：\n"
           @"1. 找广告标记 getter（如 isAd、isAdvertisement），覆盖返回值为 NO。\n"
           @"2. 找数据源 getter（如 items、dataList、models），使用「过滤广告条目」，按 isAd / adType 等 KVC 字段剔除广告，行数会同步减少，不会留空行。\n"
           @"3. 广告 SDK 容器（GAD、穿山甲、优量汇等）可用「自动清扫广告子视图」或「广告 SDK 一键拦截」。\n"
           @"4. 最后才考虑改行数或数据源方法，容易造成错位或滑动崩溃。\n"
           @"注意：Swift 非 NSObject 模型、私有字段名不匹配、App 直接读 ivar 时，过滤可能无效。\n\n",
           bodyFont, secondary, 14);

    append(@"五、导入与导出\n", headingFont, primary, 4);
    append(@"路径：底部「导入导出」页（订阅源、规则导入 / 导出 / 复制全部集中在这里）。\n"
           @"· 导出本地规则（文件）：点击后弹出选择框，默认勾选「全部本地规则」，直接点「导出」即生成 JSON 文件并调起系统分享，可发送到微信、QQ、AirDrop 或文件 App。\n"
           @"· 只导出某个 App：在选择框里切到「仅指定 App」，点选已有规则的 App 再导出；文件名会带上 App 名称，内容仍是顶层规则数组，可原样用「从文件导入规则」导回。\n"
           @"· 复制规则 JSON 到剪贴板：复制全部本地规则，适合直接粘贴保存。\n"
           @"· 导入支持剪贴板、文件和 Flex3 补丁 plist；导入前会进入预览页，可逐条勾选。\n"
           @"· 合并规则时按同 UUID 或同目标去重，并保留本地的启停和置顶状态。\n\n",
           bodyFont, secondary, 14);

    append(@"六、设置\n", headingFont, primary, 4);
    append(@"· 默认规则：选择 Hook 引擎策略（Substrate / 内置等）和 FLEX UI 加载时机（窗口就绪 / 手势）。\n"
           @"· 应用列表：显示系统应用开关、手动输入 Bundle ID 添加应用、一键关闭所有应用的 FLEX 面板。\n"
           @"· 路径诊断：查看规则文件和偏好文件的实际路径，支持一键清理或清理并重建诊断文件。\n"
           @"· 规则修改、应用开关变更后，建议从后台退出目标 App 再打开，确保 Hook 重新安装。\n\n",
           bodyFont, secondary, 14);

    append(@"七、常见问题\n", headingFont, primary, 4);
    append(@"· 规则显示「本次未命中」：目标 App 尚未触发该代码，或规则加完后相关界面没有再次出现。\n"
           @"· 隐藏后仍留空行：优先使用「过滤广告条目」而不是只隐藏视图。\n"
           @"· 修改规则后无变化：确认目标 App 已重启，且应用的补丁开关处于打开状态。\n"
           @"· 升级 App 后规则失效：类名或方法名可能已变化，重新用智能分析定位。\n"
           @"· 需要完整日志：设置 → 路径诊断，复制或分享报告。\n\n",
           bodyFont, secondary, 14);

    append(@"示例：过滤信息流广告\n", headingFont, primary, 4);
    append(@"数据源：NSArray *items = [dataManager feedItems];\n"
           @"规则：FLEXingRuleActionFilterAdItems，广告字段：isAd,adType\n",
           codeFont, secondary, 6);

    return document;
}

#pragma mark - 分享

- (void)shareDocument {
    UIActivityViewController *activity =
        [[UIActivityViewController alloc] initWithActivityItems:@[self.textView.text ?: @""]
                                         applicationActivities:nil];
    activity.popoverPresentationController.barButtonItem = self.navigationItem.rightBarButtonItem;
    [self presentViewController:activity animated:YES completion:nil];
}

@end
