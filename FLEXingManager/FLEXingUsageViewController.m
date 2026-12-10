//
//  FLEXingUsageViewController.m
//  FLEXingManager
//
//  设置页的「使用说明」入口：完整功能说明文档，而不是弹窗式提示。
//

#import "FLEXingUsageViewController.h"
#import "../Shared/FLEXingNoticePanel.h"
#import "../Shared/FLEXingShareCenter.h"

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
    append(@"FLEXing 由「管理 App」和「目标 App 内的 FLEX 面板」两部分组成。管理 App 固定四页：首页 / 测试台 / 导入导出 / 设置，负责配置、规则维护与诊断；目标 App 里的 FLEX 面板负责运行时定位界面、创建规则、扫描广告和导出 AI 分析包。\n\n"
           @"当前版本的重点能力：FLEX 底部工具栏 ads 的「全局广告探索」（14 维评分 + 深度扫描 + 一键清扫落盘，支持用户主动导入外部情报库）、「启动广告备用跳过」与成功位置记忆抢跑、FLEX Globals 的「导出AI分析包 / 规则回导 / 识别诊断 / 规则检查」、选中元素后的「智能识别中心」（含广告控制链与行为观察）、WKWebView CSS 选择器隐藏网页广告，以及设置里的「注入诊断 / 规则检查」。外部情报库默认空库、需自己导入；自定义域名拦截入口已下线，不要再找它。\n\n",
           bodyFont, secondary, 14);

    append(@"一、首页与应用设置\n", headingFont, primary, 4);
    append(@"· 顶部展示运行状态、已授权 App 数量、规则总数、已启用规则和订阅规则数量。\n"
           @"· 「已授权 App」= 列表里插件会真正工作的应用数量。1.7.28 起插件改为「显式准入」：从没在「应用加载」里勾选过、也没有规则的 App 在启动时直接跳过，不装任何钩子，不受插件影响。\n"
           @"· 「已添加应用」按首次添加顺序列出：只要在「应用加载」里勾选过，无论有没有规则都会显示（没规则时标「尚未添加规则」）；有规则的 App 也会保留。每行显示授权状态与规则数 / 启用数，右侧开关控制该应用的「去广告 / Hook 规则」。\n"
           @"· 右上角「+」进入应用选择页，搜索或点击应用即可添加；添加后要从后台彻底退出目标 App 再打开，插件才会重新加载。取消勾选会同时关掉该 App 的规则开关。\n"
           @"· 点应用进入单 App 设置，共四区：基本控制（FLEX 状态、自动打开）、Hook 与加载（Hook 引擎策略、FLEX UI 加载时机、启动广告备用跳过、清除本 App 跳过位置、列表占位自愈、广告类族记忆）、规则、备注。右上角「+」可直接启动目标 App。\n\n",
           bodyFont, secondary, 14);

    append(@"二、测试台与搜索语法\n", headingFont, primary, 4);
    append(@"顶部 App 图标滚轮只列出有规则的 App，正中间的图标即选中项，左右两侧图标以它为中心对称。App 多到能占满一屏时首尾相接循环滚动、可以一直往任意方向滑；App 少到占不满一屏时不循环，整组水平居中对称平铺，点选即切换；再点一次当前已选中的图标会直接启动该 App。默认停在最近添加规则的 App；此后按「规则内容指纹」感知哪个 App 的规则刚变过（本页 / 应用设置 / 导入 / 目标 App 内新建都算）并自动切过去，概况行会提示几秒，搜索和多选时不抢焦点。滚轮下方有可收起的 FLEX 快速开关，切换 App 自动同步，并与「首页 → 点 App → 基本控制」的 FLEX 状态共用配置。\n"
           @"· 下方只显示当前 App 的规则，默认展开不收纳。规则行副标题依次展示：命中统计、条件、置顶、动作、目标、层级、安装状态。\n"
           @"· 分组头右侧「…」菜单可收纳该组、倒序显示规则、删除该 App 全部规则。倒序时非置顶规则按添加倒序排列（最新加的排最前，置顶仍固定最上），带勾选态且自动记忆，下次进入沿用；列表上方没有单独的顺序切换条。\n"
           @"· 左滑规则可创建副本或删除，置顶也在左滑菜单里；置顶后固定在最前面、用浅橙底标识，避免误删。长按规则行可复制规则 JSON。多选沿用 iOS 原生交互：两指拖动或编辑态沿勾选框单指滑选，轻点逐行单选。\n"
           @"· 命中统计来自目标 App 的本次运行：至少启动一次目标 App 并触发对应代码后才会增长；重启目标 App 后重新计数。\n"
           @"· 安装状态：已安装 / 类未加载 / 方法不存在 / Hook 失败 / 签名不一致 / 需重启生效。\n"
           @"· 规则类型：L1 方法级（返回值、改参数、跳过方法、过滤广告条目、持久隐藏），L2 视图级（隐藏、透明、禁用交互、移除、坍陷 Cell 内容视图），L3 布局级（回收约束 / 行高 / Frame，旧动作仅兼容保留）。\n"
           @"· 搜索框支持空格分层：多个词按「窗口 → 祖先链 → 类 → 方法 → 名称」由外到内依次命中（可跳级、不可倒序），例如「feed table」；也可直接粘贴 A>B>C 祖先路径，大小写不敏感，单词时与原来一致。\n"
           @"· 搜索范围仅限当前选中 App 已添加的规则，切换顶部滚轮会清空关键词；当前 App 0 命中而别的 App 有命中时，空态直接列出那些 App，点一行即切过去且保留关键词。全站其它自研搜索框（应用选择、导出范围、类/方法选择器、全局类扫描、AI 关注目标）使用同一套语法；FLEX 自带浏览器的搜索不接入。\n\n",
           bodyFont, secondary, 14);

    append(@"三、目标 App 内的入口\n", headingFont, primary, 4);
    append(@"· 三指长按屏幕约 0.5 秒呼出 FLEX 面板；也可以在该 App 设置里打开「自动打开 FLEX」，进入即显示。\n"
           @"· FLEX → Globals 里有五个并列入口：「FlexPatch 规则」打开当前 App 的规则编辑器；「FlexPatch — 导出AI分析包」导出界面分析树 / 导入 AI 规则；「FlexPatch — 对当前视图创建规则」直接抓取前台视图起草规则；「FlexPatch — 识别诊断」导出几 KB 的判定证据（哪个类被当成广告、哪个出口剔了几条、哪些类像广告但没被覆盖），广告漏判时先看这个，不必再导几十 MB 的分析包；「FlexPatch — 规则检查」看每条规则命中后广告是不是真的消失了，空白 / 无效优先显示。\n"
           @"· FLEX 底部工具栏的「ads」按钮进入「全局广告探索」，整页扫描当前 App 所有窗口的视图树并一键清扫。\n"
           @"· 在视图层级里选中一个元素后，可用「智能识别中心」一站式识别，无需逐个入口试。\n\n",
           bodyFont, secondary, 14);

    append(@"四、智能识别中心\n", headingFont, primary, 4);
    append(@"在目标 App 的 FLEX 面板中选中一个界面元素后，点「智能识别中心」，从上到下六个区块：\n"
           @"· 概览：类名 / 位置 / 自身评分 / 兄弟关系，已有规则时直接显示「已有规则」状态，可一键查看规则列表。\n"
           @"· 元素地图：父链 → 当前 → 子树关键点一张图展示，点击 ⓘ 可展开 / 折叠子节点；已加过规则的元素会标「已添加」。\n"
           @"· 广告控制链：只读枚举 UIControl 的文案、Target 类与 Action selector，展示「控件 → Target → Action」关系，用来定位插入式广告的点击链；候选需二次确认才进入规则编辑器，绝不模拟点击、不自动落规则。\n"
           @"· 方法候选：只展示相关度最高的前 8 条；点「查看全部」会复用同一份完整候选数组，不会出现另一套排序。\n"
           @"· 全局类：主程序 / 内嵌 Framework / 广告 SDK 三组深度扫描（不再限制 150 条），支持搜索、分批加载、扫描中随时停止；重复打开会命中缓存，秒开。\n"
           @"· 广告 SDK：默认只显示当前 App 真实集成且尚未添加的预设；已添加的显示数量，停用过的可一键重新启用。\n"
           @"· 深度行为观察：识别中心可开启 45 秒有界观察，在 App 内切换 2 个以上页面后结束，让跨页面 / 生灭 / 倒计时等行为证据参与评分；退出页面即停止采样。\n"
           @"· 联动：同一元素 / 方法 / 全局类 / SDK 添加过规则后，再次识别会标「已添加（启用中 / 已停用）」，重复添加不会产生重复规则，而是更新或重新启用。删除规则不会自动记为「误判」，只有在识别中心明确确认才会写入负样本。\n\n",
           bodyFont, secondary, 14);

    append(@"五、全局广告探索（FLEX 工具栏 ads）\n", headingFont, primary, 4);
    append(@"· 分两块：视图控制点 / 全局方法·数据控制点。基础扫描分批进行，页头显示扫描节点数、耗时、进度与多维证据介入数，可随时「停止」。清单支持两指拖动 / 编辑态沿勾选框滑选的 iOS 原生多选，清扫选中按当前勾选批量处理。\n"
           @"· 评分采用 14 维组权重：类名与 SDK 指纹、祖先链、内部元素配方、标准广告位尺寸、窗口层级、子树形态、兄弟复现、页面切换 / 倒计时时序、跨页面复现、文本、交互反射、采纳率历史，另有保护闸门；分档为 30（疑似）/ 60（较高概率）/ 80（高置信）。业务正向词与保护名单会钳制总分，避免误杀正常内容。\n"
           @"· 清单只收 ≥80、无证据冲突、非临时 / 纯数据层的高置信项，默认全勾选；观察档、可疑档、冲突项、共用 Cell 类不进清单。宽内容宿主 / 混合容器会下钻到广告子视图锚点重新打分，Cell 内锚点只折叠 contentView，不改 Cell 自身的 hidden / alpha，避免复用带走状态。\n"
           @"· 右上角「深度扫描」：手动开启 45 秒有界观察窗，采集宿主页面切换、广告生灭重载、倒计时递减和自动消失；点「停止观察」或关闭页面立即结束，不常驻、不修改任何全局方法。完成后自动重扫并更新分档；未覆盖 2 个以上宿主页面时记「未采集」，不反向扣分。\n"
           @"· 外部情报库：默认空库，插件不内置任何第三方 App 专属规则。点页头「外部情报」可从文件导入 JSON / plist（支持原始 FLEXing.ExternalAdRules/v2 与归一化 FLEXing.ExternalAdLexicon/v1），只取广告类与数据层模板，跳过越狱检测 / 破解 / 会员开关；由情报生成的规则一律默认停用、需人工核对。菜单里还能查看「数据出口观察」（只读，定位广告数据从哪个方法 / 模型进入页面），并对导入过配置键的 App 开关「广告配置改写」（把服务端广告开关置 0，可随时关闭）。\n"
           @"· 底部「清扫选中」会先确认，再即时隐藏并把规则按 bundleID 落盘（备注 [全局广告探索]、名称前缀 全局广告清扫 ·）；启动 / 插屏广告会先试跳过、失败再隐藏。清扫采纳与删除规则会写入采纳率历史，同一指纹样本 ≥2 次才参与后续评分。规则页 / 方法选择器增删启停后，探索页会自动刷新「已添加」标记，并保留当前勾选。\n"
           @"· 撤销功能已移除：想回退请到管理 App 的测试台或单 App 设置里删除对应规则。若页头提示仍有旧规则在隐藏混合容器，请手动删除后重新清扫。\n\n",
           bodyFont, secondary, 14);

    append(@"六、启动广告备用跳过与位置记忆\n", headingFont, primary, 4);
    append(@"· 广告类族记忆：插件把「类名本身就带广告语义、且确实剔掉过广告条目」的类记在目标 App 自己的容器里，下次同一广告位换样式子类（大图 / 竖图 / 视频 / 图集）时按类族（父链）直接命中，不再依赖词表，也就不必每次导分析包。注意：你在测试台批量加的规则不算证据——那些规则本身可能连你自己都不知道作用，所以规则安装不会写入记忆；只有类名硬证据、或你手动标记的类才会进记忆。入口：单 App 设置「Hook 与加载 → 广告类族记忆」，可手动把某一族标为广告，也可标为「这不是广告」进白名单（优先级最高、随时可撤销）。\n\n",
           bodyFont, secondary, 14);

    append(@"· 默认关闭。三个开关入口：全局广告探索页右上角「备用跳过」、管理 App「设置 → 默认规则 → 启动广告备用跳过」、单 App 设置「Hook 与加载 → 启动广告备用跳过」（单 App 覆盖全局）。只开它、关掉 FLEX 面板与规则也能工作，不加载 FLEX UI、不装规则、不改任何已落盘规则。\n"
           @"· 开启后冷启动 10 秒窗口内：文字一出现 / 视图一入窗就由事件钩子即时触发，另有每 0.3 秒一次的有界扫描兜底；文本采集覆盖 UIKit 属性、自定义组件、CATextLayer、无障碍文案四条通道。触发手段包含合成触摸、WKWebView 脚本、OCR 与 HID，均有次数上限；进程启动 3 秒内绝不对网页执行 JavaScript。\n"
           @"· 命中后要等下一轮确认广告真的消失才算成功，打偏一次会换通道重试，不会就此停止识别。\n"
           @"· 位置记忆 = 记忆抢跑 + 识别保底 + 成功自动校准：只有确认成功后才把跳过按钮坐标写入目标 App 容器；下次冷启动在广告刚出现时按记忆精确坐标先点一次（3 秒窗口、最多 2 次、尺寸与方向校验），识别通道仍全程兜底，成功后自动校准，按钮位置变了可自愈。打偏的坐标永远不会固化。\n"
           @"· 按钮位置彻底变动或出现误点，可在全局设置「清除已学习的跳过位置」或单 App 设置「清除本 App 跳过位置」重置；清除只写时间戳令牌，不跨容器删文件。确认框会显示已学习的 App 数量与容器自检结果。\n"
           @"· 排查：设置 → 注入诊断，看 adskip.config.* / adskip.hooks.* / adskip.scan.* / adskip.learned.*；学习记录由注入进程写在目标 App 容器，管理 App 扫全部容器读取，所以显示「未学习」时先确认真的是一次成功跳过。\n",
           bodyFont, secondary, 14);

    append(@"七、AI 分析包与规则回导\n", headingFont, primary, 4);
    append(@"· 入口：FLEX → Globals →「FlexPatch — 导出AI分析包」。采集页只保留四项：关注目标（可「选取当前页面 UI」或「搜索添加类」）、一句话描述、在 JSON 中嵌入截图、文本脱敏（手机号 / 邮箱 / 证件号）。\n"
           @"· 输出是单个树形 JSON，不是压缩包：完整视图树、全部已加载类索引、关注类的完整方法与成员、ViewController 内部对象、规则规范与正反示例。分阶段采集，页面显示阶段进度、耗时，可随时取消，带超时与硬预算；不联网、不上传，也不会解引用任意 ivar 对象。\n"
           @"· 同页右上角「导入规则」可回导 AI 生成的 rules.json，但必须先在本页完成一次采集：校验器会重查类 / 方法 / typeEncoding / 视图树节点和规则字段，且要求输出与本地规则导出完全同构（顶层数组、数值枚举、schema=1、固定字段名），不接受旧版 envelope 或字符串枚举。\n"
           @"· 导入预览可逐条勾选，高风险动作需二次确认；AI 规则一律默认禁用，请在目标 App 真机逐条验证后手动启用。普通规则导出不受影响，仍是原 JSON + 系统分享。\n\n",
           bodyFont, secondary, 14);

    append(@"八、网页广告与信息流随机广告\n", headingFont, primary, 4);
    append(@"网页广告：在 FLEX 里点选广告所在屏幕坐标，会做一次只读 DOM 命中探测，给出精确 CSS 选择器；确认后生成「网页广告隐藏（WKWebView DOM）」规则，靠 CSS 注入隐藏，规则修改近乎即时生效。启动 3 秒窗口内只登记延迟任务、不执行 JavaScript（已验证的崩溃防护），3 秒内的 H5 开屏由 OCR / HID 通道覆盖。域名探测与自定义域名拦截入口已下线，探测不会自动写名单、也不会自动开启拦截。\n\n"
           @"信息流随机广告与普通内容共用一个 cell 类和同一个数据源时，优先按下面的顺序处理：\n"
           @"1. 找广告标记 getter（如 isAd、isAdvertisement），覆盖返回值为 NO。\n"
           @"2. 找数据源 getter（如 items、dataList、models），使用「过滤广告条目」，按 isAd / adType 等 KVC 字段剔除广告，行数会同步减少，不会留空行。\n"
           @"3. 广告 SDK 容器（GAD、穿山甲、优量汇等）可用「自动清扫广告子视图」或「广告 SDK 一键拦截」；共用 Cell 时优先用探索页生成的 F5 折叠规则。\n"
           @"4. 最后才考虑改行数或数据源方法，容易造成错位或滑动崩溃。\n"
           @"注意：Swift 非 NSObject 模型、私有字段名不匹配、App 直接读 ivar 时，过滤可能无效。\n\n",
           bodyFont, secondary, 14);

    append(@"九、导入导出\n", headingFont, primary, 4);
    append(@"路径：底部「导入导出」页（订阅源、规则导入 / 导出 / 复制全部集中在这里，其它页面不再放重复入口）。\n"
           @"· 规则统计：本地 / 订阅缓存条数，执行时自动合并去重；「刷新全部订阅源」逐个拉取已启用的 HTTPS 源，右上角「+」可添加订阅源。\n"
           @"· 导出本地规则（文件）：弹出选择框，默认勾选「全部本地规则」，直接点「导出」即生成 FLEXingRules-*.json；随后弹出分享菜单，可选「系统分享面板」（微信 / QQ / AirDrop / 拷贝）或「存储到「文件」App」。系统面板的「更多」一层在 1.7.17 起已修复；需要落盘到电脑或网盘时走「存储到文件」更省事。\n"
           @"· 只导出某个 App：在选择框里切到「仅指定 App」，点选已有规则的 App 再导出；文件名带上 App 名称，内容仍是顶层规则数组，可原样导回。\n"
           @"· 复制规则 JSON 到剪贴板：复制全部本地规则，适合直接粘贴保存。\n"
           @"· 分享收件箱：在相册 / 文件 / 其它 App 里点「分享」→「更多」→「分享到 FLEXing」，内容先存进收件箱；回到本页点「分享收件箱」选择文件即可预览导入（支持 .json / .plist，可一键清空）。\n"
           @"· 导入支持剪贴板、文件、Flex3 补丁 plist、分享收件箱；导入前进入预览页逐条勾选，按同 UUID 或同目标去重，并保留本地的启停和置顶状态。\n\n",
           bodyFont, secondary, 14);

    append(@"十、设置与诊断\n", headingFont, primary, 4);
    append(@"设置页共四区：\n"
           @"· 默认规则（5 行）：Hook 引擎策略、FLEX UI 加载时机、启动广告备用跳过、清除已学习的跳过位置、列表占位自愈（广告隐藏后的空白行自动收掉）。\n"
           @"· 应用列表（3 行）：显示系统应用、手动输入 Bundle ID 添加应用、一键关闭所有应用的 FLEX 面板（补丁开关不变）。\n"
           @"· 数据与诊断（8 行）：规则数量、从目标 App 导入（扫沙盒同步其新建规则）、路径诊断、本地规则文件路径、偏好设置文件路径、注入诊断、规则检查（看每条规则命中后广告是否真的消失）、注入诊断 trace 总开关（默认开，关闭后停止写启动日志，下次冷启动生效）。\n"
           @"· 关于（3 行）：版本、GitHub 仓库、本使用说明（右上角分享按钮可导出全文）。\n\n"
           @"路径诊断：查看共享路径写测试、各容器规则文件自检、导入执行结果、目标 App 容器诊断，右上角的清理按钮可「清理全部诊断文件」或「清理并重建当前报告」。\n\n"
           @"注入诊断：先点「清空」→ 从后台彻底退出目标 App → 重新打开 → 回本页刷新。先看「写入路径自检」：各路径都是「可写=NO」说明是日志落盘失败而不是 tweak 没注入（请把 errno 一起复制出来）；「可写=YES 却仍无 ctor.reached」才考虑注入器层被拒，最常见是 roothide 里对该 App 关闭了 tweak 注入。判定要点：ctor.reached = 已被注入；skip.* = %ctor 主动退出并写明原因；ctor.done 且 initialized=YES = FLEX 已加载；adskip.* = 备用跳过；adskip.learned.* = 位置记忆。右上角「复制」可把整份报告发出去排查。\n\n"
           @"规则检查：命中后回看广告是不是真的消失，把空白 / 无效排在前面，并在详情里给出「该换数据层过滤 / F6 没生效 / 结构性留白」等具体建议；支持跨全部 App 查看。\n\n",
           bodyFont, secondary, 14);

    append(@"十一、常见问题\n", headingFont, primary, 4);
    append(@"· 规则显示「本次未命中」：目标 App 尚未触发该代码，或规则加完后相关界面没有再次出现；想确认规则到底有没有用，去 Globals 的「规则检查」看命中后广告是否真的消失。\n"
           @"· 修改规则 / 开关后无变化：确认目标 App 已从后台彻底退出再冷启动，且应用的补丁开关处于打开状态；备用跳过只在冷启动 10 秒窗口工作。\n"
           @"· 隐藏后仍留空行：优先使用「过滤广告条目」或探索页生成的 F5 折叠规则，不要只隐藏视图；列表空白行由「列表占位自愈」在尺寸层收掉。\n"
           @"· 测试台规则顺序不对：分组头「…」菜单里的「倒序」带勾选态，点一下可切换「最新添加的排最前」，选择会自动记住；置顶规则始终在最前。\n"
           @"· 想用别人整理好的广告规则：插件默认空库，到探索页「外部情报」从文件导入 JSON / plist；导入只生成停用的草稿，需逐条核对后启用。\n"
           @"· 升级 App 后规则失效：类名或方法名可能已变化，重新用智能识别中心或全局广告探索定位。\n"
           @"· 某些 App 里 FLEX 完全不出现：先在注入诊断看自检与 ctor.reached，再检查 roothide 是否对该 App 关闭了 tweak 注入；改插件侧配置无法解决。\n"
           @"· 备用跳过成功却显示「未学习」：只有确认广告消失才记坐标；清一次已学习位置后重新冷启动学习。按钮位置变了要手动清除。\n"
           @"· 找不到「自定义域名拦截」：该入口已下线，网页广告请用 CSS 选择器隐藏。\n"
           @"· 分享面板点「更多」闪退：已定位（本进程拿不到 GPU，系统画 App 图标时在 CoreImage 里调空指针），1.7.17 起自动接管成软件渲染，无需设置。仍闪退时到「设置 → 注入诊断」看末尾的 ci.iconctx / ci.guard 与 crash.exception。\n"
           @"· 分享面板里没有「分享到 FLEXing」：扩展随 App 一起安装，需要重启一次 SpringBoard 才会被发现（安装脚本会自动 uicache + 重启 lsd / SpringBoard）。\n"
           @"· 需要完整日志：设置 → 路径诊断 / 注入诊断，复制或分享报告；不想再写启动日志可在「数据与诊断 → 注入诊断 trace」关掉总开关。\n\n",
           bodyFont, secondary, 14);

    append(@"示例：过滤信息流广告\n", headingFont, primary, 4);
    append(@"数据源：NSArray *items = [dataManager feedItems];\n"
           @"规则：FLEXingRuleActionFilterAdItems，广告字段：isAd,adType\n",
           codeFont, secondary, 6);

    return document;
}

#pragma mark - 分享

- (void)shareDocument {
    NSString *text = self.textView.text ?: @"";
    if (text.length == 0) {
        FLEXingShowNotice(@"没有可分享的内容", @"使用说明还在生成，请稍后重试。");
        return;
    }
    FLEXingPresentShareMenu(self, self.view, @[text], text, @"FLEXing 使用说明", nil);
}

@end
