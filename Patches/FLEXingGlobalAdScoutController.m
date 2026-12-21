//
//  FLEXingGlobalAdScoutController.m
//  FlexPatch — 全局广告探索
//
//  本文件是对「已有的全局广告探索」的原地升级，不新增入口、页面或平行功能：
//  入口仍是 FLEX 工具栏 ads → FLEXingRuleBridge → 本控制器，三个分区仍是
//  「视图控制点 / 全局方法·数据控制点 / 潜在广告类」，规则仍按 bundleID 落盘。
//
//  升级点：
//   1) 分层扫描：窗口层 → 视图树 → 可见 Cell → SDK 集成证据 → 运行时类表；
//   2) 多维特征打分：广告标识文本 / 跳过倒计时 / CTA / 角标 / 尺寸占比 /
//      全屏遮罩 / windowLevel / SDK 类名 / 异构 Cell / 负面业务特征；
//   3) 广告类型分类（启动 / 横幅 / 信息流 / 插屏 / 悬浮 / 内嵌）+ 嫌疑度分档；
//   4) 分级屏蔽：类级持久隐藏 / 信息流 Cell 受控折叠 / 触发跳过控件；
//   5) 误杀兜底：只收录 >=80 高置信项（低分 / 冲突不进清单）、共用 Cell 类不生成
//      类级规则、规则特征指纹（App 版本 + 命中理由）便于复核；
//      开启 / 关闭 / 删除规则统一由独立管理 App 负责（本页无撤销入口）；
//   6) 可取消 / 超时自动停止 / 硬预算 / 分批让出主线程 / 扫描统计反馈。
//
//  复用现有能力（不改动它们）：FLEXingElementPriors、FLEXingAdSDKPresets、
//  FLEXingAdControlHeuristics、FLEXingFeedStructureAnalyzer、
//  FLEXingLaunchLifecycleAnalyzer、FLEXingRuleStore、FLEXingRuleInstaller、
//  FLEXingViewEngine。不改 Tweak.xm、不改规则 schema、不改 Makefile、不新增源文件。
//
//  2026-12-06：补齐一次性探索所需的多通道文本采集、倒计时归一化、严格跳过词匹配、
//  可触发视图定位与广告专属关闭方法白名单。所有触发动作都受广告上下文、用户开关、
//  时间窗和次数预算约束；不将通用 close / dismiss / cancel 方法当成可执行白名单。
//
//  2026-12-06 再追加：「触发跳过」比「识别到广告直接不显示」慢一层（要等广告主真的
//  放了可点控件），因此做成默认关闭的可选备用方案。开关经 Shared/FLEXingAppConfig
//  走共享 plist，探索页右上角与管理 App（全局设置页 + 单 App 设置页）均可切换；
//  开启后除本次清扫的即时动作外，还会在冷启动后有界窗口内触发一次跳过（见
//  FLEXingScoutTrySkipVisibleLaunchAd），但不改变落盘规则（仍是 PersistentHidden）。
//
//  2026-12-06：完善备用跳过链路：文案数字归一化、10 秒窗口内的文字 / 入窗事件观察、
//  自绘控件的受限触摸、WKWebView DOM 定位与 OCR / HID 降级。私有符号均动态查找，
//  缺失时静默降级；所有手段只在用户开启备用跳过且满足启动时间窗、广告上下文和次数
//  预算时才可达，不常驻、不调节屏幕亮度。
//
//  2026-12-07 位置记忆：识别成功一次后把跳过按钮的归一化屏幕坐标记下来（确认成功
//  才记，绝不固化打偏坐标）；下次冷启动在广告刚出现时按记忆坐标抢跑投一次合成触摸，
//  识别通道仍全程兜底，成功后自动校准新坐标，按钮位置变动可自愈。记忆只作「加速」，
//  不做「前期识别 / 后期只点坐标」的二选一切换——纯记忆一旦失效就是永久误点。
//  误触防护：启动 3 秒窗口 + 2 次上限 + 屏幕尺寸/方向校验 + 开屏广告上下文 +
//  命中视图必须是右上角小按钮或含跳过文案；抢跑只用合成触摸，不投系统级 HID。
//  记录经 Shared/FLEXingAppConfig 落在目标 App 数据容器，管理 App 用共享重置令牌清除。
//

#import "FLEXingGlobalAdScoutController.h"
#import <objc/runtime.h>
#include <stdlib.h>
#include <math.h>
#import "../Shared/FLEXingUIStyle.h"
#import "../Shared/FLEXingNoticePanel.h"
#import "FLEXingElementPriors.h"
#import "FLEXingElementScorer.h"
#import "FLEXingAdEvidenceModel.h"
#import "FLEXingOcclusionAnalyzer.h"
#import "FLEXingAdSDKPresets.h"
#import "FLEXingAdConfigRewriter.h"
#import "FLEXingDataFlowAnalyzer.h"
#import "FLEXingSmartReport.h"
#import "FLEXingAdControlHeuristics.h"
#import "FLEXingFeedStructureAnalyzer.h"
#import "FLEXingLaunchLifecycleAnalyzer.h"
#import "FLEXingRuleModel.h"
#import "FLEXingRuleStore.h"
#import "FLEXingAdMemory.h"
#import "FLEXingRuleInstaller.h"
#import "FLEXingRuleBridge.h"
#import "FLEXingViewEngine.h"
#import "FLEXingLaunchAdTerminator.h"
#import "Shared/FLEXingExternalAdLexicon.h"
#import "FLEXingAppConfig.h"
#import "Shared/FLEXingConfig.h"
#import <objc/runtime.h>
#import <objc/message.h>
#import <WebKit/WebKit.h>
#import <QuartzCore/QuartzCore.h>
#import <dlfcn.h>
#import <mach/mach_time.h>

// 启动期事件钩子改用 libobjc 的 method_setImplementation（见下方安装段），
// 不再依赖 libsubstrate 的 MSHookMessageEx 弱符号：roothide / ellekit 下该符号
// 可能解析为 NULL，旧版在 dispatch_once 里静默跳过且 once 已消耗，钩子永远装不上。
// 只在备用跳过开关开启、10 秒窗口内安装，窗口结束即还原 IMP。

// 触发后验证登记（实现在「启动期事件钩子」段之前，供网页跳过脚本的异步回调使用，
// 避免 H5 已点中却要等满 10 秒窗口）。
static BOOL FLEXingScoutRegisterPendingSkip(UIView *anchor, NSString *channel);
// 实现在「位置记忆抢跑」段；pending 验证要用它判断开屏广告上下文是否消失。
static BOOL FLEXingScoutHasLaunchAdContext(void);
// 注入总闸：所有「代替用户点击 / 调用」的通道在真正发起前统一过这一关。
// 实现在窗口判定段之后，前向声明让前面定义的底层通道也能调用。
static BOOL FLEXingScoutIsLaunchAdWindow(UIWindow *window);
static UIView *FLEXingScoutVisibleSplashOverlay(UIWindow *window);
static BOOL FLEXingScoutInjectionScopeAllows(UIView *view, UIWindow *window,
                                             NSString *channel, BOOL requireSkipSemantics);
// 实现在窗口判定段；总闸要用它读窗口顶层 VC，故提前声明。
static UIViewController *FLEXingScoutTopViewController(UIViewController *root);
// 2.3.83：自绘触摸跳过控件识别 / 坐标→交互目标解析，前面的跳过目标查找与
// 记忆抢跑段都先用到，统一前向声明。
static BOOL FLEXingScoutViewHandlesCustomTouches(UIView *view);
static BOOL FLEXingScoutViewIsInteractiveTarget(UIView *v);
static UIView *FLEXingScoutResolveTargetAtPoint(UIView *hit, UIWindow *window,
                                                CGPoint pointInWindow);

// 备用跳过武装状态与武装时刻（单调时钟，窗口从「武装」而非「dylib 加载」算起）。
// 注入总闸与所有底层点击通道都要读，统一在文件头部定义，避免隐式声明。
static BOOL gFLEXingLaunchSkipArmed = NO;
static NSTimeInterval gFLEXingLaunchSkipArmedAt = 0;
static BOOL gFLEXingLaunchSkipFired = NO;

#pragma mark - 常量 / 分档 / 动作

// 硬预算：全树扫描有上限，文本子树采集有单视图与全局双上限，扫描有总超时。
static const NSInteger kScoutMaxViews          = 12000;
static const NSInteger kScoutTreeBatch         = 1200;
static const NSInteger kScoutMaxCandidates     = 900;
static const NSInteger kScoutEvaluateBatch     = 150;
static const NSInteger kScoutTextDepth         = 3;
static const NSInteger kScoutTextNodesPerView  = 40;
static const NSInteger kScoutTextBudget        = 32000;
static const NSTimeInterval kScoutTimeout      = 10.0;

// 精准度：区分「容器本身就是广告」与「容器内嵌了一个广告位」。
// 主窗口里占比 >= 55% 且类名无明显广告证据的视图视为内容宿主，不整类屏蔽；
// 同类名重复出现 / 同父兄弟同类视为通用复用模板，同样不整类屏蔽；
// 只把目标下钻到子树里占比 <= 45% 的最小充分广告子视图。
static const NSInteger kScoutMaxPreciseAnchors   = 24;
static const CGFloat   kScoutBroadHostCoverage   = 0.55;
static const CGFloat   kScoutAnchorMaxCoverage   = 0.45;
static const NSInteger kScoutGenericInstanceMin  = 3;
static const NSInteger kScoutMinContentNodes     = 3;

// 多维证据（设计文档 §十 / §十一 的可行子集）：标准广告位、系统控件高度、
// 内部元素配方采样、子树形态阈值、D14 硬钳制分数。
// 全部只影响探索侧画像，不改 FLEXingElementScorer 的总分契约与下游阈值。
static const CGFloat   kScoutAdSizeTolerance       = 4.0;
static const NSInteger kScoutTemplateMaxDepth      = 2;
static const NSInteger kScoutShallowSubtreeDepth   = 3;
static const NSInteger kScoutShallowSubtreeNodes   = 12;
static const NSInteger kScoutDeepSubtreeNodes      = 30;
static const NSInteger kScoutSiblingTemplateMin    = 3;
static const NSInteger kScoutAncestorScanDepth     = 4;
static const NSInteger FLEXingScoutProtectedClamp  = 15;
static const NSInteger FLEXingScoutBusinessClamp   = 40;
// 开屏面积下限：开屏常带状态栏 / 底部安全区留白，拿不到严格的 0.9×0.85，
// 只要整屏形态（≥0.72 面积）且不在滚动列表里就打「开屏形态」证据。
static const CGFloat   kScoutLaunchCoverage       = 0.72;

// SDK 集成证据与「全局方法控制点」都是纯 runtime 类表分析，与当前界面无关。
// 这两步要遍历进程内全部 Objective-C 类，是打开探索页时最重的一段同步工作；
// 进程内按 bundleID 缓存一次，重复打开秒进，也避免每次都长时间占住主线程。
static NSSet<NSString *> *gFLEXingScoutIntegratedClassesCache;
static NSString *gFLEXingScoutIntegratedClassesBundleID;
static NSArray<FLEXingAdControlSuggestion *> *gFLEXingScoutGlobalSuggestionsCache;
static NSString *gFLEXingScoutGlobalSuggestionsBundleID;
static NSArray<NSString *> *gFLEXingScoutStaticClassNamesCache;
static NSString *gFLEXingScoutStaticClassNamesBundleID;
static NSInteger gFLEXingScoutStaticRuntimeClassCount;

/// 规则备注统一前缀：用于「一键清空本 App 探索规则」按前缀识别，避免误删用户手工规则。
static NSString * const kScoutRuleNotePrefix    = @"[全局广告探索]";

typedef NS_ENUM(NSInteger, FLEXingScoutStage) {
    FLEXingScoutStageTree = 0,
    FLEXingScoutStageCells,
    FLEXingScoutStageMethodPoints,
    FLEXingScoutStageStaticClasses,
    FLEXingScoutStageEvaluate,
    FLEXingScoutStageDone,
};

/// 嫌疑度分档：只把「建议屏蔽」默认勾选，其余保留在清单里供人工复核。
typedef NS_ENUM(NSInteger, FLEXingScoutTier) {
    FLEXingScoutTierObserve = 0,    // 30~59：只观察，不落盘
    FLEXingScoutTierSuspect,        // 60~79：可疑，列出但不默认勾选
    FLEXingScoutTierRecommend,      // >=80：建议屏蔽，默认勾选
};

/// 分级屏蔽动作：不同广告类型走不同动作，不再一刀切 hidden。
typedef NS_ENUM(NSInteger, FLEXingScoutAction) {
    FLEXingScoutActionTemporary = 0,      // 仅本次即时隐藏，不落盘（低分 / 冲突 / 共用 Cell）
    FLEXingScoutActionPersistentHide,     // 类级持久隐藏（横幅 / 悬浮 / 内嵌 / 遮罩）
    FLEXingScoutActionCollapseCell,       // 信息流广告 Cell 受控折叠（F5，抗复用）
    FLEXingScoutActionSkipControl,        // 启动 / 插屏：先触发跳过控件，再隐藏遮罩
    FLEXingScoutActionDataLayerOnly,      // 信息流共用 Cell 类：只提示走数据层，不生成类级规则
};

static NSString *FLEXingScoutTypeName(FLEXingAdType type) {
    switch (type) {
        case FLEXingAdTypeLaunch:       return @"启动广告";
        case FLEXingAdTypeFeed:         return @"信息流广告";
        case FLEXingAdTypeBanner:       return @"横幅广告";
        case FLEXingAdTypeInterstitial: return @"插屏广告";
        case FLEXingAdTypeFloating:     return @"悬浮广告";
        case FLEXingAdTypeEmbedded:     return @"内嵌广告";
        default:                        return @"未分类";
    }
}

static NSString *FLEXingScoutTierName(FLEXingScoutTier tier) {
    switch (tier) {
        case FLEXingScoutTierRecommend: return @"建议屏蔽";
        case FLEXingScoutTierSuspect:   return @"可疑·待确认";
        default:                        return @"观察·不自动处理";
    }
}

static NSString *FLEXingScoutActionName(FLEXingScoutAction action, BOOL adSkipFallback) {
    switch (action) {
        case FLEXingScoutActionPersistentHide: return @"隐藏并回收占位，生成类级持久规则";
        case FLEXingScoutActionCollapseCell:   return @"折叠 Cell 内容并收紧高度（抗复用）";
        // 备用跳过默认关闭：直接隐藏（更快）；开启后才先尝试跳过（慢一层，依赖广告主放了控件）。
        case FLEXingScoutActionSkipControl:
            return adSkipFallback
                ? @"备用跳过已开：先调关闭方法 / 触发跳过控件，再隐藏全屏遮罩"
                : @"直接隐藏全屏遮罩（更快）；可开启右上角「备用跳过」再尝试跳过";
        case FLEXingScoutActionDataLayerOnly:  return @"不生成类级规则，请用下方数据层控制点根治";
        default:                               return @"仅本次隐藏，不落盘";
    }
}

#pragma mark - 广告特征词表

/// 明确的广告标识（强证据）。ASCII 词会做边界校验，避免 "AD" 命中 Load/Add/Header。
static NSArray<NSString *> *FLEXingScoutAdMarkerTexts(void) {
    return [FLEXingElementPriors adMarkerTexts];
}
static NSArray<NSString *> *FLEXingScoutNegativeBoundaryTexts(void) {
    return [FLEXingElementPriors negativeBoundaryTexts];
}

/// 强转化 CTA。
static NSArray<NSString *> *FLEXingScoutCTATexts(void) {
    return [FLEXingElementPriors ctaTexts];
}

/// 跳过 / 关闭 / 倒计时。
static NSArray<NSString *> *FLEXingScoutSkipTexts(void) {
    return [FLEXingElementPriors skipTexts];
}

/// 严格跳过词：整串匹配才算，避免「跳过」出现在普通句子里就把任意控件当成跳过按钮。
/// 严格跳过词表；ASCII 单字母 X/x 误命中太多，不收。
static NSArray<NSString *> *FLEXingScoutStrictSkipTexts(void) {
    return [FLEXingElementPriors strictSkipTexts];
}

/// 关闭 / 跳过按钮上的纯符号（很多 App 用图片按钮，只有 × 或 accessibilityLabel 是符号）。
/// 只用于定位目标，不计入 +30 的跳过强证据，避免普通弹窗的 × 把页面推到建议屏蔽档。
static NSArray<NSString *> *FLEXingScoutCloseSymbols(void) {
    return [FLEXingElementPriors closeSymbols];
}

/// 通用广告容器 / SDK 类名指纹（小写，子串命中）。
/// 只作为「这是广告对象」的旁证，不单独构成屏蔽依据。
/// 统一词表已迁入 FLEXingAdEvidenceModel 的 FLEXingAdClassFingerprints，
/// 此处只取 Scout 来源子集（内容与旧表逐项一致，既有判断结果零漂移），
/// 解决设计文档 P7「两份独立名单导致启动场景能识别、全局探索漏判」。
static NSArray<NSString *> *FLEXingScoutAdClassTokens(void) {
    return [FLEXingAdClassFingerprints tokensForSource:FLEXingAdClassFingerprintSourceScout];
}

/// 广告对象自带的结束/关闭方法白名单（精确匹配、无参）。
/// 绝不放宽成前缀匹配，否则 removeFromSuperview / dismissViewControllerAnimated:
/// 这类业务方法容易误调；仅允许广告专属关闭 selector。
static NSSet<NSString *> *FLEXingScoutCloseMethodNames(void) {
    return [FLEXingElementPriors closeMethodNames];
}

/// 方法名里出现这些片段一律不调用（生命周期 / 动画 / 布局 / 代理回调）。
static NSArray<NSString *> *FLEXingScoutBannedMethodTokens(void) {
    static NSArray *list;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        list = @[@"dealloc", @"release", @"observer", @"note", @"animate", @"will",
                 @"did", @"should", @"can", @"layout", @"delegate"];
    });
    return list;
}

static BOOL FLEXingScoutIsAdRelatedClassName(NSString *name) {
    if (name.length == 0) return NO;
    if ([FLEXingAdControlHeuristics classNameLooksLikeAdRelated:name]) return YES;
    NSString *lower = name.lowercaseString;
    for (NSString *t in FLEXingScoutAdClassTokens()) {
        if ([lower containsString:t]) return YES;
    }
    return NO;
}

/// 剥掉倒计时装饰："5s 跳过" / "跳过 3" / "3秒后关闭广告" 清掉数字与
/// s/S/秒/秒后/:/|/空白后应等于严格跳过词。既能识别带倒计时的跳过按钮，
/// 又不会把 "S2 阶段" / "iOS 17" 当成跳过（清洗后是「阶段」/「iOS」）。
static NSString *FLEXingScoutStripCountdown(NSString *text) {
    if (text.length == 0) return @"";
    // 只删「数字 + 可选秒单位」这一段，不能用字符集全局剥 s/S——那样 "Skip"
    // 会被清成 "kip" 从而漏判。参考 AdSkip 的 containsCountdownSkipWord。
    static NSRegularExpression *numRe;
    static NSCharacterSet *sep;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        numRe = [NSRegularExpression regularExpressionWithPattern:
                 @"[0-9]{1,3}\\s*(?:seconds?|secs?|秒后|秒|s)?[:|/]?"
                                                          options:NSRegularExpressionCaseInsensitive
                                                            error:NULL];
        NSMutableCharacterSet *cs = [NSMutableCharacterSet whitespaceAndNewlineCharacterSet];
        [cs addCharactersInString:@":|/"];
        sep = [cs copy];
    });
    NSString *s = [numRe stringByReplacingMatchesInString:text options:0
                                                   range:NSMakeRange(0, text.length)
                                            withTemplate:@""];
    return [[s componentsSeparatedByCharactersInSet:sep] componentsJoinedByString:@""];
}

static BOOL FLEXingScoutCleanMatchesSkipWord(NSString *clean) {
    if (clean.length == 0 || clean.length > 12) return NO;
    NSString *lower = clean.lowercaseString;
    for (NSString *w in FLEXingScoutStrictSkipTexts()) {
        if ([lower isEqualToString:w.lowercaseString]) return YES;
    }
    return NO;
}

static BOOL FLEXingScoutTextMatchesStrictSkip(NSString *text) {
    return FLEXingScoutCleanMatchesSkipWord(FLEXingScoutStripCountdown(text));
}

/// 严格跳过词匹配：中文「跳过 / 跳過」按子串命中，
/// 英文 skip 要求 ASCII 字母数字边界，另外认「>>」与 skip 连写广告词。
/// 2026-12-07 实测补修：把文本清洗掉空格/标点后，「Skip Ad」「Skip Ads」「SkipAD」
/// 会变成 skipad / skipads，旧的纯边界扫描因为 skip 右边紧跟字母 a 而全部漏判——
/// 这是「压根识别不到跳过按钮」的直接原因之一。现在用「前缀 skip + 允许后缀」
/// 的连写词表补上，既认连写又不误伤 skipping / skippable 这类普通单词。
static BOOL FLEXingScoutTextContainsAdSkipWord(NSString *text) {
    if (text.length == 0) return NO;
    NSString *lower = text.lowercaseString;
    if ([lower containsString:@"跳过"] || [lower containsString:@"跳過"] ||
        [lower containsString:@"略过"] || [lower containsString:@"略過"] ||
        [lower containsString:@">>"]) return YES;

    static NSCharacterSet *asciiAlnum;
    static NSArray<NSString *> *skipJoined;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        asciiAlnum = [NSCharacterSet characterSetWithCharactersInString:
            @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"];
        skipJoined = @[@"skip", @"skipad", @"skipads", @"skipadvert", @"skipadvertisement",
                       @"skipnow", @"skipintro", @"skiptutorial", @"skipthis", @"skipvideo",
                       @"skipall", @"跳过广告", @"跳過廣告", @"略过广告", @"略過廣告"];
    });

    // 连写判定：只去空白（保留字母），长度封顶 20，避免长句误命中。
    NSString *compact = [[lower componentsSeparatedByCharactersInSet:
                          [NSCharacterSet whitespaceAndNewlineCharacterSet]]
                         componentsJoinedByString:@""];
    if (compact.length > 0 && compact.length <= 20) {
        NSString *noDigits = [[compact componentsSeparatedByCharactersInSet:
                               [NSCharacterSet decimalDigitCharacterSet]]
                              componentsJoinedByString:@""];
        for (NSString *w in skipJoined) {
            if ([compact isEqualToString:w] || [noDigits isEqualToString:w]) return YES;
        }
    }

    NSRange range = [lower rangeOfString:@"skip"];
    while (range.location != NSNotFound) {
        BOOL leftOK = range.location == 0 ||
                      ![asciiAlnum characterIsMember:[lower characterAtIndex:range.location - 1]];
        NSUInteger end = NSMaxRange(range);
        BOOL rightOK = end >= lower.length ||
                       ![asciiAlnum characterIsMember:[lower characterAtIndex:end]];
        if (leftOK && rightOK) return YES;
        NSRange next = [lower rangeOfString:@"skip" options:0
                                      range:NSMakeRange(end, lower.length - end)];
        if (next.location == NSNotFound) break;
        range = next;
    }
    return NO;
}

/// 倒计时跳过词匹配：先按原文判定（保留空格边界，
/// 「Skip Ad」「Skip »」在这里就能认），再对去数字/空白的连写串判定。
/// 关闭词与纯关闭符号只在广告上下文里认——但「广告上下文」由调用方放宽为
/// 「同窗口出现倒计时/广告标识/CTA 文本」或「右上角小按钮」，不再只看类名。
static BOOL FLEXingScoutTextMatchesAdSkip(NSString *text, BOOL adContext) {
    if (text.length == 0) return NO;
    if (FLEXingScoutTextContainsAdSkipWord(text)) return YES;
    static NSMutableCharacterSet *strip;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        strip = [NSMutableCharacterSet decimalDigitCharacterSet];
        [strip formUnionWithCharacterSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        [strip addCharactersInString:@":|/"];
    });
    NSString *clean = [[text.lowercaseString componentsSeparatedByCharactersInSet:strip]
                       componentsJoinedByString:@""];
    if (FLEXingScoutTextContainsAdSkipWord(clean)) return YES;
    if (!adContext) return NO;
    for (NSString *w in @[@"关闭", @"關閉", @"關闭", @"闭广", @"閉廣", @"close", @"dismiss"]) {
        if ([clean containsString:w]) return YES;
    }
    // 图片关闭按钮的 accessibilityLabel 常只写一个 ×/✕：只在广告上下文里认。
    for (NSString *s in FLEXingScoutCloseSymbols()) {
        if ([clean containsString:s]) return YES;
    }
    return NO;
}

static BOOL FLEXingScoutTextLooksLikeSkipControl(NSString *text) {
    NSString *clean = FLEXingScoutStripCountdown(text);
    if (FLEXingScoutCleanMatchesSkipWord(clean)) return YES;
    for (NSString *s in FLEXingScoutCloseSymbols()) {
        if ([clean isEqualToString:s]) return YES;
    }
    return NO;
}

/// 高价值业务特征（负面证据）：这些视图即便含广告词也不应被自动屏蔽。
static NSArray<NSString *> *FLEXingScoutBusinessClassTokens(void) {
    return [FLEXingElementPriors businessClassTokens];
}

/// ASCII 词边界判断：中文 token 直接按子串命中，英文 token 要求前后不是字母。
static BOOL FLEXingScoutTextHasToken(NSString *text, NSString *token) {
    if (text.length == 0 || token.length == 0) return NO;
    NSRange r = [text rangeOfString:token options:NSCaseInsensitiveSearch];
    if (r.location == NSNotFound) return NO;
    unichar first = [token characterAtIndex:0];
    if (first >= 128) return YES;   // 中文等直接命中
    // 只用 ASCII 字母做边界：中文角标常写成「广告AD」「AD推广」，
    // 若用 letterCharacterSet 会把中文也当字母从而漏判。
    static NSCharacterSet *asciiLetters;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        asciiLetters = [NSCharacterSet characterSetWithCharactersInString:
            @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"];
    });
    if (r.location > 0 && [asciiLetters characterIsMember:[text characterAtIndex:r.location - 1]]) return NO;
    NSUInteger end = NSMaxRange(r);
    if (end < text.length && [asciiLetters characterIsMember:[text characterAtIndex:end]]) return NO;
    return YES;
}

static BOOL FLEXingScoutTextMatchesAny(NSString *text, NSArray<NSString *> *tokens, BOOL boundary) {
    if (text.length == 0) return NO;
    for (NSString *t in tokens) {
        if (boundary ? FLEXingScoutTextHasToken(text, t)
                     : ([text rangeOfString:t options:NSCaseInsensitiveSearch].location != NSNotFound)) {
            return YES;
        }
    }
    return NO;
}

/// "5s" / "3 秒" / "00:05" 之类的倒计时文本。
/// 只认「数字 + 秒单位」或「mm:ss」两种形状，避免 "5 Tips" / "iOS 17" /
/// "S2 阶段" 这类含字母 s 的普通文案被误判成跳过倒计时——skipHits 是 +30 的
/// 强证据，误命中会把普通页面直接推到「建议屏蔽」档，是最需要避免的误杀来源。
static BOOL FLEXingScoutIsCountdownText(NSString *text) {
    NSString *s = [text stringByTrimmingCharactersInSet:
                   [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (s.length == 0 || s.length > 8) return NO;
    static NSRegularExpression *re;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        re = [NSRegularExpression regularExpressionWithPattern:
              @"^[0-9]{1,3}\\s*(?:s|sec|secs|秒|秒后)$|^[0-9]{1,2}:[0-9]{1,2}$"
                                                       options:NSRegularExpressionCaseInsensitive
                                                         error:NULL];
    });
    return [re numberOfMatchesInString:s options:0
                                 range:NSMakeRange(0, s.length)] > 0;
}

/// 右上角跳过按钮只显示秒数（"5" / "5s" / "5 秒"）时的文本判定：既认带单位的倒计时，
/// 也认纯 1~3 位数字（视觉倒计时圆环 / 图片按钮）。只用在「广告上下文 + 右上角几何」
/// 或「广告窗口的像素 OCR」里，不能当通用广告信号，避免把列表角标数字误当倒计时。
static BOOL FLEXingScoutTextLooksLikeCountdownValue(NSString *text) {
    if (text.length == 0) return NO;
    NSString *s = [text stringByTrimmingCharactersInSet:
                   [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (s.length == 0) return NO;
    if (FLEXingScoutIsCountdownText(s)) return YES;
    if (s.length > 3) return NO;
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if (c < '0' || c > '9') return NO;
    }
    return YES;
}

/// 窗口内文本是否构成「这是开屏广告」的信号：倒计时 / 广告标识 / 强转化 CTA。
/// 2026-12-07 补：旧实现把「关闭 / × / close」的准入绑死在「当前 view 类名带广告词
/// 或独立提升层级窗口」上，而开屏跳过按钮通常是盖在 Normal 主 window 上的普通
/// UIButton / UILabel，两个条件恒为 NO → 这类按钮永远识别不到。现在只要同窗口
/// 出现倒计时或「广告 / Sponsored / 立即下载」之类文本，就允许认关闭词。
static BOOL FLEXingScoutTextIsAdSignal(NSString *text) {
    if (text.length == 0) return NO;
    if (FLEXingScoutTextMatchesAny(text, FLEXingScoutNegativeBoundaryTexts(), NO)) return NO;
    if (FLEXingScoutIsCountdownText(text)) return YES;
    if (FLEXingScoutTextMatchesAny(text, FLEXingScoutAdMarkerTexts(), YES)) return YES;
    if (FLEXingScoutTextMatchesAny(text, FLEXingScoutCTATexts(), NO)) return YES;
    return NO;
}

/// 开屏「跳过 / 关闭」按钮的典型几何：右上角小按钮（宽 < 34% 屏宽、高 < 12% 屏高）。
/// 纯图片按钮没有文字也没有 accessibilityLabel 时，靠这个几何 + 可交互性定位，
/// 不再依赖类名指纹或提升层级窗口。
static BOOL FLEXingScoutIsSkipCornerView(UIView *view, UIWindow *window) {
    if (!view || !window || view.hidden || view.alpha <= 0.01) return NO;
    CGRect wb = window.bounds;
    if (wb.size.width < 200 || wb.size.height < 300) return NO;
    CGRect r = [view convertRect:view.bounds toView:window];
    if (CGRectIsEmpty(r) || r.size.width <= 0 || r.size.height <= 0) return NO;
    if (r.size.width > wb.size.width * 0.34 || r.size.height > wb.size.height * 0.12) return NO;
    return CGRectGetMidX(r) > wb.size.width * 0.55 &&
           CGRectGetMidY(r) < wb.size.height * 0.30;
}

/// 自定义文本组件兜底通道：YYLabel / ASTextNode / 自绘 SkipButton 这类控件
/// 不继承 UIKit 文本类，只读它们的固定文本属性白名单。@try 包住 KVC，
/// 不遍历 ivar、不做任意对象解引用，失败静默返回 nil。
static NSString *FLEXingScoutCustomText(id object) {
    static NSArray<NSString *> *keys;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keys = @[@"text", @"attributedText", @"currentTitle",
                 @"currentAttributedTitle", @"title", @"stringValue", @"titleLabel"];
    });
    for (NSString *key in keys) {
        @try {
            id value = [object valueForKey:key];
            NSString *s = nil;
            if ([value isKindOfClass:NSString.class]) {
                s = (NSString *)value;
            } else if ([value isKindOfClass:NSAttributedString.class]) {
                s = [(NSAttributedString *)value string];
            } else if ([value isKindOfClass:UILabel.class]) {
                UILabel *label = (UILabel *)value;
                s = label.text.length > 0 ? label.text : label.attributedText.string;
            }
            if (s.length > 0 && s.length <= 64) return s;
        } @catch (__unused NSException *e) { }
    }
    return nil;
}

/// CATextLayer 通道：SwiftUI / AsyncDisplayKit / 自绘开屏常把「跳过」画在 layer 上，
/// UIView 侧完全读不到文字。只在最多 8 个子 layer 内找，避免无界递归。
static NSString *FLEXingScoutLayerText(UIView *view) {
    CALayer *root = view.layer;
    Class textLayerClass = NSClassFromString(@"CATextLayer");
    if (!root || !textLayerClass) return nil;
    NSMutableString *out = nil;
    NSMutableArray<CALayer *> *stack = [NSMutableArray arrayWithObject:root];
    NSInteger budget = 8;
    while (stack.count > 0 && budget-- > 0) {
        CALayer *layer = stack.lastObject;
        [stack removeLastObject];
        if ([layer isKindOfClass:textLayerClass]) {
            id raw = [(id)layer string];
            NSString *s = nil;
            if ([raw isKindOfClass:NSString.class]) s = (NSString *)raw;
            else if ([raw isKindOfClass:NSAttributedString.class]) s = [(NSAttributedString *)raw string];
            if (s.length > 0 && s.length <= 64) {
                if (!out) out = [NSMutableString string];
                if (out.length > 0) [out appendString:@" "];
                [out appendString:s];
            }
        }
        for (CALayer *sub in layer.sublayers ?: @[]) [stack addObject:sub];
    }
    return out;
}

/// 单个视图的可读文本：UIKit 已知属性 → 自定义组件白名单 KVC → CATextLayer →
/// 无障碍属性。无障碍是「图片按钮 / 自绘控件」的补充通道，AdSkip 也依赖它们。
static NSString *FLEXingScoutTextFromView(UIView *view) {
    NSMutableString *out = nil;
    if ([view isKindOfClass:UILabel.class]) {
        UILabel *label = (UILabel *)view;
        NSString *t = label.text.length > 0 ? label.text : label.attributedText.string;
        if (t.length > 0) out = [t mutableCopy];
    } else if ([view isKindOfClass:UIButton.class]) {
        UIButton *button = (UIButton *)view;
        NSString *t = button.currentTitle.length > 0 ? button.currentTitle
                    : button.currentAttributedTitle.string;
        if (t.length == 0) t = button.titleLabel.text;
        if (t.length > 0) out = [t mutableCopy];
    } else if ([view isKindOfClass:UITextField.class]) {
        NSString *t = [(UITextField *)view text];
        if (t.length > 0) out = [t mutableCopy];
    } else if ([view isKindOfClass:UITextView.class]) {
        NSString *t = [(UITextView *)view text];
        if (t.length > 0) out = [t mutableCopy];
    }

    // 系统基础类已由上面的分支覆盖；只对第三方 / 自定义类做 KVC 探测，
    // 控制 12000 视图扫描时的额外开销。
    if (out.length == 0) {
        NSString *className = NSStringFromClass(view.class) ?: @"";
        BOOL systemBasic = [className hasPrefix:@"UI"] || [className hasPrefix:@"_UI"];
        if (!systemBasic) {
            NSString *custom = FLEXingScoutCustomText(view);
            if (custom.length > 0) out = [custom mutableCopy];
        }
    }
    NSString *layerText = FLEXingScoutLayerText(view);
    if (layerText.length > 0) {
        if (!out) out = [NSMutableString string];
        if (out.length > 0) [out appendString:@" "];
        [out appendString:layerText];
    }
    for (NSString *extra in @[view.accessibilityLabel ?: @"",
                              view.accessibilityValue ?: @"",
                              view.accessibilityHint ?: @""]) {
        if (extra.length == 0) continue;
        if (!out) out = [NSMutableString string];
        if (out.length > 0) [out appendString:@" "];
        [out appendString:extra];
    }
    return out;
}

/// 高价值业务视图判定：输入框 / 滑块 / 进度 / 播放器控制栏 / 导航栏等。
static BOOL FLEXingScoutIsHighValueBusinessView(UIView *view) {
    if ([view isKindOfClass:UITextField.class] ||
        [view isKindOfClass:UITextView.class] ||
        [view isKindOfClass:UISlider.class] ||
        [view isKindOfClass:UISwitch.class] ||
        [view isKindOfClass:UIProgressView.class] ||
        [view isKindOfClass:UISearchBar.class]) return YES;
    NSString *lower = NSStringFromClass(view.class).lowercaseString;
    for (NSString *token in FLEXingScoutBusinessClassTokens()) {
        if ([lower containsString:token]) return YES;
    }
    return NO;
}

/// 跳过目标不再限定 UIControl：自绘广告常把「跳过」画在普通 UIView 上，靠
/// 手势识别器或无障碍元素响应。沿父链找最近的可触发视图（≤5 层）。
static UIView *FLEXingScoutSkipTarget(UIView *from, UIView *stopAt) {
    UIView *cursor = from;
    NSInteger depth = 0;
    while (cursor && depth < 6) {
        if ([cursor isKindOfClass:UIControl.class]) return cursor;
        if (cursor.gestureRecognizers.count > 0) return cursor;
        // 2.3.83：自绘跳过控件（优量汇 UBiXSkipTextView）无 UIControl / 手势，
        // 只在自身/父类 touchesEnded: 里处理点击，同样算可触发目标。
        if (FLEXingScoutViewHandlesCustomTouches(cursor)) return cursor;
        if (cursor == stopAt) return nil;
        cursor = cursor.superview;
        depth++;
    }
    return nil;
}

/// 广告 SDK 常见结构：透明 UIButton 盖在「跳过」文字上，文字 view 自身既不是
/// UIControl 也没有手势，沿父链找不到目标。用命中测试在文字所在坐标找真正
/// 可交互的视图（UIControl / 手势），作为 skipTarget 失败后的兜底。
static UIView *FLEXingScoutInteractiveTargetAtText(UIView *textView, UIView *stopAt) {
    UIView *root = stopAt ?: textView.window;
    if (!root || !textView) return nil;
    CGRect rect = [textView convertRect:textView.bounds toView:root];
    CGPoint center = CGPointMake(CGRectGetMidX(rect), CGRectGetMidY(rect));
    UIView *hit = [root hitTest:center withEvent:nil];
    if (!hit || hit == textView) return nil;

    UIView *cursor = hit;
    NSInteger depth = 0;
    while (cursor && depth < 6) {
        if ([cursor isKindOfClass:UIControl.class] && ((UIControl *)cursor).enabled) return cursor;
        if (cursor.gestureRecognizers.count > 0) return cursor;
        if (FLEXingScoutViewHandlesCustomTouches(cursor)) return cursor;
        if (cursor == stopAt || cursor == root) break;
        cursor = cursor.superview;
        depth++;
    }
    return nil;
}

/// 造一个「逻辑点击」用的 UIEvent。UIGestureRecognizer 的
/// touchesBegan:withEvent: / touchesEnded:withEvent: 会从 event 里取 touches 与时间戳，
/// 传 nil 在部分 SDK 里会直接判无效。UIEvent 没有公开构造器，用 alloc/init + 私有
/// 字段 KVC，任一步不可用就返回 nil，调用方全程 @try。
static UIEvent *FLEXingScoutSyntheticEventForTouches(NSSet *touches) {
    UIEvent *event = nil;
    @try {
        Class eventClass = NSClassFromString(@"UIEvent");
        if (!eventClass) return nil;
        event = [[eventClass alloc] init];
        if (!event) return nil;
    } @catch (__unused NSException *e) { return nil; }
    @try { [event setValue:touches forKey:@"_touches"]; }
    @catch (__unused NSException *e) { }
    @try { [event setValue:@(NSProcessInfo.processInfo.systemUptime) forKey:@"_timestamp"]; }
    @catch (__unused NSException *e) { }
    return event;
}

/// 2.3.79：优量汇 GDT「DL 动态布局」开屏（GDTSplashDLView / GDTDLRootView /
/// GDTDLLabel / GDTAsyncDrawImageView）是整棵自绘模板树，跳过控件没有任何
/// UIControl、没有 UITapGestureRecognizer、也没有 tapSkip 之类的关闭方法。
/// 它只在 GDTDLRootView 上挂一个自定义 UIGestureRecognizer 子类
/// （GDTSystemGestureRecognizer : UIGestureRecognizer），由
/// GDTCustomGestureRecognizerDelegate 回调（customGestureRecognizer:endedWithTouches:andEvent:）
/// 分发 GDTDLRootView 的 doAction: 模板动作。
/// 这条路径既不从 UIView 的 touchesBegan: 走，也没有 _targets/_action：
/// 现有 sendActions / 手势 action / 视图链合成触摸三条通道全都打不中它。
/// 在「备用跳过已武装 + 总闸已放行」的作用域里，把同一次合成触摸按真实顺序
/// 直接投给祖先链上的第三方自定义手势识别器，等价于系统把 UIEvent 交给它。
static void FLEXingScoutDeliverTouchesToCustomGestures(UIView *view, NSSet *touches,
                                                       UIEvent *event, BOOL began) {
    if (!gFLEXingLaunchSkipArmed || !view || touches.count == 0) return;
    UIView *cursor = view;
    NSInteger depth = 0;
    while (cursor && depth < 10) {
        for (UIGestureRecognizer *g in cursor.gestureRecognizers ?: @[]) {
            if (!g.enabled || !g.view) continue;
            NSString *gc = NSStringFromClass(g.class) ?: @"";
            // 系统手势（含 _UISystemGestureGateGestureRecognizer）与
            // UITapGestureRecognizer（已有 target/action 通道）都不在这里投。
            if ([gc hasPrefix:@"UI"] || [gc hasPrefix:@"_UI"] ||
                [gc hasPrefix:@"NS"] || [g isKindOfClass:UITapGestureRecognizer.class]) continue;
            SEL sel = began ? @selector(touchesBegan:withEvent:)
                            : @selector(touchesEnded:withEvent:);
            if (![g respondsToSelector:sel]) continue;
            @try {
                ((void (*)(id, SEL, NSSet *, UIEvent *))objc_msgSend)(g, sel, touches, event);
                if (began) {
                    FLEXingTraceLaunch(@"adskip.dl.gesture",
                        [NSString stringWithFormat:@"%@ -touchesBegan view=%@",
                         gc, NSStringFromClass(cursor.class) ?: @"?"]);
                }
            } @catch (__unused NSException *e) { }
        }
        cursor = cursor.superview;
        depth++;
    }
}

/// 2.3.83：视图自身或其非系统父类是否直接实现了 touchesBegan:/touchesEnded:。
/// 优量汇 UBiX 开屏的跳过控件是 UBiXSkipTextView（继承自 UBiXSkipView），触摸
/// 回调定义在父类 UBiXSkipView 上；旧实现只查对象自身类的 class_copyMethodList，
/// 看不到继承来的 touchesEnded:，于是把合成触摸投给了不可交互的 UILabel 子视图 /
/// 整屏画布，SDK 收到 touch.view 不匹配（或压根没收到）直接忽略 —— 表现为优量汇
/// 这套开屏「OCR / 合成触摸全都不生效，倒计时走完自动结束」。
/// 沿继承链逐层只查 method list（不触发 resolveInstanceMethod:/+initialize），
/// 遇到 UIKit / Foundation 基础类即停。
static BOOL FLEXingScoutViewHandlesCustomTouches(UIView *view) {
    if (!view || ![view isKindOfClass:UIView.class]) return NO;
    NSString *c = NSStringFromClass(view.class) ?: @"";
    if ([c hasPrefix:@"UI"] || [c hasPrefix:@"_UI"] || [c hasPrefix:@"NS"] ||
        [c hasPrefix:@"FLEX"]) return NO;
    Class cls = object_getClass(view);
    NSInteger guard = 0;
    while (cls && guard++ < 6 &&
           cls != UIView.class && cls != UIResponder.class && cls != NSObject.class &&
           cls != UIControl.class && cls != UILabel.class && cls != UIButton.class &&
           cls != UIWindow.class) {
        unsigned int count = 0;
        Method *methods = class_copyMethodList(cls, &count);
        BOOL handles = NO;
        for (unsigned int i = 0; i < count; i++) {
            SEL sel = method_getName(methods[i]);
            if (sel == @selector(touchesEnded:withEvent:) ||
                sel == @selector(touchesBegan:withEvent:)) { handles = YES; break; }
        }
        free(methods);
        if (handles) return YES;
        cls = class_getSuperclass(cls);
    }
    return NO;
}

/// 2.3.80：找坐标处真正负责处理触摸的视图。
/// 自绘模板广告里「跳过」文案常是不可交互的文字视图（UBiX 的 UBiXSkipTextView
/// 内含 UILabel「跳过 2」、优量汇 DL 的 GDTDLLabel），而 touchesEnded:withEvent:
/// 实现在它们的父视图 / 整屏画布类上（UBiXSkipView / GDTDLRootView）。
/// 旧实现把 UITouch.view 设成文字标签、从它开始沿父链投递，SDK 在
/// touchesEnded: 里比对 touch.view / locationInView:self 时不认这个外来 touch，
/// 于是「明明按坐标点下去了却完全没反应」。
/// 只用 class_copyMethodList 比对（绝不对全类表调 class_getInstanceMethod，避免
/// resolveInstanceMethod: / +initialize 抢跑）；2.3.83 起沿继承链比对，能识别
/// UBiXSkipTextView 继承自 UBiXSkipView 的触摸回调，并直接把 touch.view 设成它。
static UIView *FLEXingScoutTouchResponderAtPoint(UIView *view, UIWindow *window,
                                                 CGPoint pointInWindow) {
    if (!view || !window) return nil;
    UIView *hit = [window hitTest:pointInWindow withEvent:nil] ?: view;
    UIView *cursor = hit;
    NSInteger depth = 0;
    while (cursor && cursor != window && depth++ < 6) {
        NSString *c = NSStringFromClass(cursor.class) ?: @"";
        if (!cursor.hidden && cursor.alpha > 0.01 &&
            FLEXingScoutViewHandlesCustomTouches(cursor) &&
            FLEXingScoutInjectionScopeAllows(cursor, window, @"touch.responder", NO)) {
            FLEXingTraceLaunch(@"adskip.touch.responder",
                [NSString stringWithFormat:@"%@ (from %@)",
                 c, NSStringFromClass(view.class) ?: @"?"]);
            return cursor;
        }
        cursor = cursor.superview;
    }
    return nil;
}

/// 造一个「逻辑点击」的 UITouch 并沿 UIResponder 链投递 touchesBegan/touchesEnded。
/// 自绘控件的受限触摸路径：部分广告 SDK 的「跳过」
/// 是自绘按钮——既非 UIControl 也无手势，只在 touchesEnded: 里判断点击，
/// 单纯 sendActions / 调手势 target 根本打不中。复刻它用 KVC 设置私有 ivar：
/// window / view / _locationInWindow / _location / tapCount / phase / timestamp，
/// 全部 @try 兜住，任一步不可用即静默降级，绝不崩溃。
static BOOL FLEXingScoutDirectTouchesOnView(UIView *view, CGPoint pointInWindow) {
    UIWindow *window = view.window;
    if (!view || !window || view.hidden || view.alpha <= 0.01) return NO;
    // 合成触摸最终核验：命中测试可能把这一击交给坐标处的另一个视图（跳过文案上的
    // 透明按钮、或者偏移后落在首页业务按钮上），两者都必须过注入总闸。
    if (gFLEXingLaunchSkipArmed) {
        UIView *hit = [window hitTest:pointInWindow withEvent:nil] ?: view;
        if (!FLEXingScoutInjectionScopeAllows(view, window, @"touch", NO) ||
            !FLEXingScoutInjectionScopeAllows(hit, window, @"touch.hit", NO)) return NO;
    }
    // 2.3.80：把这一击交给坐标处真正实现 touchesEnded:withEvent: 的第三方视图，
    // 而不是文字标签 / 整屏画布。找不到时保持旧行为，不改变既有通道结果。
    // 2.3.83：先看传入 view 自身 / 父链（text label → UBiXSkipTextView），再看
    // hitTest 结果；否则 hitTest 落到整屏画布时会命中画布的 touchesEnded:，
    // 把跳过控件的点击错投给画布（UBiXAdContentView）变成广告点击或无效。
    UIView *deliverView = nil;
    if (FLEXingScoutViewHandlesCustomTouches(view)) {
        deliverView = view;
    } else {
        UIView *c = view.superview;
        NSInteger d = 0;
        while (c && c != window && d++ < 6) {
            if (!c.hidden && c.alpha > 0.01 && FLEXingScoutViewHandlesCustomTouches(c) &&
                FLEXingScoutInjectionScopeAllows(c, window, @"touch.responder", NO)) {
                deliverView = c;
                break;
            }
            c = c.superview;
        }
    }
    if (!deliverView) deliverView = FLEXingScoutTouchResponderAtPoint(view, window, pointInWindow);
    if (!deliverView) deliverView = view;
    FLEXingTraceLaunch(@"adskip.touch.deliver",
        [NSString stringWithFormat:@"deliver=%@ from=%@ @%.0f,%.0f",
         NSStringFromClass(deliverView.class) ?: @"?",
         NSStringFromClass(view.class) ?: @"?",
         pointInWindow.x, pointInWindow.y]);
    BOOL fired = NO;
    @try {
        UITouch *touch = [UITouch new];
        if (!touch) return NO;
        SEL setWindow = NSSelectorFromString(@"setWindow:");
        SEL setView = NSSelectorFromString(@"setView:");
        SEL setTapCount = NSSelectorFromString(@"setTapCount:");
        SEL setPhase = NSSelectorFromString(@"setPhase:");
        SEL setTimestamp = NSSelectorFromString(@"setTimestamp:");
        if ([touch respondsToSelector:setWindow])
            ((void (*)(id, SEL, id))objc_msgSend)(touch, setWindow, window);
        if ([touch respondsToSelector:setView])
            ((void (*)(id, SEL, id))objc_msgSend)(touch, setView, deliverView);
        CGPoint local = [deliverView convertPoint:pointInWindow fromView:window];
        // 逐键容错：不同系统版本 UITouch 私有 ivar 名不同，单个 KVC 抛异常不能
        // 中断整条合成触摸，否则会直接变成「点了没反应」。
        @try { [touch setValue:[NSValue valueWithCGPoint:pointInWindow] forKey:@"_locationInWindow"]; }
        @catch (__unused NSException *le1) { }
        @try { [touch setValue:[NSValue valueWithCGPoint:local] forKey:@"_location"]; }
        @catch (__unused NSException *le2) { }
        if ([touch respondsToSelector:setTapCount])
            ((void (*)(id, SEL, NSUInteger))objc_msgSend)(touch, setTapCount, 1);
        if ([touch respondsToSelector:setTimestamp])
            ((void (*)(id, SEL, double))objc_msgSend)(touch, setTimestamp,
                                                     NSProcessInfo.processInfo.systemUptime);
        NSSet *touches = [NSSet setWithObject:touch];
        UIEvent *beganEvent = FLEXingScoutSyntheticEventForTouches(touches);

        // phase=Began 先投递一次，再改 Ended 投递：与真实点击序列一致。
        // 2.3.80：UIView 链也带 UIEvent（此前恒传 nil，自定义 touchesEnded:withEvent:
        // 读 event 时直接判无效 / 抛异常被 @catch 吞掉，看起来就是「点了没反应」）。
        if ([touch respondsToSelector:setPhase])
            ((void (*)(id, SEL, NSUInteger))objc_msgSend)(touch, setPhase, UITouchPhaseBegan);
        UIView *cursor = deliverView;
        NSInteger depth = 0;
        while (cursor && depth < 8) {
            if ([cursor respondsToSelector:@selector(touchesBegan:withEvent:)])
                [cursor touchesBegan:touches withEvent:beganEvent];
            cursor = cursor.superview;
            depth++;
        }
        FLEXingScoutDeliverTouchesToCustomGestures(deliverView, touches, beganEvent, YES);
        if ([touch respondsToSelector:setPhase])
            ((void (*)(id, SEL, NSUInteger))objc_msgSend)(touch, setPhase, UITouchPhaseEnded);
        UIEvent *endedEvent = FLEXingScoutSyntheticEventForTouches(touches);
        cursor = deliverView;
        depth = 0;
        while (cursor && depth < 8) {
            if ([cursor respondsToSelector:@selector(touchesEnded:withEvent:)])
                [cursor touchesEnded:touches withEvent:endedEvent];
            cursor = cursor.superview;
            depth++;
        }
        FLEXingScoutDeliverTouchesToCustomGestures(deliverView, touches, endedEvent, NO);
        fired = YES;
    } @catch (__unused NSException *e) { fired = NO; }
    return fired;
}

/// 在 view（或其命中测试到的可交互控件）的中心投一次合成触摸。
/// 专治「跳过文案 view 本身没 UIControl / 手势，真正可点的是盖在它上面的透明按钮」。
static BOOL FLEXingScoutSyntheticTapOnView(UIView *view, UIView *stopAt) {
    if (!view || view.hidden || view.alpha <= 0.01) return NO;
    UIWindow *window = view.window;
    if (!window) return NO;
    CGRect rect = [view convertRect:view.bounds toView:window];
    CGPoint point = CGPointMake(CGRectGetMidX(rect), CGRectGetMidY(rect));
    UIView *hit = [window hitTest:point withEvent:nil];
    UIView *target = view;
    if (hit && hit != view) {
        UIView *cursor = hit;
        NSInteger depth = 0;
        while (cursor && depth < 4) {
            if ([cursor isKindOfClass:UIControl.class] ||
                cursor.gestureRecognizers.count > 0) { target = cursor; break; }
            if (cursor == stopAt || cursor == window) break;
            cursor = cursor.superview;
            depth++;
        }
    }
    if (target == view) {
        // 2.3.83：文字视图的父链若存在自绘触摸跳过控件（UBiXSkipTextView），
        // 优先投给它；不把 hitTest 命中的整屏自绘画布当目标。
        UIView *cursor = view.superview;
        NSInteger depth = 0;
        while (cursor && cursor != window && depth++ < 6) {
            if (FLEXingScoutViewHandlesCustomTouches(cursor)) { target = cursor; break; }
            cursor = cursor.superview;
        }
    }
    return FLEXingScoutDirectTouchesOnView(target, point);
}

/// 网页跳过探针：找文案为「跳过/skip（可带 ≤6 字符后缀）」且尺寸
/// ≥15px 的元素，发 touchstart/touchend + click + MouseEvent 四连击，并递归 iframe。
/// 只在进程启动 3 秒安全窗口之后 evaluate——启动期求值会让 WebKit 重入崩溃，
/// 这条门禁来自项目已验证的闪退根因，与「红线」无关，是稳定性硬要求。
static NSString *FLEXingScoutWebSkipScript(void) {
    return @"(function(){function f(doc){var els=doc.querySelectorAll('a,button,div,span,p,li');"
           @"var best=null;for(var i=0;i<els.length;i++){var el=els[i];"
           @"var t=(el.innerText||el.textContent||'').replace(/\\s+/g,'');"
           @"if(t.length<1||t.length>16)continue;"
           @"if(!/^(跳过|跳過|跳过广告|跳過廣告|略过|略過|略过广告|略過廣告|skip)(.{0,6})?$/i.test(t))continue;"
           @"var r=el.getBoundingClientRect();if(r.width<15||r.height<15)continue;"
           @"if(!best||r.top<best.top){best={x:r.left+r.width/2,y:r.top+r.height/2,el:el};}}"
           @"if(best){var e=best.el;try{e.style.pointerEvents='auto';}catch(_){}"
           @"try{var o={identifier:1,target:e,clientX:best.x,clientY:best.y,"
           @"pageX:best.x,pageY:best.y,radiusX:5,radiusY:5,rotationAngle:0,force:1};"
           @"var t=new Touch(o);e.dispatchEvent(new TouchEvent('touchstart',"
           @"{bubbles:true,cancelable:true,touches:[t],targetTouches:[t],changedTouches:[t]}));"
           @"e.dispatchEvent(new TouchEvent('touchend',{bubbles:true,cancelable:true,"
           @"touches:[],targetTouches:[],changedTouches:[t]}));}catch(_){}"
           @"try{e.click();}catch(_){}"
           @"try{e.dispatchEvent(new MouseEvent('click',{bubbles:true,cancelable:true,"
           @"clientX:best.x,clientY:best.y}));}catch(_){}"
           @"return Math.round(best.x)+','+Math.round(best.y);}return '';}"
           @"var r=f(document);if(!r){var fs=document.querySelectorAll('iframe');"
           @"for(var i=0;i<fs.length;i++){try{r=f(fs[i].contentDocument);if(r)break;}catch(_){}}}"
           @"return r;})()";
}

/// 内嵌 WKWebView 广告（内购页 / H5 开屏）的跳过文案由 JS 渲染，原生视图树读不到。
/// 通过 DOM 探针获取命中坐标。进程启动 3 秒内一律跳过
/// （WebKit evaluateJavaScript 在启动期重入会崩溃，这是已验证的防护）。
static BOOL FLEXingScoutTapSkipInWebViews(UIWindow *window) {
    // WebKit 启动期 evaluate 会重入崩溃，这条 3 秒门禁是已验证的稳定性硬要求，
    // 保留；3 秒内的 H5 开屏靠 OCR 读像素 + HID 点坐标覆盖（不碰 WebKit）。
    if (FLEXingProcessElapsedSinceLaunch() <= 3.0) return NO;
    // 主窗口首页里的业务 WebView 不能被注入 JS 探针：只在独立开屏窗口、或主窗口
    // 已确认的整屏开屏容器子树内允许 evaluate（探针会真的发 DOM click）。
    if (gFLEXingLaunchSkipArmed &&
        !FLEXingScoutInjectionScopeAllows(window, window, @"web", NO)) return NO;
    // 33 轮扫描 × N 窗口会刷出大量 evaluate，给进程内一个硬上限。
    static NSInteger webEvalRuns = 0;
    if (webEvalRuns >= 8) return NO;
    NSArray<WKWebView *> *webViews = nil;
    @try {
        NSMutableArray *found = [NSMutableArray array];
        NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:window];
        NSInteger budget = 600;
        while (stack.count > 0 && found.count < 8 && budget-- > 0) {
            UIView *v = stack.lastObject;
            [stack removeLastObject];
            if ([v isKindOfClass:WKWebView.class]) [found addObject:(WKWebView *)v];
            for (UIView *s in v.subviews) [stack addObject:s];
        }
        webViews = found;
    } @catch (__unused NSException *e) { return NO; }
    UIView *overlay = FLEXingScoutIsLaunchAdWindow(window) ? nil :
                      FLEXingScoutVisibleSplashOverlay(window);
    if (overlay) {
        NSMutableArray<WKWebView *> *scoped = [NSMutableArray array];
        for (WKWebView *wv in webViews) {
            if (wv == overlay || [wv isDescendantOfView:overlay]) [scoped addObject:wv];
        }
        webViews = scoped;
    }
    if (webViews.count == 0) return NO;

    FLEXingTraceLaunch(@"adskip.web.run",
        [NSString stringWithFormat:@"count=%lu", (unsigned long)webViews.count]);
    for (WKWebView *webView in webViews) {
        if (webView.hidden || webView.alpha <= 0.01) continue;
        @try {
            webEvalRuns++;
            [webView evaluateJavaScript:FLEXingScoutWebSkipScript()
                      completionHandler:^(id result, __unused NSError *error) {
                if ([result isKindOfClass:NSString.class] && ((NSString *)result).length > 0) {
                    FLEXingTraceLaunch(@"adskip.web.triggered", (NSString *)result);
                    // JS 是异步的：命中后登记待验证，让观察器在下一轮确认收尾，
                    // 而不是继续空转满 33 轮。
                    FLEXingScoutRegisterPendingSkip(webView, @"web.js");
                }
            }];
        } @catch (__unused NSException *e) { }
    }
    return YES;
}

#pragma mark - Vision OCR（像素文字兜底）

/// Vision.framework 未链进 Makefile，全部动态加载：dlopen + NSClassFromString + objc_msgSend。
/// 只加载一次；类缺失（低版本系统 / 越狱环境裁剪）直接静默降级返回 NO。
static BOOL FLEXingScoutLoadVisionClasses(Class *outHandler, Class *outRequest) {
    static dispatch_once_t once;
    static Class handlerCls = Nil, requestCls = Nil;
    dispatch_once(&once, ^{
        if (dlopen("/System/Library/Frameworks/Vision.framework/Vision", RTLD_LAZY)) {
            handlerCls = NSClassFromString(@"VNImageRequestHandler");
            requestCls  = NSClassFromString(@"VNRecognizeTextRequest");
        }
    });
    if (!handlerCls || !requestCls) return NO;
    if (outHandler) *outHandler = handlerCls;
    if (outRequest)  *outRequest  = requestCls;
    return YES;
}

/// 对窗口截图跑 Vision OCR，命中严格跳过文案时把其中心点写回 outPoint（窗口坐标）。
/// 这是视图树文本通道的兜底：Flutter / 自绘引擎 / 图片按钮把「跳过」画进像素时，
/// accessibility / attributedText / CATextLayer 全部读不到，只有 OCR 能识别。
/// 受限 OCR：drawViewHierarchyInRect → VNImageRequestHandler +
/// VNRecognizeTextRequest（recognitionLevel / recognitionLanguages / usesLanguageCorrection）
/// → performRequests:error: 同步执行 → results → topCandidates:1 → string 子串匹配。
/// 全程 @try 兜住；OCR 每窗口每轮最多一次、进程内总次数有上限，命中首个严格文案即停。
static BOOL FLEXingScoutOCRSkipPointInWindow(UIWindow *window, CGPoint *outPoint) {
    if (!window || window.hidden || window.alpha <= 0.01) {
        FLEXingTraceLaunch(@"adskip.ocr.failureStage", @"GATE_REJECTED:invalid-window");
        return NO;
    }
    // UIKit 截图与 hitTest 必须在主线程执行；非主线程调用直接安全降级。
    if (!NSThread.isMainThread) {
        FLEXingTraceLaunch(@"adskip.ocr.failureStage", @"GATE_REJECTED:not-main-thread");
        return NO;
    }
    // 2.3.82：OCR 独立预算 + 分层节流。原实现截图/识别失败也会先扣预算，且两条通道
    // 共用 60 次进程内上限；现在只有「Vision 真正执行成功」才计预算，失败写失败阶段
    // 诊断，连续失败退避。为配合启动期「尽快跳过」，单窗口 0.25s 一次、全局 0.08s
    // 防同帧连拍（扫描轮 0.3s，等于每轮都能 OCR，而不是每两轮一次）。
    static NSInteger ocrRuns = 0;
    static NSTimeInterval lastOcrAt = -10.0;
    static NSInteger ocrConsecutiveErrors = 0;
    static NSTimeInterval ocrErrorBackoffUntil = -1.0;
    static NSMutableDictionary<NSString *, NSNumber *> *lastWindowRun = nil;
    static dispatch_once_t ocrOnce;
    dispatch_once(&ocrOnce, ^{ lastWindowRun = [NSMutableDictionary dictionary]; });

    NSTimeInterval ocrNow = FLEXingProcessElapsedSinceLaunch();
    NSString *windowKey = [NSString stringWithFormat:@"%p:%@", window,
                           NSStringFromClass(window.class) ?: @"?"];
    NSNumber *windowLast = lastWindowRun[windowKey];
    if (windowLast && ocrNow - windowLast.doubleValue < 0.25) return NO;
    if (ocrNow - lastOcrAt < 0.08) return NO;
    if (ocrNow < ocrErrorBackoffUntil) return NO;
    if (ocrRuns >= 180) {
        FLEXingTraceLaunch(@"adskip.ocr.failureStage", @"GATE_REJECTED:total-budget");
        return NO;
    }
    Class handlerCls = Nil, requestCls = Nil;
    if (!FLEXingScoutLoadVisionClasses(&handlerCls, &requestCls)) {
        FLEXingTraceLaunch(@"adskip.ocr.failureStage", @"VISION_UNAVAILABLE");
        return NO;
    }
    if (lastWindowRun.count > 32) [lastWindowRun removeAllObjects];
    lastOcrAt = ocrNow;
    lastWindowRun[windowKey] = @(ocrNow);

    BOOL found = NO;
    @try {
        CGRect bounds = window.bounds;
        CGSize size = bounds.size;
        if (size.width < 1 || size.height < 1) {
            FLEXingTraceLaunch(@"adskip.ocr.failureStage", @"CAPTURE_FAILED:empty-bounds");
            return NO;
        }
        // S1：drawViewHierarchyInRect:afterScreenUpdates:（afterScreenUpdates:YES
        // 保证刚 addSubview 尚未渲染的开屏也能拍到当前帧）。
        UIImage *snapshot = nil;
        BOOL drew = NO;
        UIGraphicsBeginImageContextWithOptions(size, NO, 0);
        @try {
            drew = [window drawViewHierarchyInRect:bounds afterScreenUpdates:YES];
            snapshot = UIGraphicsGetImageFromCurrentImageContext();
        } @finally {
            UIGraphicsEndImageContext();
        }
        if ((!drew || !snapshot.CGImage) && window.layer) {
            // S2 降级：部分自绘 / 特殊转场视图 drawViewHierarchy 返回 NO，用
            // CALayer renderInContext 补拍；仍失败则本轮直接判截图失败、不扣预算。
            UIGraphicsBeginImageContextWithOptions(size, NO, 0);
            @try {
                CGContextRef ctx = UIGraphicsGetCurrentContext();
                if (ctx) [window.layer renderInContext:ctx];
                UIImage *layerSnapshot = UIGraphicsGetImageFromCurrentImageContext();
                if (layerSnapshot.CGImage) snapshot = layerSnapshot;
            } @finally {
                UIGraphicsEndImageContext();
            }
            FLEXingTraceLaunch(@"adskip.ocr.capture",
                [NSString stringWithFormat:@"fallback=layer cls=%@ s1=%@ size=%.0fx%.0f",
                 NSStringFromClass(window.class) ?: @"?", drew ? @"YES" : @"NO",
                 size.width, size.height]);
        }
        CGImageRef cg = snapshot.CGImage;
        if (!cg || CGImageGetWidth(cg) == 0 || CGImageGetHeight(cg) == 0) {
            FLEXingTraceLaunch(@"adskip.ocr.failureStage",
                [NSString stringWithFormat:@"CAPTURE_FAILED:draw=%@",
                 drew ? @"YES" : @"NO"]);
            return NO;
        }

        // KVC 设属性，避免编译期依赖 Vision 头文件。
        id request = [[requestCls alloc] init];
        [request setValue:@(1) forKey:@"recognitionLevel"];  // 1 = VNRequestTextRecognitionLevelAccurate
        BOOL multiLang = NO;
        @try {
            [request setValue:@[@"zh-Hans", @"zh-Hant", @"en-US"] forKey:@"recognitionLanguages"];
            multiLang = YES;
        } @catch (__unused NSException *langEx) {
            @try { [request setValue:@[@"en-US"] forKey:@"recognitionLanguages"]; }
            @catch (__unused NSException *e2) { }
        }
        [request setValue:@(NO) forKey:@"usesLanguageCorrection"];

        id handler = ((id (*)(id, SEL, CGImageRef, id))objc_msgSend)(
            [handlerCls alloc], NSSelectorFromString(@"initWithCGImage:options:"), cg, @{});
        if (!handler) {
            FLEXingTraceLaunch(@"adskip.ocr.failureStage", @"OCR_EXECUTION_FAILED:no-handler");
            return NO;
        }
        NSError *error = nil;
        NSArray *requests = @[request];
        BOOL executed = ((BOOL (*)(id, SEL, NSArray *, NSError **))objc_msgSend)(
            handler, NSSelectorFromString(@"performRequests:error:"), requests, &error);
        if (!executed || error) {
            ocrConsecutiveErrors++;
            if (ocrConsecutiveErrors >= 3) {
                ocrErrorBackoffUntil = ocrNow + 1.0;
                ocrConsecutiveErrors = 0;
            }
            FLEXingTraceLaunch(@"adskip.ocr.failureStage",
                [NSString stringWithFormat:@"OCR_EXECUTION_FAILED:%@",
                 error.localizedDescription ?: @"performRequests returned NO"]);
            return NO;
        }
        ocrConsecutiveErrors = 0;
        ocrRuns++;
        FLEXingTraceLaunch(@"adskip.ocr.run",
            [NSString stringWithFormat:@"%@ #%ld lang=%@ draw=%@",
             NSStringFromClass(window.class) ?: @"?", (long)ocrRuns,
             multiLang ? @"zhHans+zhHant+en" : @"en", drew ? @"YES" : @"NO"]);

        NSArray *results = [request valueForKey:@"results"] ?: @[];
        // 2.3.82：每个观测取 topCandidates:3，按「显式跳过词优先 + 置信度」打分选最优，
        // 不再首个命中即返回：避免首候选「跳过」误识成低置信度变体时漏判 / 选错框。
        CGFloat bestScore = -1.0;
        CGPoint bestPoint = CGPointZero;
        NSString *bestText = nil;
        BOOL bestCountdown = NO;
        NSMutableArray<NSString *> *seen = [NSMutableArray array];
        for (id obs in results) {
            NSArray *cands = ((NSArray *(*)(id, SEL, NSInteger))objc_msgSend)(
                obs, NSSelectorFromString(@"topCandidates:"), 3);
            NSValue *boxValue = [obs valueForKey:@"boundingBox"];
            if (!boxValue) continue;
            CGRect bb = boxValue.CGRectValue;  // 归一化、原点左下
            // 显式考虑 window.bounds 原点（多窗口 / 特殊坐标窗口）。
            CGFloat px = bounds.origin.x + (bb.origin.x + bb.size.width / 2.0) * size.width;
            CGFloat py = bounds.origin.y +
                         (1.0 - bb.origin.y - bb.size.height / 2.0) * size.height;
            for (id cand in cands ?: @[]) {
                NSString *text = nil;
                float confidence = 0.0f;
                @try {
                    text = [cand valueForKey:@"string"];
                    confidence = [[cand valueForKey:@"confidence"] floatValue];
                } @catch (__unused NSException *ce) { continue; }
                if (text.length == 0) continue;
                if (seen.count < 8)
                    [seen addObject:[NSString stringWithFormat:@"%@(%.2f)", text, confidence]];
                NSString *normalized = [[text precomposedStringWithCompatibilityMapping]
                    stringByTrimmingCharactersInSet:
                        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
                BOOL skipWord = FLEXingScoutTextMatchesAdSkip(normalized, YES);
                // 图片 / 像素绘制的倒计时跳过按钮：只有「5」/「5s」没有「跳过」字样。
                // 多区域：右上角为主，兼容右下角悬浮跳过；且要求一定置信度。
                BOOL countdownZone = (px > bounds.origin.x + size.width * 0.45 &&
                    (py < bounds.origin.y + size.height * 0.35 ||
                     py > bounds.origin.y + size.height * 0.68));
                BOOL cornerCountdown = !skipWord && confidence >= 0.35 &&
                    normalized.length <= 8 && countdownZone &&
                    FLEXingScoutTextLooksLikeCountdownValue(normalized);
                if (!skipWord && !cornerCountdown) continue;
                CGFloat score = (skipWord ? 1.0 : 0.35) + confidence;
                if (score > bestScore) {
                    bestScore = score;
                    bestPoint = CGPointMake(px, py);
                    bestText = text;
                    bestCountdown = cornerCountdown;
                }
            }
        }
        if (bestText.length > 0) {
            if (outPoint) *outPoint = bestPoint;
            FLEXingTraceLaunch(@"adskip.ocr.result",
                [NSString stringWithFormat:@"text=%@ score=%.2f @%.1f,%.1f countdown=%@ results=%lu seen=[%@]",
                 bestText, bestScore, bestPoint.x, bestPoint.y,
                 bestCountdown ? @"YES" : @"NO", (unsigned long)results.count,
                 [seen componentsJoinedByString:@","]]);
            FLEXingTraceLaunch(@"adskip.ocr.text",
                [NSString stringWithFormat:@"%@ @%.0f,%.0f kind=%@",
                 bestText, bestPoint.x, bestPoint.y,
                 bestCountdown ? @"countdown" : @"skipWord"]);
            found = YES;
        } else {
            FLEXingTraceLaunch(@"adskip.ocr.failureStage",
                [NSString stringWithFormat:@"TEXT_MATCH_REJECTED:observations=%lu candidates=[%@]",
                 (unsigned long)results.count,
                 [seen componentsJoinedByString:@","]]);
        }
    } @catch (NSException *e) {
        found = NO;
        FLEXingTraceLaunch(@"adskip.ocr.failureStage",
            [NSString stringWithFormat:@"OCR_EXECUTION_FAILED:exception=%@", e.name ?: @"?"]);
    }
    return found;
}

#pragma mark - IOKit HID 系统级触摸（最终兜底）

// 私有 C 函数：dlsym 动态取符号，Makefile 不链 IOKit。typedef 用 IOKit 公开签名。
typedef uint64_t FLEXingHIDAbsoluteTime;                 // AbsoluteTime
typedef void *FLEXingHIDEventRef;
// IOHIDEventCreateDigitizerEvent 的真实公开签名：
// (allocator, timestamp, transducerType, index, identity, eventMask, buttonMask,
//  x, y, z, tipPressure, barrelPressure, range, touch, options) —— 15 个参数，
// IOHIDFloat 在 64 位上就是 double。旧版按 12 个参数、mask 写成 uint64_t 声明，
// 寄存器整体错位，造出来的是坏事件（还有 4 个参数读到垃圾值），
// 表现就是「HID 兜底点了完全没反应」。
typedef FLEXingHIDEventRef (*FLEXingCreateDigitizerFn)(
    CFAllocatorRef, FLEXingHIDAbsoluteTime, uint32_t, uint32_t, uint32_t, uint32_t,
    uint32_t, double, double, double, double, double, uint32_t, uint32_t, uint32_t);
// IOHIDEventCreateDigitizerFingerEventWithQuality：
// (allocator, timestamp, index, identity, eventMask, x, y, z, tipPressure, twist,
//  range, touch, quality, density, irregularity, majorRadius, minorRadius,
//  accuracy, options) —— 19 个参数，同样全是 double。旧版把 double 写成 float
// 且多塞了一个 eventRef 参数，坐标与 touch 位全是垃圾。
typedef FLEXingHIDEventRef (*FLEXingCreateFingerQualityFn)(
    CFAllocatorRef, FLEXingHIDAbsoluteTime, uint32_t, uint32_t, uint32_t,
    double, double, double, double, double, double, uint32_t,
    double, double, double, double, double, double, uint32_t);
typedef void (*FLEXingHIDAppendFn)(FLEXingHIDEventRef, FLEXingHIDEventRef);

/// 一次性 dlsym 三个符号；任一缺失则整条 HID 通道禁用，绝不调用空函数指针。
static BOOL FLEXingScoutLoadHIDSymbols(FLEXingCreateDigitizerFn *createDigitizer,
                                       FLEXingCreateFingerQualityFn *createFinger,
                                       FLEXingHIDAppendFn *append) {
    static dispatch_once_t once;
    static FLEXingCreateDigitizerFn sCreate = NULL;
    static FLEXingCreateFingerQualityFn sFinger = NULL;
    static FLEXingHIDAppendFn sAppend = NULL;
    dispatch_once(&once, ^{
        void *h = dlopen("/System/Library/Frameworks/IOKit.framework/Versions/A/IOKit", RTLD_LAZY);
        if (!h) return;
        sCreate = (FLEXingCreateDigitizerFn)dlsym(h, "IOHIDEventCreateDigitizerEvent");
        sFinger = (FLEXingCreateFingerQualityFn)dlsym(h, "IOHIDEventCreateDigitizerFingerEventWithQuality");
        sAppend = (FLEXingHIDAppendFn)dlsym(h, "IOHIDEventAppendEvent");
    });
    if (!sCreate || !sFinger || !sAppend) return NO;
    if (createDigitizer) *createDigitizer = sCreate;
    if (createFinger)    *createFinger    = sFinger;
    if (append)          *append          = sAppend;
    return YES;
}

/// 在屏幕点 pointOnScreen 投一次系统级点击：构造 digitizer + quality finger 事件
/// 并 append，再投给 UIApplication 的 _handleHIDEvent:。这是 AdSkip hidInjectTapAtPoint
/// 的核心，能打中只认真实系统事件（走 hitTest/手势/UIResponder）的跳过按钮。
/// 安全边界：符号判空 + respondsToSelector 门禁 + 全程 @try；仅作为合成触摸失败后的
/// 最后兜底，只在备用跳过开关 + 10 秒窗口 + 严格文案命中后由上层调用，全局只投一次。
static BOOL FLEXingScoutHIDTapAtScreenPoint(CGPoint pointOnScreen, UIView *contextView,
                                             UIWindow *window) {
    // 系统级事件按屏幕坐标投递，和原生手指一样会打到坐标下真实命中的业务控件。
    // 因此这里按坐标做一次 hitTest，命中视图与上下文视图都必须过注入总闸：
    // 坐标偏移到首页「内容反馈」等按钮时，这一击直接被拦下，而不是替用户点开弹窗。
    if (!window) window = contextView.window;
    if (!window) return NO;
    if (gFLEXingLaunchSkipArmed) {
        CGPoint inWindow = CGPointMake(pointOnScreen.x - window.frame.origin.x,
                                       pointOnScreen.y - window.frame.origin.y);
        UIView *hit = [window hitTest:inWindow withEvent:nil] ?: contextView;
        if (!FLEXingScoutInjectionScopeAllows(hit, window, @"hid", YES) ||
            !FLEXingScoutInjectionScopeAllows(contextView, window, @"hid.ctx", NO)) return NO;
    }
    // 触发后验证机制下，一次点偏需要换坐标重试，但系统级事件误触风险高，
    // 仍保留进程内硬上限。优量汇等第三方 SDK 带点击反作弊（GDTAdViewClickWithAntiSpamChecker
    // / GDTAdClickStateTracker），逻辑点击（sendActions / 合成 UITouch）常被判无效，
    // 只有系统级 HID 事件接近真手指：已确认的开屏作用域内多给几次换坐标机会。
    BOOL confirmedSplash = FLEXingScoutIsLaunchAdWindow(window) ||
                           FLEXingScoutVisibleSplashOverlay(window) != nil;
    NSInteger hidCap = confirmedSplash ? 6 : 3;
    static NSInteger hidTries = 0;
    if (hidTries >= hidCap) return NO;
    FLEXingCreateDigitizerFn create = NULL;
    FLEXingCreateFingerQualityFn finger = NULL;
    FLEXingHIDAppendFn append = NULL;
    if (!FLEXingScoutLoadHIDSymbols(&create, &finger, &append)) return NO;
    UIApplication *app = UIApplication.sharedApplication;
    SEL handleSel = NSSelectorFromString(@"_handleHIDEvent:");
    if (!app || ![app respondsToSelector:handleSel]) return NO;

    BOOL fired = NO;
    @try {
        hidTries++;
        FLEXingHIDAbsoluteTime ts = (FLEXingHIDAbsoluteTime)mach_absolute_time();
        // eventMask=3（Range|Touch）。
        FLEXingHIDEventRef digitizer = create(
            kCFAllocatorDefault, ts,
            /*transducerType*/ 3, /*index*/ 0, /*identity*/ 0,
            /*eventMask*/ 3, /*buttonMask*/ 0,
            pointOnScreen.x, pointOnScreen.y, 0.0,
            /*tipPressure*/ 0.0, /*barrelPressure*/ 0.0,
            /*range*/ 1, /*touch*/ 1, /*options*/ 0);
        if (digitizer) {
            FLEXingHIDEventRef quality = finger(
                kCFAllocatorDefault, ts,
                /*index*/ 0, /*identity*/ 0, /*eventMask*/ 3,
                pointOnScreen.x, pointOnScreen.y, 0.0,
                /*tipPressure*/ 0.0, /*twist*/ 0.0, /*range*/ 1.0,
                /*touch*/ 1, /*quality*/ 1.0, /*density*/ 1.0, /*irregularity*/ 0.0,
                /*majorRadius*/ 5.0, /*minorRadius*/ 5.0, /*accuracy*/ 0.0,
                /*options*/ 0);
            if (quality) append(digitizer, quality);
            ((void (*)(id, SEL, void *))objc_msgSend)(app, handleSel, digitizer);
            CFRelease(digitizer);
            fired = YES;

            // 2.3.79：抬手事件。旧实现只投一个 touch=1 的 digitizer，UIKit 只会
            // 转成 touchesBegan —— 没有 touchesEnded，UIControl 的 TouchUpInside、
            // 手势识别器的结束回调、DL 模板的 customGestureRecognizer:endedWithTouches:
            // 全都不会发生，等于「手指按下不抬起来」。
            // 优量汇 DL 开屏的跳过动作就挂在结束回调上，这正是 HID 兜底也无效的原因。
            BOOL ended = NO;
            @try {
                FLEXingHIDAbsoluteTime ts2 = (FLEXingHIDAbsoluteTime)mach_absolute_time();
                FLEXingHIDEventRef up = create(
                    kCFAllocatorDefault, ts2,
                    /*transducerType*/ 3, /*index*/ 0, /*identity*/ 0,
                    /*eventMask*/ 3, /*buttonMask*/ 0,
                    pointOnScreen.x, pointOnScreen.y, 0.0,
                    /*tipPressure*/ 0.0, /*barrelPressure*/ 0.0,
                    /*range*/ 1, /*touch*/ 0, /*options*/ 0);
                if (up) {
                    FLEXingHIDEventRef upQuality = finger(
                        kCFAllocatorDefault, ts2,
                        /*index*/ 0, /*identity*/ 0, /*eventMask*/ 3,
                        pointOnScreen.x, pointOnScreen.y, 0.0,
                        /*tipPressure*/ 0.0, /*twist*/ 0.0, /*range*/ 1.0,
                        /*touch*/ 0, /*quality*/ 1.0, /*density*/ 1.0,
                        /*irregularity*/ 0.0, /*majorRadius*/ 5.0,
                        /*minorRadius*/ 5.0, /*accuracy*/ 0.0, /*options*/ 0);
                    if (upQuality) append(up, upQuality);
                    ((void (*)(id, SEL, void *))objc_msgSend)(app, handleSel, up);
                    CFRelease(up);
                    ended = YES;
                }
            } @catch (__unused NSException *e) { ended = NO; }
            FLEXingTraceLaunch(@"adskip.hid.triggered",
                [NSString stringWithFormat:@"%.0f,%.0f ended=%@",
                 pointOnScreen.x, pointOnScreen.y, ended ? @"YES" : @"NO"]);
        }
    } @catch (__unused NSException *e) { fired = NO; }
    return fired;
}

/// 触发跳过目标：UIControl 走正规 sendActions；手势走 target/action（KVC 私有键）；
/// 都不行（自绘按钮）时降级为合成触摸——造 UITouch 直接投递 touchesBegan/Ended，
/// 用于自定义跳过控件的受限触摸补充路径。全程 @try。
/// 2.3.79：新增 pointInWindow。跳过文字沿父链找到的交互目标常常是整屏模板画布
/// （GDTDLRootView 390x729.6），旧实现一律投「target 中心」，这一击落在广告画面
/// 正中，真正的跳过控件在右上角 (330,88,30,27)，永远点不到。
static BOOL FLEXingScoutTriggerSkipTargetAtPoint(UIView *target, CGPoint pointInWindow) {
    if (!target || target.hidden || target.alpha <= 0.01) return NO;
    if ([target isKindOfClass:UIControl.class]) {
        UIControl *control = (UIControl *)target;
        if (!control.enabled) {
            // 仅对已确认的跳过控件尝试恢复可交互状态，避免普通业务按钮被触发。
            @try { control.enabled = YES; } @catch (__unused NSException *e) { return NO; }
        }
        // sendActions 与直接投 touchesEnded 都会触发 UIControl 的 action；
        // 两条一起上是把跳过点两次：第一次已开始退场，第二次落在退场动画/底层页面上，
        // 视觉上就是「广告频闪」。有 action 目标时只走 sendActions，没有目标才降级触摸。
        if (control.allTargets.count > 0) {
            // 2.3.86：按控件实际注册 target 的事件来发，不再写死 TouchUpInside。
            // 第三方 SDK 的跳过按钮可能注册在 PrimaryActionTriggered / TouchDown 上，
            // 只发 TouchUpInside 时 action 根本不会被调用。按常见程度选第一个已注册
            // 的事件只发一次，避免把一次点击拆成 TouchDown+TouchUp 重复回调。
            BOOL sent = NO;
            NSArray<NSNumber *> *events = @[@(UIControlEventTouchUpInside),
                                            @(UIControlEventPrimaryActionTriggered),
                                            @(UIControlEventTouchDown),
                                            @(UIControlEventTouchUpOutside)];
            for (NSNumber *ev in events) {
                BOOL registered = NO;
                for (id t in control.allTargets) {
                    if ([control actionsForTarget:t
                                  forControlEvent:ev.unsignedIntegerValue].count > 0) {
                        registered = YES;
                        break;
                    }
                }
                if (!registered) continue;
                [control sendActionsForControlEvents:ev.unsignedIntegerValue];
                sent = YES;
                break;
            }
            if (!sent) [control sendActionsForControlEvents:UIControlEventTouchUpInside];
        } else {
            FLEXingScoutDirectTouchesOnView(target, pointInWindow);
        }
        return YES;
    }
    for (UIGestureRecognizer *g in target.gestureRecognizers ?: @[]) {
        if (![g isKindOfClass:UITapGestureRecognizer.class] || !g.enabled) continue;
        @try {
            id targets = [g valueForKey:@"_targets"];
            if (![targets conformsToProtocol:@protocol(NSFastEnumeration)]) continue;
            for (id holder in (id<NSFastEnumeration>)targets) {
                id t = [holder valueForKey:@"_target"];
                id action = [holder valueForKey:@"_action"];
                SEL sel = NULL;
                if ([action isKindOfClass:NSValue.class]) {
                    [((NSValue *)action) getValue:&sel];
                } else if ([action isKindOfClass:NSString.class]) {
                    sel = NSSelectorFromString((NSString *)action);
                }
                if (!t || !sel || ![t respondsToSelector:sel]) continue;
                // 手势 action 通常是 -handleTap:(sender)，必须把手势对象作为参数
                // 传进去；对无参 action 多传一个参数在 arm64 ABI 下会被忽略。
                // 不再补投合成触摸：手势 action 与视图自己的 touchesEnded 可能都会
                // 执行跳过，重复执行会把退场动画重入成「频闪」。
                ((void (*)(id, SEL, id))objc_msgSend)(t, sel, g);
                return YES;
            }
        } @catch (__unused NSException *e) { }
    }
    // 自绘按钮兜底：没有任何可执行 target 时，按跳过文字的坐标投合成触摸。
    // 点处若有盖在文案上的透明控件，改投它；父链上的第三方自定义手势识别器
    // 由 FLEXingScoutDirectTouchesOnView 一并投递（DL 模板跳过动作的唯一入口）。
    UIWindow *w = target.window;
    UIView *hit = w ? [w hitTest:pointInWindow withEvent:nil] : nil;
    UIView *deliver = (hit && [hit isDescendantOfView:target]) ? hit : target;
    return FLEXingScoutDirectTouchesOnView(deliver, pointInWindow);
}

/// 无坐标版本：调用方没有更精确的位置时才用 target 自身中心。
static BOOL FLEXingScoutTriggerSkipTarget(UIView *target) {
    if (!target || !target.window) return NO;
    CGRect r = [target convertRect:target.bounds toView:target.window];
    return FLEXingScoutTriggerSkipTargetAtPoint(
        target, CGPointMake(CGRectGetMidX(r), CGRectGetMidY(r)));
}

/// 直达通道专用：只触发跳过视图上已注册的手势 target/action，不降级合成触摸。
/// 优量汇等第三方 SDK 的跳过控件多为自绘视图 + 手势 handler，并带点击反作弊校验
/// （GDTAdViewClickWithAntiSpamChecker / GDTAdClickStateTracker）：合成 UITouch、
/// sendActions 会被判无效；直接调 SDK 自己注册的 handler 才等价于一次真实点击，
/// 且不会像补投触摸那样重复触发退场动画（频闪）。与上方手势段同口径。
static BOOL FLEXingScoutFireSkipGestureActions(UIView *view) {
    if (!view) return NO;
    for (UIGestureRecognizer *g in view.gestureRecognizers ?: @[]) {
        if (!g.enabled || ![g isKindOfClass:UITapGestureRecognizer.class]) continue;
        @try {
            id targets = [g valueForKey:@"_targets"];
            if (![targets conformsToProtocol:@protocol(NSFastEnumeration)]) continue;
            for (id holder in (id<NSFastEnumeration>)targets) {
                id t = [holder valueForKey:@"_target"];
                id action = [holder valueForKey:@"_action"];
                SEL sel = NULL;
                if ([action isKindOfClass:NSValue.class]) {
                    [((NSValue *)action) getValue:&sel];
                } else if ([action isKindOfClass:NSString.class]) {
                    sel = NSSelectorFromString((NSString *)action);
                }
                if (!t || !sel || ![t respondsToSelector:sel]) continue;
                ((void (*)(id, SEL, id))objc_msgSend)(t, sel, g);
                return YES;
            }
        } @catch (__unused NSException *e) { }
    }
    return NO;
}

/// 直接调用广告对象的结束 / 关闭方法——比模拟点击更可靠，也不会误触业务 UI。
/// 四重门禁：类名带广告/SDK 指纹、方法名精确命中白名单、无参、非系统类；
/// 弱引用表保证同一对象在本次探索里只触发一次。
static NSHashTable *FLEXingScoutCloseFiredTable(void) {
    static NSHashTable *table;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ table = [NSHashTable weakObjectsHashTable]; });
    return table;
}

/// 每次「清扫」开始前重置，保证同一广告对象在每次清扫里都能尝试一次关闭方法。
static void FLEXingScoutResetCloseFired(void) {
    [FLEXingScoutCloseFiredTable() removeAllObjects];
}

static BOOL FLEXingScoutTryCloseAdObject(UIView *view) {
    if (!view) return NO;
    NSHashTable *fired = FLEXingScoutCloseFiredTable();

    UIView *cursor = view;
    NSInteger depth = 0;
    while (cursor && depth < 8) {
        NSString *name = NSStringFromClass(cursor.class);
        BOOL systemClass = [name hasPrefix:@"UI"] || [name hasPrefix:@"_UI"] ||
                           [name hasPrefix:@"NS"] || [name hasPrefix:@"_NS"];
        if (!systemClass && FLEXingScoutIsAdRelatedClassName(name) &&
            ![fired containsObject:cursor]) {
            // 沿父类链找（最多 4 层，遇系统类停）：tapSkip / removeSplashView 这类
            // 跳过入口常定义在 QMAd 的公共基类上，只看当前类会漏掉继承来的方法。
            SEL hit = NULL;
            Class cls = object_getClass(cursor);
            NSInteger classDepth = 0;
            while (cls && classDepth++ < 4) {
                NSString *cname = NSStringFromClass(cls) ?: @"";
                if ([cname hasPrefix:@"UI"] || [cname hasPrefix:@"_UI"] ||
                    [cname hasPrefix:@"NS"] || [cname hasPrefix:@"_NS"]) break;
                unsigned int count = 0;
                Method *methods = class_copyMethodList(cls, &count);
                for (unsigned int i = 0; i < count; i++) {
                    SEL sel = method_getName(methods[i]);
                    NSString *m = NSStringFromSelector(sel);
                    if (![FLEXingScoutCloseMethodNames() containsObject:m]) continue;
                    if (method_getNumberOfArguments(methods[i]) != 2) continue;  // 只接受无参方法
                    NSString *lower = m.lowercaseString;
                    BOOL banned = NO;
                    for (NSString *b in FLEXingScoutBannedMethodTokens()) {
                        if ([lower containsString:b]) { banned = YES; break; }
                    }
                    if (banned) continue;
                    hit = sel;
                    break;
                }
                free(methods);
                if (hit) break;
                cls = class_getSuperclass(cls);
            }
            if (hit) {
                [fired addObject:cursor];
                @try { ((void (*)(id, SEL))objc_msgSend)(cursor, hit); }
                @catch (__unused NSException *e) { return NO; }
                return YES;
            }
        }
        cursor = cursor.superview;
        depth++;
    }
    return NO;
}

#pragma mark - 触发后验证（避免「一次打偏即永久停」）

// 前置声明：实现在下方「运行时类判定」段，此处先声明避免 C99 隐式声明错误。
static BOOL FLEXingScoutClassLooksLaunchRelated(NSString *className);
static BOOL FLEXingScoutClassNameIsBusinessPositive(NSString *name);
// 运行时元数据指纹（协议 / ivar / 属性）判定开屏宿主，实现在「运行时类判定」段。
static NSString *FLEXingScoutLaunchAdMetadataEvidence(NSString *className);
static BOOL FLEXingScoutClassNameHasLaunchAdMetadata(NSString *className);

BOOL FLEXingScoutLaunchSkipDidFire(void) { return gFLEXingLaunchSkipFired; }
void FLEXingScoutMarkLaunchSkipFired(void) { gFLEXingLaunchSkipFired = YES; }

// 上一次触发的锚点（弱引用）。只有它真的从视图树消失 / 被隐藏，才认为跳过成功。
// 旧版 sendActions 一发出就 MarkLaunchSkipFired，打偏一次后真正的跳过按钮出现也
// 不再处理——这是「压根没跳过」和「要等很久」共同的放大器。
static __weak UIView *gFLEXingPendingAnchor = nil;
static NSString *gFLEXingPendingChannel = nil;
static NSInteger gFLEXingPendingTries = 0;
static NSTimeInterval gFLEXingPendingLastRegisterAt = -10.0;
static const NSInteger kFLEXingMaxPendingTries = 10;

// 位置记忆：pending 首次登记时就把「被点视图中心」换算成屏幕坐标存下来。必须现在
// 存——等到确认成功时锚点往往已被广告容器拆掉释放，再取坐标就晚了。
static BOOL gFLEXingPendingPointValid = NO;
// 注意：CGPointZero / CGSizeZero 在新版 SDK 中是 extern const 变量，不是编译期常量，
// 用作静态变量初始值会报 "initializer element is not a compile-time constant"。
// 用 C 聚合字面量，任何 SDK / 编译器下都合法；零值本身也只作占位，受 PointValid 保护。
static CGPoint gFLEXingPendingScreenPoint = {0, 0};
static CGSize gFLEXingPendingScreenSize = {0, 0};
static NSInteger gFLEXingPendingOrientation = 0;
static NSString *gFLEXingPendingBundleID = nil;
static NSInteger gFLEXingLearnedTapTries = 0;
static const NSInteger kFLEXingMaxLearnedTapTries = 3;
// 触发时是否观察到开屏广告上下文。部分 App 的 anchor 是常驻视图（广告只是覆盖层
// 被撤掉），anchor 永远 visible/在窗内，旧判定会一直 retry 到 giveup、坐标从不落盘。
// 用「触发前 YES → 验证时 NO」补一条广告确实消失的判据，且打偏时广告仍在，不会误固化。
static BOOL gFLEXingPendingHadAdContext = NO;
static BOOL gFLEXingLearnedPointSaved = NO;
// 2026-12-09（方案 §3 S3）：「看上去消失」必须稳定 ≥0.5 秒、且开屏不再活跃才算成功；
// 窗口末端 flush 时跳过稳定等待（否则最后一次触发永远等不到确认）。
static NSTimeInterval gFLEXingPendingGoneSince = 0;
static BOOL gFLEXingPendingFlushing = NO;
static NSInteger gFLEXingTerminatorAttempts = 0;
static const NSInteger kFLEXingMaxTerminatorAttempts = 4;

// 触发后的「效果等待期」：广告跳过按钮的关闭 / 退场动画 / 回调通常要 0.3~0.5 秒才
// 体现在视图树上。等待期内不扫描、不叠下一个通道族、事件钩子也不重复触发——
// 旧实现每 0.3 秒就换一族（target→touch→close→HID）在退场动画上连点，正是
// 「广告频闪后进入」和时快时慢的直接来源。
// 2.3.80：略小于 watcher 的 0.3s 轮间隔。此前 0.32 > 0.3，直达通道在某一轮
// 登记 pending 后，下一轮开头必被 grace 整轮 return，再下一轮又登记 pending，
// 于是「每两轮才有一轮扫描」，OCR 独立兜底与组件通道被系统性饿死。
// 只缩短等待节奏，不改动任何注入总闸 / 业务控件负面证据。
static const NSTimeInterval kFLEXingPendingGraceSeconds = 0.28;
static BOOL FLEXingScoutPendingGraceActive(void) {
    if (gFLEXingPendingChannel.length == 0) return NO;
    NSTimeInterval now = FLEXingProcessElapsedSinceLaunch();
    return (now - gFLEXingPendingLastRegisterAt) < kFLEXingPendingGraceSeconds;
}

/// 本次启动里已试完全部通道族仍没让广告消失的视图（弱引用）：后续扫描先换别的候选，
/// 不再死磕同一个点把 10 秒窗口耗光。所有候选都在表里时由扫描结束处清空重来。
static NSHashTable *FLEXingScoutFailedTriggerViews(void) {
    static NSHashTable *table;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ table = [NSHashTable weakObjectsHashTable]; });
    return table;
}

/// 把当前 pending 锚点记入「试过失败」表（在 pending 周期因 6 次尝试用尽被重置前）。
static void FLEXingScoutMarkPendingAnchorFailed(void) {
    UIView *anchor = gFLEXingPendingAnchor;
    if (anchor) [FLEXingScoutFailedTriggerViews() addObject:anchor];
}

// 钩子武装状态与武装时刻已在文件头部统一定义（注入总闸也要读）。

/// 窗口坐标 → 屏幕坐标（窗口 frame.origin 必须补上，HID / 学习点共用）。
static CGPoint FLEXingScoutScreenPointFromWindowPoint(UIWindow *w, CGPoint c) {
    CGPoint screen = [w convertPoint:c toView:nil];
    screen.x += w.frame.origin.x;
    screen.y += w.frame.origin.y;
    return screen;
}

/// 登记 pending 的屏幕坐标。越界坐标不学习：避免把误判位置固化成下一次的抢跑点。
static BOOL FLEXingScoutSetPendingScreenPoint(CGPoint screen) {
    CGRect bounds = UIScreen.mainScreen.bounds;
    if (bounds.size.width <= 0 || bounds.size.height <= 0) return NO;
    if (screen.x < 0 || screen.y < 0 ||
        screen.x > bounds.size.width || screen.y > bounds.size.height) return NO;
    gFLEXingPendingScreenPoint = screen;
    gFLEXingPendingScreenSize = bounds.size;
    gFLEXingPendingOrientation = UIApplication.sharedApplication.statusBarOrientation;
    gFLEXingPendingBundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    gFLEXingPendingPointValid = YES;
    return YES;
}

/// 把锚点视图中心换算成屏幕坐标。窗口 frame.origin 必须补上（HID 通道同样换算）。
static void FLEXingScoutCapturePendingPoint(UIView *anchor) {
    // 每次登记都重算：同一 pending 周期内会换通道重试，最后一次触发点才是真正
    // 让广告消失的位置。只第一次记录的话，位置变动后永远校准不回来。
    if (!anchor) return;
    UIWindow *w = anchor.window;
    if (!w) return;
    CGRect r = [anchor convertRect:anchor.bounds toView:w];
    CGPoint c = CGPointMake(CGRectGetMidX(r), CGRectGetMidY(r));
    FLEXingScoutSetPendingScreenPoint(FLEXingScoutScreenPointFromWindowPoint(w, c));
}

// 历史点位上限：周期预测最多看 4 步，12 条足够覆盖 3 轮完整循环。
static const NSUInteger kFLEXingLearnedHistoryCap = 12;

/// 历史点位是否与当前屏幕 / 方向一致。换机型、转屏后的旧点只作历史，不参与抢跑。
static BOOL FLEXingScoutPointMatchesScreen(NSDictionary *point, CGSize size, NSInteger ori) {
    if (![point isKindOfClass:NSDictionary.class]) return NO;
    NSNumber *sw = point[FLEXingAdSkipPointKeyScreenWidth];
    NSNumber *sh = point[FLEXingAdSkipPointKeyScreenHeight];
    NSNumber *po = point[FLEXingAdSkipPointKeyOrientation];
    if (sw.doubleValue < size.width - 2.0 || sw.doubleValue > size.width + 2.0) return NO;
    if (sh.doubleValue < size.height - 2.0 || sh.doubleValue > size.height + 2.0) return NO;
    NSInteger saved = po.integerValue;
    if (saved != 0 && ori != 0 && saved != ori) return NO;
    return YES;
}

/// 两个归一化点是否算「同一位置」：短边 5% 容差，避免不同机型 / 取整误差导致误判。
static BOOL FLEXingScoutPointsClose(NSNumber *ax, NSNumber *ay, NSNumber *bx, NSNumber *by) {
    if (![ax respondsToSelector:@selector(doubleValue)] ||
        ![ay respondsToSelector:@selector(doubleValue)] ||
        ![bx respondsToSelector:@selector(doubleValue)] ||
        ![by respondsToSelector:@selector(doubleValue)]) return NO;
    return fabs(ax.doubleValue - bx.doubleValue) <= 0.05 &&
           fabs(ay.doubleValue - by.doubleValue) <= 0.05;
}

static BOOL FLEXingScoutHistPointsClose(NSDictionary *a, NSDictionary *b) {
    if (![a isKindOfClass:NSDictionary.class] || ![b isKindOfClass:NSDictionary.class]) return NO;
    return FLEXingScoutPointsClose(a[FLEXingAdSkipPointKeyNX], a[FLEXingAdSkipPointKeyNY],
                                   b[FLEXingAdSkipPointKeyNX], b[FLEXingAdSkipPointKeyNY]);
}

/// 从历史点里找周期（2/3/4）：最近 p 个点与再往前 p 个点逐位重合，就算这个 App 的
/// 跳过按钮按周期轮换位置。找不到返回 0，调用方退回「只用识别」。
static NSInteger FLEXingScoutDetectPeriod(NSArray<NSDictionary *> *history) {
    NSUInteger n = history.count;
    for (NSInteger p = 2; p <= 4; p++) {
        if (n < (NSUInteger)(p * 2)) continue;
        BOOL match = YES;
        for (NSUInteger i = n - (NSUInteger)p; i < n; i++) {
            if (!FLEXingScoutHistPointsClose(history[i], history[i - (NSUInteger)p])) {
                match = NO;
                break;
            }
        }
        if (match) return p;
    }
    return 0;
}

/// 确认跳过后把坐标写入记忆（下一轮抢跑用）：追加历史点、累加 hits、把「连续记忆
/// 抢跑次数」归零（这一轮识别/点击已核对过位置）。
static void FLEXingScoutPersistLearnedPoint(NSString *channel) {
    // 幂等：watcher 退出点会再 flush 一次，避免重复累加 hits / 重复写盘。
    if (gFLEXingLearnedPointSaved) return;
    // 只靠 S1 / S2（结束信号 / 定时器）成功时没有点击坐标，不能落盘成「跳过按钮位置」。
    if ([channel hasPrefix:@"term."] && ![channel containsString:@"+"]) {
        FLEXingTraceLaunch(@"adskip.learned.save", @"NO：本次由结束信号层完成，无点击坐标");
        return;
    }
    if (!gFLEXingPendingPointValid) {
        // 不留无声失败：anchor 在登记时还没入窗（拿不到 window 换屏幕坐标）时，
        // 诊断页要能直接看到原因，而不是只显示「未学习」。
        FLEXingTraceLaunch(@"adskip.learned.save",
            @"NO：锚点未入窗，坐标未捕获，本次不落盘");
        return;
    }
    NSString *bundleID = gFLEXingPendingBundleID.length
        ? gFLEXingPendingBundleID : (NSBundle.mainBundle.bundleIdentifier ?: @"");
    CGSize size = gFLEXingPendingScreenSize;
    if (bundleID.length == 0 || size.width <= 0 || size.height <= 0) return;
    NSDictionary *existing = FLEXingAdSkipLearnedPoint(bundleID);
    NSInteger hits = 1;
    NSNumber *oldHits = existing[FLEXingAdSkipPointKeyHits];
    if ([oldHits respondsToSelector:@selector(integerValue)]) hits = oldHits.integerValue + 1;
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    NSNumber *nx = @(gFLEXingPendingScreenPoint.x / size.width);
    NSNumber *ny = @(gFLEXingPendingScreenPoint.y / size.height);

    // 历史点位：稳定位置会重复出现同样的坐标，周期性移动则会形成可预测的循环。
    NSMutableArray<NSDictionary *> *history = [NSMutableArray array];
    id oldHist = existing[FLEXingAdSkipPointKeyHistory];
    if ([oldHist isKindOfClass:NSArray.class]) {
        for (id item in oldHist) {
            if ([item isKindOfClass:NSDictionary.class]) [history addObject:item];
        }
    }
    [history addObject:@{
        FLEXingAdSkipPointKeyNX:           nx,
        FLEXingAdSkipPointKeyNY:           ny,
        FLEXingAdSkipPointKeyScreenWidth:  @(size.width),
        FLEXingAdSkipPointKeyScreenHeight: @(size.height),
        FLEXingAdSkipPointKeyOrientation:  @(gFLEXingPendingOrientation),
        FLEXingAdSkipPointKeyTime:         @(now),
    }];
    while (history.count > kFLEXingLearnedHistoryCap) [history removeObjectAtIndex:0];

    NSDictionary *record = @{
        FLEXingAdSkipPointKeyNX:            nx,
        FLEXingAdSkipPointKeyNY:            ny,
        FLEXingAdSkipPointKeyScreenWidth:   @(size.width),
        FLEXingAdSkipPointKeyScreenHeight:  @(size.height),
        FLEXingAdSkipPointKeyOrientation:   @(gFLEXingPendingOrientation),
        FLEXingAdSkipPointKeyHits:          @(hits),
        FLEXingAdSkipPointKeyChannel:       channel ?: @"?",
        FLEXingAdSkipPointKeyTime:          @(now),
        FLEXingAdSkipPointKeyHistory:       history,
        FLEXingAdSkipPointKeyMemoryFires:   @0,
    };
    BOOL ok = FLEXingSaveAdSkipLearnedPoint(bundleID, record);
    if (ok) gFLEXingLearnedPointSaved = YES;
    FLEXingTraceLaunch(@"adskip.learned.save",
        [NSString stringWithFormat:@"%@ @%.3f,%.3f hits=%ld hist=%lu ok=%@",
         bundleID, nx.doubleValue, ny.doubleValue, (long)hits,
         (unsigned long)history.count, ok ? @"YES" : @"NO"]);
}

// 通道族上次真正发起触发的时刻（单调时钟）与轮转游标。
// 旧实现把「已试过」记在 pending 的 channel 字符串里：一次无效触发（开屏刚挂出、
// 跳过按钮/手势/回调还没就绪时 hook 抢先点空）就把该族整轮锁死，要等 6 次全部
// 跑完（每次触发后还有 0.45s 效果等待期 → 共约 3.6~4.2 秒）才重置——5 秒倒计时
// 的开屏等于只有一次机会，第二拍还没到广告就自然结束了。改成冷却窗口：同族冷却
// 后可以再试；HID 冷却更长，避免一秒内把进程内 3 次 HID 预算全打在同一个点上。
// 2.3.80：0~3 是组件通道族，4~7 是 OCR 像素坐标通道族。此前两者共用同一套
// 冷却/游标：组件通道先打空一次（target/touch 记入冷却），随后 OCR 明明读到了
// 精确的「跳过」像素坐标，却在 RunSkipTriggerChainAtPoint 里被同一族冷却全部拦掉，
// 表现为「OCR 兜底从来没生效过」。两套通道必须各自独立冷却、各自独立轮转。
// 用枚举常量而不是 static const NSInteger：后者在 C/ObjC 里不是编译期常量，
// 用作文件作用域数组长度会触发 VLA / initializer 报错（本工程已踩过同类坑）。
enum { kFLEXingFamilySlots = 8 };
static NSTimeInterval gFLEXingFamilyLastTry[kFLEXingFamilySlots] =
    {-10.0, -10.0, -10.0, -10.0, -10.0, -10.0, -10.0, -10.0};
static NSInteger gFLEXingChainCursor = 0;

static NSInteger FLEXingScoutFamilyIndex(NSString *family) {
    if ([family isEqualToString:@"target"]) return 0;
    if ([family isEqualToString:@"touch"]) return 1;
    if ([family isEqualToString:@"close"]) return 2;
    if ([family isEqualToString:@"hid"]) return 3;
    if ([family isEqualToString:@"ocr.target"]) return 4;
    if ([family isEqualToString:@"ocr.touch"]) return 5;
    if ([family isEqualToString:@"ocr.close"]) return 6;
    if ([family isEqualToString:@"ocr.hid"]) return 7;
    return -1;
}

/// 该通道族是否还在冷却中（冷却期内视为「本轮已试过」，等广告状态变化后再试）。
static BOOL FLEXingScoutChannelFamilyTried(NSString *family) {
    NSInteger idx = FLEXingScoutFamilyIndex(family);
    if (idx < 0) return NO;
    NSTimeInterval cooldown = (idx % 4 == 3) ? 1.6 : 0.6;
    return (FLEXingProcessElapsedSinceLaunch() - gFLEXingFamilyLastTry[idx]) < cooldown;
}

static void FLEXingScoutMarkChannelFamilyTried(NSString *family) {
    NSInteger idx = FLEXingScoutFamilyIndex(family);
    if (idx >= 0) gFLEXingFamilyLastTry[idx] = FLEXingProcessElapsedSinceLaunch();
}

/// 清空当前 pending 周期（不结束 watcher）：一轮通道都试过但广告仍在时，下一轮
/// 从通道链第一族重新开始，而不是把整个 10 秒观察窗口永久判死。
static void FLEXingScoutResetPendingCycle(void) {
    gFLEXingPendingAnchor = nil;
    gFLEXingPendingChannel = nil;
    gFLEXingPendingTries = 0;
    gFLEXingPendingPointValid = NO;
    gFLEXingPendingScreenPoint = (CGPoint){0, 0};
    gFLEXingPendingScreenSize = (CGSize){0, 0};
    gFLEXingPendingOrientation = 0;
    gFLEXingPendingBundleID = nil;
    gFLEXingPendingHadAdContext = NO;
    gFLEXingPendingGoneSince = 0;
    for (int i = 0; i < kFLEXingFamilySlots; i++) gFLEXingFamilyLastTry[i] = -10.0;
    gFLEXingChainCursor = 0;
}

/// 登记一次「已发起触发」。同一帧内多次命中只算一次，避免钩子一帧内刷满尝试次数。
static BOOL FLEXingScoutRegisterPendingSkip(UIView *anchor, NSString *channel) {
    if (gFLEXingLaunchSkipFired) return NO;
    NSTimeInterval now = FLEXingProcessElapsedSinceLaunch();
    if (now - gFLEXingPendingLastRegisterAt < 0.10) return NO;
    gFLEXingPendingLastRegisterAt = now;
    gFLEXingPendingTries++;
    NSString *c = channel ?: @"?";
    gFLEXingPendingChannel = gFLEXingPendingChannel.length
        ? [gFLEXingPendingChannel stringByAppendingFormat:@"+%@", c] : c;
    if (anchor && !gFLEXingPendingAnchor) gFLEXingPendingAnchor = anchor;
    // 每次登记都用最新触发视图重算坐标：换通道重试时，最后一次点中的位置才该被记住。
    if (anchor) FLEXingScoutCapturePendingPoint(anchor);
    // 记一次「触发时确实有开屏广告」，供 validate 在 anchor 常驻的情况下也能判定广告已消失。
    if (!gFLEXingPendingHadAdContext && NSThread.isMainThread &&
        FLEXingScoutHasLaunchAdContext()) gFLEXingPendingHadAdContext = YES;
    FLEXingTraceLaunch(@"adskip.pending",
        [NSString stringWithFormat:@"channel=%@ tries=%ld cls=%@",
         c, (long)gFLEXingPendingTries,
         anchor ? NSStringFromClass(anchor.class) : @"none"]);
    return YES;
}

/// 结束信号层（S1/S2）登记：不占点击通道的 6 次尝试预算，也不占用点击通道的
/// 6 次「换族」上限；但要刷新效果等待期，让下一轮先等它的效果落定再决定是否换族。
static void FLEXingScoutRegisterTerminatorPending(UIView *anchor, NSString *channel) {
    if (gFLEXingLaunchSkipFired) return;
    NSString *c = channel ?: @"term.?";
    gFLEXingPendingLastRegisterAt = FLEXingProcessElapsedSinceLaunch();
    gFLEXingPendingChannel = gFLEXingPendingChannel.length
        ? [gFLEXingPendingChannel stringByAppendingFormat:@"+%@", c] : c;
    if (anchor && !gFLEXingPendingAnchor) gFLEXingPendingAnchor = anchor;
    if (anchor) FLEXingScoutCapturePendingPoint(anchor);
    if (!gFLEXingPendingHadAdContext && NSThread.isMainThread &&
        FLEXingScoutHasLaunchAdContext()) gFLEXingPendingHadAdContext = YES;
    FLEXingTraceLaunch(@"adskip.pending",
        [NSString stringWithFormat:@"channel=%@ tries=%ld cls=%@",
         c, (long)gFLEXingPendingTries,
         anchor ? NSStringFromClass(anchor.class) : @"none"]);
}

/// 窗口类名是否属于系统输入 / 提示窗口（键盘、文本特效、状态栏等），这类提升层级窗口不算开屏。
static BOOL FLEXingScoutIsSystemOverlayWindow(UIWindow *w) {
    NSString *cls = NSStringFromClass(w.class) ?: @"";
    return [cls hasPrefix:@"FLEX"] || [cls containsString:@"Keyboard"] ||
           [cls containsString:@"TextEffects"] || [cls containsString:@"RemoteKeyboard"] ||
           [cls containsString:@"StatusBar"] || [cls containsString:@"Shim"];
}

#pragma mark - 备用跳过注入总闸（代替用户点击前的最后一道防线）

// 把「能不能在这个视图上代点」从各触发通道自己的启发式里抽出来统一判定：
// 现有与后续新增的通道只要走到下面几个底层函数，就自动受同一套作用域约束，
// 不再靠逐个通道补 if。真实案例（虎扑 8.2.70）：开启备用跳过后进入首页仍会
// 「触击首页」，并刚好点中「内容反馈」按钮弹出业务弹窗 —— 扫描通道、事件钩子、
// 记忆抢跑、OCR/HID 各自有自己的上下文判据，只要有一条在主窗口漏过，就会替
// 用户点业务 UI。总闸只认两种地方：独立开屏广告窗口，或主窗口里当前可见、
// 位于最上层、铺满整屏的开屏容器子树。

/// 业务动作控件词表：这些文案 / 无障碍标签出现在首页按钮上（虎扑「内容反馈」、
/// 频道、分享、举报…），永远不是开屏跳过入口。只作负面证据，不参与任何加分。
static NSArray<NSString *> *FLEXingScoutBusinessControlTokens(void) {
    static NSArray *list;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        list = @[@"反馈", @"舉報", @"举报", @"不喜欢", @"不感興趣", @"不感兴趣",
                 @"分享", @"收藏", @"评论", @"評論", @"频道", @"頻道", @"更多",
                 @"设置", @"設置", @"搜索", @"会员", @"會員", @"点赞", @"點贊",
                 @"关注", @"關注", @"投稿", @"私信", @"客服", @"意见",
                 @"feedback", @"report", @"channel", @"share", @"favorite",
                 @"comment", @"setting", @"profile", @"dislike"];
    });
    return list;
}

/// 显式跳过词：复用严格词表但剔除「>>」——首页信息流卡片右上的箭头 / 更多符号
/// 太常见，主窗口里不能只凭它把业务控件认成跳过按钮。「跳过 >>」清掉符号后仍认。
static BOOL FLEXingScoutTextHasExplicitSkipWord(NSString *text) {
    if (text.length == 0) return NO;
    NSString *stripped = [text stringByReplacingOccurrencesOfString:@">>" withString:@""];
    return FLEXingScoutTextMatchesAdSkip(stripped, NO);
}

/// 业务动作控件负面证据：只看目标自身与少量直接子视图的可读文本 / 无障碍属性，
/// 不沿父链往上找——大容器常同时挂着业务文案，沿父链会误拒真正的开屏跳过按钮。
static BOOL FLEXingScoutViewIsBusinessControl(UIView *view) {
    if (!view) return NO;
    NSMutableArray<UIView *> *check = [NSMutableArray arrayWithObject:view];
    for (UIView *sub in view.subviews ?: @[]) {
        if (check.count < 5) [check addObject:sub];
    }
    for (UIView *v in check) {
        NSMutableString *bag = [NSMutableString string];
        NSString *t = FLEXingScoutTextFromView(v);
        if (t.length) [bag appendString:t];
        if (v.accessibilityLabel.length) [bag appendString:v.accessibilityLabel];
        if (v.accessibilityIdentifier.length) [bag appendString:v.accessibilityIdentifier];
        if (bag.length == 0) continue;
        for (NSString *token in FLEXingScoutBusinessControlTokens()) {
            if (token.length &&
                [bag rangeOfString:token options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
        }
    }
    return NO;
}

/// 独立开屏广告窗口：提升层级（系统浮层已由调用方排除）、或窗口类名带广告 / 开屏
/// 语义、或窗口顶层 VC 就是开屏 VC。这类窗口里没有首页业务 UI，注入通道按原有
/// 启发式全放开（七猫开屏即属此类）。
/// 2.3.78：补上「顶层 VC 开屏语义」这一条，与直达通道 launchVC 判据同口径。
/// 优量汇（GDT）等第三方 SDK 常用「普通 UIWindow 类名 + Normal 层级 + 开屏 VC 承载
/// 深视图树」的窗口；此前直达通道认得（launchVC=YES），但总闸只认 level / 窗口类名，
/// 于是每轮扫描的 target/touch/close/HID 以及直达通道里每次方法调用都在最后一道
/// 门禁被 adskip.guard.noSplash 拒掉 —— 表现为「通道明明跑了，广告就是跳不过去」。
/// 是否「独立于主界面」的开屏窗口：层级提升，或窗口类名本身带广告 / 开屏语义。
/// 只用于决定能否放宽跳过词表（认 >>）。主窗口里 present 的开屏 VC 仍属主界面窗口，
/// 不能放宽词表，否则首页箭头 / 更多符号又会被当成跳过按钮（虎扑误点的入口）。
/// 2.3.86：窗口是否铺满屏幕（容差 85%）。用于把「提升层级 = 开屏广告窗口」收紧为
/// 「提升层级且全屏」：不少 App 会用 elevated UIWindow 放悬浮球 / 浮窗 / 调试 HUD，
/// 旧判据会把它们当成开屏上下文，记忆抢跑与钩子可能在这些常驻浮窗上误点。
static BOOL FLEXingScoutWindowCoversScreen(UIWindow *window) {
    if (!window) return NO;
    CGSize screen = UIScreen.mainScreen.bounds.size;
    if (screen.width <= 0 || screen.height <= 0) return YES;
    CGSize b = window.bounds.size;
    if (b.width <= 0 || b.height <= 0) return NO;
    return b.width >= screen.width * 0.85 && b.height >= screen.height * 0.85;
}

static BOOL FLEXingScoutIsDedicatedLaunchAdWindow(UIWindow *window) {
    if (!window) return NO;
    if (window.windowLevel > UIWindowLevelNormal + 0.5 &&
        FLEXingScoutWindowCoversScreen(window)) return YES;
    NSString *wcls = NSStringFromClass(window.class) ?: @"";
    return FLEXingScoutIsAdRelatedClassName(wcls) ||
           FLEXingLaunchAdTerminatorClassLooksLaunch(wcls);
}

static BOOL FLEXingScoutIsLaunchAdWindow(UIWindow *window) {
    if (!window) return NO;
    if (FLEXingScoutIsDedicatedLaunchAdWindow(window)) return YES;
    UIViewController *top = FLEXingScoutTopViewController(window.rootViewController);
    NSString *topCls = top ? (NSStringFromClass(top.class) ?: @"") : @"";
    return topCls.length > 0 && FLEXingLaunchAdTerminatorClassLooksLaunch(topCls);
}

/// 主窗口里当前「可见 + 位于最上层 + 铺满整屏 + 带广告/开屏语义」的开屏容器。
/// ≤3 层浅探测 + 150 预算，中心 hitTest 必须落在它子树内（与 2.3.74 的
/// fullScreenAdOverlay 判据同口径）。找不到即代表现在只是首页 / 弹层，不是开屏。
static UIView *FLEXingScoutVisibleSplashOverlay(UIWindow *window) {
    if (!window || window.hidden || window.alpha <= 0.01) return nil;
    if (FLEXingScoutIsLaunchAdWindow(window)) return nil;
    CGSize size = window.bounds.size;
    if (size.width <= 0 || size.height <= 0) return nil;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:window];
    NSMutableArray<NSNumber *> *depths = [NSMutableArray arrayWithObject:@0];
    // 2.3.81：预算/深度从 150/3 提到 420/6，并把「容器自身无广告语义、但子树
    // 浅层（≤2 层 / 40 节点）出现显式跳过词或广告信号」也算作开屏容器证据，
    // 覆盖混淆类名 + 无广告文案容器承载开屏（此前这类整屏容器恒被漏判）。
    NSInteger budget = 420;
    while (stack.count > 0 && budget-- > 0) {
        UIView *v = stack.lastObject; [stack removeLastObject];
        NSInteger d = depths.lastObject.integerValue; [depths removeLastObject];
        if (v != window && !v.hidden && v.alpha > 0.01 && v.window == window) {
            NSString *c = NSStringFromClass(v.class) ?: @"";
            NSString *t = FLEXingScoutTextFromView(v) ?: @"";
            BOOL adLike = FLEXingScoutIsAdRelatedClassName(c) ||
                          FLEXingLaunchAdTerminatorClassLooksLaunch(c) ||
                          FLEXingScoutClassLooksLaunchRelated(c) ||
                          [c.lowercaseString containsString:@"splash"] ||
                          FLEXingScoutTextIsAdSignal(t) ||
                          FLEXingScoutTextHasExplicitSkipWord(t);
            CGRect r = [v convertRect:v.bounds toView:window];
            BOOL fullScreen = r.size.width >= size.width * 0.85 &&
                              r.size.height >= size.height * 0.85;
            if (!adLike && fullScreen) {
                NSMutableArray<UIView *> *probe = [NSMutableArray arrayWithArray:v.subviews];
                NSMutableArray<NSNumber *> *probeD = [NSMutableArray array];
                for (NSUInteger i = 0; i < probe.count; i++) [probeD addObject:@1];
                NSInteger pBudget = 40;
                while (probe.count > 0 && pBudget-- > 0) {
                    UIView *sv = probe.lastObject; [probe removeLastObject];
                    NSInteger sd = probeD.lastObject.integerValue; [probeD removeLastObject];
                    if (sv.hidden || sv.alpha <= 0.01) continue;
                    NSString *st = FLEXingScoutTextFromView(sv) ?: @"";
                    if (st.length > 0 &&
                        (FLEXingScoutTextHasExplicitSkipWord(st) ||
                         FLEXingScoutTextIsAdSignal(st))) { adLike = YES; break; }
                    if (sd < 2) {
                        for (UIView *s2 in sv.subviews) {
                            [probe addObject:s2]; [probeD addObject:@(sd + 1)];
                        }
                    }
                }
            }
            if (adLike && fullScreen) {
                CGPoint mid = CGPointMake(CGRectGetMidX(r), CGRectGetMidY(r));
                UIView *hit = [window hitTest:mid withEvent:nil];
                if (hit && (hit == v || [hit isDescendantOfView:v])) return v;
            }
        }
        if (d >= 6) continue;
        for (UIView *s in v.subviews) { [stack addObject:s]; [depths addObject:@(d + 1)]; }
    }
    return nil;
}

/// 点击类通道的目标语义：显式跳过词 / 广告类名带 skip-close / 广告上下文里的关闭词、
/// × 符号、右上角可交互控件。主窗口不认「>>」这类弱符号。
static BOOL FLEXingScoutInjectionViewHasSkipSemantics(UIView *view, UIWindow *window) {
    if (!view || !window) return NO;
    NSString *text = FLEXingScoutTextFromView(view) ?: @"";
    if (FLEXingScoutTextHasExplicitSkipWord(text)) return YES;
    NSString *cls = NSStringFromClass(view.class) ?: @"";
    NSString *lower = cls.lowercaseString;
    if ((FLEXingScoutIsAdRelatedClassName(cls) || FLEXingLaunchAdTerminatorClassLooksLaunch(cls)) &&
        ([lower containsString:@"skip"] || [lower containsString:@"close"])) return YES;
    BOOL adContext = FLEXingScoutIsLaunchAdWindow(window) ||
                     FLEXingScoutVisibleSplashOverlay(window) != nil;
    BOOL corner = FLEXingScoutIsSkipCornerView(view, window);
    if (!corner || !adContext) return NO;
    if (FLEXingScoutTextMatchesAdSkip(text, YES)) return YES;
    // 2.3.84：可交互判定统一走通用口径（UIControl / 手势 / 自绘 touches 处理）。
    if ((text.length == 0 || FLEXingScoutTextLooksLikeCountdownValue(text)) &&
        (FLEXingScoutViewIsInteractiveTarget(view) || [view isKindOfClass:UIControl.class])) return YES;
    return NO;
}

/// 统一注入作用域门禁。channel 只用于诊断 trace。
/// 通过条件：窗口有效且非系统浮层、视图可见且非 FLEX 自身 UI；独立开屏广告窗口
/// 直接放行；主窗口必须存在当前可见最上层的整屏开屏容器，且被点的视图在它子树内，
/// 同时不能是业务动作控件；点击类通道额外要求目标具备跳过语义。
/// 调用方只在「备用跳过已武装」期间启用本门禁（探索页清扫的即时动作不受影响）。
static BOOL FLEXingScoutInjectionScopeAllows(UIView *view, UIWindow *window,
                                             NSString *channel, BOOL requireSkipSemantics) {
    if (!view || !window) return NO;
    if (window.hidden || window.alpha <= 0.01 || FLEXingScoutIsSystemOverlayWindow(window)) return NO;
    if (view != window && (view.hidden || view.alpha <= 0.01)) return NO;
    NSString *cls = NSStringFromClass(view.class) ?: @"";
    if ([cls hasPrefix:@"FLEX"]) return NO;
    BOOL adWindow = FLEXingScoutIsLaunchAdWindow(window);
    BOOL windowLevelQuery = (view == window);   // WebView 通道只问「这个窗口能不能注入」
    if (!adWindow) {
        UIView *overlay = FLEXingScoutVisibleSplashOverlay(window);
        if (!overlay) {
            FLEXingTraceLaunch(@"adskip.guard.noSplash",
                [NSString stringWithFormat:@"%@ cls=%@", channel ?: @"?", cls]);
            return NO;
        }
        if (!windowLevelQuery) {
            if (!(view == overlay || [view isDescendantOfView:overlay])) {
                FLEXingTraceLaunch(@"adskip.guard.outside",
                    [NSString stringWithFormat:@"%@ cls=%@ overlay=%@", channel ?: @"?", cls,
                     NSStringFromClass(overlay.class) ?: @"?"]);
                return NO;
            }
            if (FLEXingScoutViewIsBusinessControl(view)) {
                FLEXingTraceLaunch(@"adskip.guard.business",
                    [NSString stringWithFormat:@"%@ cls=%@", channel ?: @"?", cls]);
                return NO;
            }
            // overlay 已确认是「可见 + 最上层 + 铺满整屏 + 广告语义」的开屏容器，
            // 它盖住整个主窗口，子树内不会有首页业务 UI（业务控件负面证据仍保留）。
            // 第三方 SDK 的跳过按钮常被无文字自绘子视图覆盖，hitTest 落点自身没有
            // 跳过语义，若还要求落点带语义，OCR / HID 的坐标点击会被白白拦下。
            BOOL insideConfirmedOverlay = (view == overlay || [view isDescendantOfView:overlay]);
            if (requireSkipSemantics && !insideConfirmedOverlay &&
                !FLEXingScoutInjectionViewHasSkipSemantics(view, window)) {
                FLEXingTraceLaunch(@"adskip.guard.semantics",
                    [NSString stringWithFormat:@"%@ cls=%@", channel ?: @"?", cls]);
                return NO;
            }
        }
    }
    // 全放行的开屏窗口也保留业务动作控件负面证据：主窗口被 present 的开屏 VC
    // 判成开屏窗口时，首页业务 UI 仍在层级里，不能因为「窗口放行」就允许点它们。
    if (adWindow && !windowLevelQuery && FLEXingScoutViewIsBusinessControl(view)) {
        FLEXingTraceLaunch(@"adskip.guard.business",
            [NSString stringWithFormat:@"%@ cls=%@ (adWindow)", channel ?: @"?", cls]);
        return NO;
    }
    return YES;
}

static UIViewController *FLEXingScoutTopViewController(UIViewController *root) {
    UIViewController *vc = root;
    NSInteger guard = 0;
    while (vc && guard++ < 12) {
        if (vc.presentedViewController && !vc.presentedViewController.isBeingDismissed) {
            vc = vc.presentedViewController;
        } else if ([vc isKindOfClass:UINavigationController.class] &&
                   ((UINavigationController *)vc).topViewController) {
            vc = ((UINavigationController *)vc).topViewController;
        } else if ([vc isKindOfClass:UITabBarController.class] &&
                   ((UITabBarController *)vc).selectedViewController) {
            vc = ((UITabBarController *)vc).selectedViewController;
        } else break;
    }
    return vc;
}

/// 开屏是否仍「活着」：提升层级的开屏窗口仍可见 / 顶层 VC 仍是开屏类 / 屏上仍有递减中的倒计时。
/// S3 用它区分「广告真结束了」和「只是被藏起来、App 还在等」。
static BOOL FLEXingScoutSplashStillActive(void) {
    UIApplication *app = UIApplication.sharedApplication;
    if (!app) return NO;
    for (UIWindow *w in app.windows) {
        if (w.hidden || w.alpha <= 0.01 || FLEXingScoutIsSystemOverlayWindow(w)) continue;
        NSString *wcls = NSStringFromClass(w.class) ?: @"";
        UIViewController *top = FLEXingScoutTopViewController(w.rootViewController);
        NSString *topCls = top ? NSStringFromClass(top.class) : @"";
        BOOL elevated = w.windowLevel > UIWindowLevelNormal + 0.5;
        if (FLEXingLaunchAdTerminatorClassLooksLaunch(topCls)) return YES;
        if (elevated && FLEXingLaunchAdTerminatorClassLooksLaunch(wcls)) return YES;
        // 屏上倒计时 + 跳过 / 广告文案同窗出现：开屏仍在计时。
        NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithArray:w.subviews];
        NSInteger visited = 0;
        BOOL countdown = NO, adWord = NO;
        while (stack.count > 0 && visited < 120) {
            UIView *v = stack.lastObject;
            [stack removeLastObject];
            visited++;
            if (v.hidden || v.alpha <= 0.01) continue;
            // 铺满窗口 ≥70% 的广告 / 开屏类容器仍可见：即使没有可读文案，也说明开屏没结束。
            // 旧实现只认 topVC / 窗口类名 / 倒计时文案，锚点恰好是会被倒计时刷新的临时视图时，
            // validate 会把「锚点消失」误判成「广告已消失」并提前收尾 watcher，表现为
            // 有时成功、有时没反应、有时快有时慢。
            if (v != w) {
                NSString *vcls = NSStringFromClass(v.class) ?: @"";
                if (FLEXingScoutIsAdRelatedClassName(vcls) ||
                    FLEXingLaunchAdTerminatorClassLooksLaunch(vcls)) {
                    BOOL ancestorVisible = YES;
                    UIView *p = v;
                    while (p && p != w) {
                        if (p.hidden || p.alpha <= 0.01) { ancestorVisible = NO; break; }
                        p = p.superview;
                    }
                    if (ancestorVisible && w.bounds.size.width > 0 && w.bounds.size.height > 0) {
                        CGRect r = [v convertRect:v.bounds toView:w];
                        if (r.size.width >= w.bounds.size.width * 0.70 &&
                            r.size.height >= w.bounds.size.height * 0.70) return YES;
                    }
                }
            }
            NSString *t = FLEXingScoutTextFromView(v);
            if (t.length > 0) {
                if (FLEXingScoutIsCountdownText(t)) countdown = YES;
                if (FLEXingScoutTextIsAdSignal(t) || FLEXingScoutTextContainsAdSkipWord(t)) adWord = YES;
                if (countdown && adWord) return YES;
            }
            if (v.subviews.count > 0) [stack addObjectsFromArray:v.subviews];
        }
    }
    return NO;
}

/// 没有 pending 锚点时给 S1 找一个开屏视图做拥有者链起点：顶层开屏 VC 的 view / 开屏窗口。
static UIView *FLEXingScoutSplashAnchorView(void) {
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if (w.hidden || FLEXingScoutIsSystemOverlayWindow(w)) continue;
        UIViewController *top = FLEXingScoutTopViewController(w.rootViewController);
        if (top && FLEXingLaunchAdTerminatorClassLooksLaunch(NSStringFromClass(top.class)) && top.viewIfLoaded)
            return top.viewIfLoaded;
        if (w.windowLevel > UIWindowLevelNormal + 0.5 &&
            FLEXingLaunchAdTerminatorClassLooksLaunch(NSStringFromClass(w.class))) return w;
    }
    return nil;
}

/// 规则已经处置过开屏（隐藏 / 透明 / 移除命中的是开屏本体 / 顶层开屏 VC / 开屏窗口）：
/// 备用跳过立即让路——不再点击、OCR 或按记忆抢跑，也不把规则的效果学成跳过坐标；
/// 只补一次 S1/S2 结束信号（规则只藏视图时 App 往往还在等倒计时），然后收尾。
static void FLEXingScoutYieldToRuleHandledLaunchAd(NSString *context) {
    if (gFLEXingLaunchSkipFired) return;
    FLEXingTraceLaunch(@"adskip.rule.handled", context ?: @"?");
    UIView *anchor = gFLEXingPendingAnchor;
    if ((!anchor || !anchor.window) && NSThread.isMainThread) {
        UIView *fallback = FLEXingScoutSplashAnchorView();
        if (fallback) anchor = fallback;
    }
    if (NSThread.isMainThread && anchor &&
        gFLEXingTerminatorAttempts < kFLEXingMaxTerminatorAttempts) {
        gFLEXingTerminatorAttempts++;
        NSString *layer = nil;
        if (FLEXingLaunchAdTerminatorFinishSplash(anchor, &layer)) {
            FLEXingTraceLaunch(@"adskip.layer", layer ?: @"?");
        }
    }
    FLEXingScoutResetPendingCycle();
    FLEXingScoutMarkLaunchSkipFired();
}

/// 每轮扫描开头调用：复核上一次触发是否真的让广告容器消失。
/// 返回 YES 表示可以收尾（已确认成功，或已达尝试上限放弃）。
static BOOL FLEXingScoutValidatePendingSkip(void) {
    // 规则已经接管开屏：让路并把决定权交给结束信号层，不学习坐标。
    if (FLEXingLaunchAdTerminatorRuleHasHandledLaunchAd()) {
        FLEXingScoutYieldToRuleHandledLaunchAd(@"validate");
        return YES;
    }
    if (gFLEXingLaunchSkipFired) return YES;
    if (!gFLEXingPendingChannel) return NO;
    UIView *anchor = gFLEXingPendingAnchor;
    BOOL gone = NO;
    if (!anchor) {
        gone = YES;  // 弱引用已释放：广告视图树被拆掉
    } else {
        UIView *cursor = anchor;
        NSInteger depth = 0;
        while (cursor && depth < 8) {
            if (cursor.hidden || cursor.alpha <= 0.01) { gone = YES; break; }
            cursor = cursor.superview;
            depth++;
        }
        if (!gone && !anchor.window) gone = YES;
        // 补判：部分 App 的跳过按钮挂在常驻视图上，广告只是覆盖层被撤掉，anchor
        // 一直 visible 且在窗内。触发前观察到开屏广告上下文、现在上下文消失，同样
        // 说明广告走了。打偏时广告仍在，这个条件不会成立，不会固化错误坐标。
        if (!gone && gFLEXingPendingHadAdContext && NSThread.isMainThread &&
            !FLEXingScoutHasLaunchAdContext()) gone = YES;
        // 规则把锚点藏掉 / 移除 ≠ 广告结束（App 可能仍在等倒计时）；
        // 但此时也不该把规则的效果算成自己跳成功、更不能固化坐标。
        if (gone && anchor && FLEXingLaunchAdTerminatorViewHiddenByRule(anchor)) {
            FLEXingTraceLaunch(@"adskip.validate.hiddenByRule", NSStringFromClass(anchor.class) ?: @"?");
            gone = NO;
            if (FLEXingLaunchAdTerminatorRuleHasHandledLaunchAd()) {
                FLEXingScoutYieldToRuleHandledLaunchAd(@"hiddenByRule");
                return YES;
            }
        }
    }
    // 2.3.80：广告上下文确实消失时，不该被「开屏窗口 / VC 还在」永久拖住。
    // FLEXingScoutSplashStillActive 只认窗口类名、顶层 VC 与满屏广告容器，
    // 聚合 SDK 的开屏窗口 / YYSplashRootVC 往往在广告结束后仍常驻一小会儿，
    // 于是 gone 的 pending 每轮都进下面的 S3 分支反复补 S1/S2，直到
    // kFLEXingMaxTerminatorAttempts 耗尽才肯确认 —— adskip.confirmed 不出现，
    // FLEXingScoutPersistLearnedPoint 就不执行，学习坐标永远不落盘，下一次冷启动
    // FLEXingScoutTryLearnedSkipTap 读不到记录直接返回 NO（记忆抢跑「像失效」）。
    // 触发前看到过广告文案、现在文案信号消失，是广告已走的确定证据。
    BOOL contextConfirmedGone = gone && gFLEXingPendingHadAdContext &&
        NSThread.isMainThread && !FLEXingScoutHasLaunchAdContext();
    if (contextConfirmedGone) {
        FLEXingTraceLaunch(@"adskip.validate.contextGone",
            [NSString stringWithFormat:@"channel=%@", gFLEXingPendingChannel]);
    }
    // S3：视觉上消失还不够，开屏窗口 / 开屏 VC / 倒计时仍在 → 继续走结束信号层。
    if (gone && !contextConfirmedGone && NSThread.isMainThread &&
        FLEXingScoutSplashStillActive()) {
        FLEXingTraceLaunch(@"adskip.validate.stillActive",
            [NSString stringWithFormat:@"channel=%@", gFLEXingPendingChannel]);
        // 刚触发不久（< 0.45s）：很可能正处在退场动画 / 回调派发中，先等它落定。
        // 旧实现在这里立刻再调 S1/S2，把退场动画反复打断 → 视觉上「频闪」；
        // 同时把 goneSince 记上，让外层本轮不再继续扫描叠加触发。
        NSTimeInterval sinceTrigger = FLEXingProcessElapsedSinceLaunch() - gFLEXingPendingLastRegisterAt;
        if (sinceTrigger >= 0 && sinceTrigger < kFLEXingPendingGraceSeconds) {
            if (gFLEXingPendingGoneSince <= 0)
                gFLEXingPendingGoneSince = FLEXingProcessElapsedSinceLaunch();
            return NO;
        }
        if (gFLEXingTerminatorAttempts < kFLEXingMaxTerminatorAttempts) {
            gFLEXingTerminatorAttempts++;
            NSString *layer = nil;
            if (FLEXingLaunchAdTerminatorFinishSplash(anchor ?: FLEXingScoutSplashAnchorView(), &layer)) {
                gFLEXingPendingChannel = [gFLEXingPendingChannel stringByAppendingFormat:@"+term.%@", layer ?: @"?"];
                FLEXingTraceLaunch(@"adskip.layer", layer ?: @"?");
            }
            // 无论这次里层有没有找到可调用的方法，都刷新等待期：既给退场动画留时间，
            // 也避免 0.3s 后立刻重复触发同一层。
            gFLEXingPendingLastRegisterAt = FLEXingProcessElapsedSinceLaunch();
        }
        gFLEXingPendingGoneSince = 0;
        if (gFLEXingPendingTries >= kFLEXingMaxPendingTries) {
            FLEXingTraceLaunch(@"adskip.giveup", gFLEXingPendingChannel);
            FLEXingScoutMarkPendingAnchorFailed();
            FLEXingScoutResetPendingCycle();
        }
        return NO;
    }
    if (gone && !gFLEXingPendingFlushing) {
        NSTimeInterval now = FLEXingProcessElapsedSinceLaunch();
        if (gFLEXingPendingGoneSince <= 0) { gFLEXingPendingGoneSince = now; return NO; }
        if (now - gFLEXingPendingGoneSince < 0.5) return NO;
    }
    if (!gone) gFLEXingPendingGoneSince = 0;
    if (gone) {
        FLEXingTraceLaunch(@"adskip.confirmed",
            [NSString stringWithFormat:@"channel=%@ tries=%ld",
             gFLEXingPendingChannel, (long)gFLEXingPendingTries]);
        // 只有「广告确实消失」才把这次点击坐标写进记忆；打偏的坐标永不固化。
        FLEXingScoutPersistLearnedPoint(gFLEXingPendingChannel);
        gFLEXingLaunchSkipFired = YES;
        return YES;
    }
    // 一轮 6 次通道尝试后广告仍在：只重置本轮 pending，让下一轮从通道链重新来，
    // 而不是把整个 10 秒窗口（33 轮扫描）以「已成功」收尾。旧实现这里直接置
    // fired=YES + disarm，广告还在屏上 watcher 就已经停了，表现就是「没任何效果」。
    if (gFLEXingPendingTries >= kFLEXingMaxPendingTries) {
        FLEXingTraceLaunch(@"adskip.giveup", gFLEXingPendingChannel);
        // 这个视图整轮通道都试过了还没让广告消失：记入失败表，下次扫描换别的候选，
        // 避免死磕同一个点把后面真正能跳过的按钮永远挤出机会。
        FLEXingScoutMarkPendingAnchorFailed();
        FLEXingScoutResetPendingCycle();
        return NO;
    }
    FLEXingTraceLaunch(@"adskip.retry",
        [NSString stringWithFormat:@"channel=%@ tries=%ld visible=YES",
         gFLEXingPendingChannel, (long)gFLEXingPendingTries]);
    return NO;
}

/// watcher 结束窗口前调用：最后一次复核 pending。广告常在窗口末端才真正撤掉，
/// 之前的实现一到第 33 轮 / 超时就 Disarm 并 return，最后一次触发没机会被确认，
/// 坐标也就永远不落盘 —— 这是「看着跳过了，独立 App 却显示未学习」的成因之一。
void FLEXingScoutFlushLaunchSkipPending(void) {
    if (gFLEXingPendingChannel.length == 0) return;
    gFLEXingPendingFlushing = YES;
    FLEXingScoutValidatePendingSkip();
    gFLEXingPendingFlushing = NO;
}

/// 2.3.80：只复核 pending、不叠加任何点击 / 识别。
/// watcher 里记忆抢跑返回 YES 时原本整轮跳过 FLEXingScoutTrySkipVisibleLaunchAd，
/// 连带把开头的 FLEXingScoutValidatePendingSkip 也跳过了：抢跑发出的那一击要等
/// 下一轮才有人验证，坐标落盘被反复推迟；抢跑连续命中时更是长期无人确认。
void FLEXingScoutValidateLaunchSkipPendingOnly(void) {
    if (gFLEXingLaunchSkipFired || gFLEXingPendingChannel.length == 0) return;
    FLEXingTraceLaunch(@"adskip.fallback.validate", @"记忆抢跑后仅复核 pending");
    FLEXingScoutValidatePendingSkip();
}

#pragma mark - 位置记忆抢跑（识别前的第一击）

/// 2.3.85：廉价的「独立开屏广告窗口」判定（不遍历视图树）：提升层级 / 广告或开屏
/// 类名 / 顶层 VC 为开屏类。供记忆抢跑上下文判定与入窗事件驱动的快速抢跳共用，
/// 让纯图片 / 像素绘制的开屏（无可读文字）也能走记忆抢跑而不是被上下文判定挡掉。
static BOOL FLEXingScoutWindowLooksLikeLaunchWindowCheap(UIWindow *w) {
    if (!w || ![w isKindOfClass:UIWindow.class] || w.hidden || w.alpha <= 0.01) return NO;
    if (FLEXingScoutIsSystemOverlayWindow(w)) return NO;
    if (w.windowLevel > UIWindowLevelNormal + 0.5 &&
        FLEXingScoutWindowCoversScreen(w)) return YES;
    NSString *wc = NSStringFromClass(w.class) ?: @"";
    if (FLEXingScoutIsAdRelatedClassName(wc) ||
        FLEXingLaunchAdTerminatorClassLooksLaunch(wc)) return YES;
    UIViewController *top = FLEXingScoutTopViewController(w.rootViewController);
    if (top) {
        NSString *tc = NSStringFromClass(top.class) ?: @"";
        if (FLEXingScoutIsAdRelatedClassName(tc) ||
            FLEXingLaunchAdTerminatorClassLooksLaunch(tc)) return YES;
    }
    return NO;
}

/// 轻量开屏广告上下文：只看窗口顶层少量视图的文本 + 是否有提升层级独立窗口。
/// 目的不是识别跳过按钮，而是防止启动图 / App 首页阶段就按记忆坐标误点正常控件。
static BOOL FLEXingScoutHasLaunchAdContext(void) {
    UIApplication *app = UIApplication.sharedApplication;
    if (!app) return NO;
    for (UIWindow *w in app.windows) {
        if (w.hidden || w.alpha <= 0.01) continue;
        // 系统输入 / 提示窗口（键盘、UITextEffectsWindow 等）层级高于 Normal 但绝不是开屏。
        // 旧实现把它们当成「提升层级 = 有广告上下文」，导致 HasLaunchAdContext 整个进程
        // 恒为 YES：记忆抢跑在开屏出现前就会拿首页右上角控件当跳过按钮点下去；
        // pending 的「广告上下文消失」补偿判据也永远不成立。
        if (FLEXingScoutIsSystemOverlayWindow(w)) continue;
        // 2.3.85：独立开屏窗口本身就是上下文，不要求有可读文字（纯图片 / 像素开屏）。
        if (FLEXingScoutWindowLooksLikeLaunchWindowCheap(w)) return YES;
        NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithArray:w.subviews];
        NSInteger visited = 0;
        while (stack.count > 0 && visited < 40) {
            UIView *v = stack.lastObject;
            [stack removeLastObject];
            visited++;
            // 被规则藏掉的信息流「广告」角标不能算开屏上下文（虎扑首页即有两处
            // hidden=YES 的 HPUILabel「广告」）：否则记忆抢跑会在首页上按旧坐标点下去。
            if (v.hidden || v.alpha <= 0.01) continue;
            NSString *t = FLEXingScoutTextFromView(v);
            if (t.length > 0 && (FLEXingScoutTextIsAdSignal(t) ||
                                 FLEXingScoutTextContainsAdSkipWord(t))) return YES;
            if (v.subviews.count > 0) [stack addObjectsFromArray:v.subviews];
        }
    }
    return NO;
}

/// 2.3.81：10 秒基准窗口结束时的延长观察判据。只读窗口状态：存在可见、非系统浮层
/// 的独立开屏广告窗口（提升层级 / 广告类名 / 开屏顶层 VC），或主窗口里当前仍可见
/// 且位于最上层的整屏开屏容器 → 认为广告还在，watcher 继续低频观察到 20 秒硬上限。
BOOL FLEXingScoutLaunchAdStillObservable(void) {
    if (gFLEXingLaunchSkipFired || !gFLEXingLaunchSkipArmed) return NO;
    UIApplication *app = UIApplication.sharedApplication;
    if (!app) return NO;
    for (UIWindow *w in app.windows) {
        if (![w isKindOfClass:UIWindow.class] || w.hidden || w.alpha <= 0.01) continue;
        if (FLEXingScoutIsSystemOverlayWindow(w)) continue;
        if (FLEXingScoutIsLaunchAdWindow(w)) return YES;
        if (FLEXingScoutVisibleSplashOverlay(w) != nil) return YES;
    }
    return NO;
}

/// 上次确认成功时真正奏效的策略通道：ocr / timer(S2) / end(S1) / close / tap。
/// 同一台设备同一个 App 的开屏模板通常固定，下一轮冷启动按上次奏效的策略给
/// 结束信号层与 OCR 排先后（识别到倒计时时仍以计时快进优先）。进程内只读一次盘。
static NSString *FLEXingScoutLearnedStrategyHint(void) {
    static NSString *hint = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
        NSDictionary *rec = FLEXingAdSkipLearnedPoint(bundleID);
        id chObj = rec[FLEXingAdSkipPointKeyChannel];
        if (![chObj isKindOfClass:NSString.class]) return;
        NSString *ch = (NSString *)chObj;
        if ([ch containsString:@"ocr"]) hint = @"ocr";
        else if ([ch containsString:@"term.S2"]) hint = @"timer";
        else if ([ch containsString:@"term.S1"]) hint = @"end";
        else if ([ch containsString:@"close"]) hint = @"close";
        else if (ch.length > 0) hint = @"tap";
    });
    return hint;
}

/// 按学习到的历史点位，在广告刚出现时抢先投一次合成触摸。
/// 默认自动学习：位置稳定就记忆与识别交替，周期性移动就按周期预测；找不到规律时
/// 不按记忆盲点，只走识别。只作为「加速」：不停止 watcher、不跳过识别通道；打偏由
/// 识别 / OCR / HID 继续兜底，识别成功后会把新坐标追加进历史，位置变动可自愈。
/// 误触防护：启动 3 秒窗口 + 进程内 2 次上限 + 屏幕尺寸/方向校验 + 开屏广告上下文
/// + 命中视图必须是右上角小按钮或含跳过文案；只用合成触摸，不投系统级 HID。
BOOL FLEXingScoutTryLearnedSkipTap(void) {
    if (gFLEXingLaunchSkipFired || !gFLEXingLaunchSkipArmed) return NO;
    // 规则已处置开屏：不按记忆坐标抢跑，避免点到被规则藏掉的开屏下面。
    if (FLEXingLaunchAdTerminatorRuleHasHandledLaunchAd()) return NO;
    // 已有 pending 正在验证时不再抢跑：0.12 秒抢跑后 0.3 秒轮次若再投一次会重复点击，
    // 也会让 pending 尝试次数虚增。等下一轮 validate 判定后再决定是否继续。
    if (gFLEXingPendingChannel.length > 0) return NO;
    NSTimeInterval elapsed = FLEXingProcessElapsedSinceLaunch() - gFLEXingLaunchSkipArmedAt;
    if (elapsed < 0 || elapsed > 3.0) return NO;
    if (gFLEXingLearnedTapTries >= kFLEXingMaxLearnedTapTries) return NO;

    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    NSDictionary *rec = FLEXingAdSkipLearnedPoint(bundleID);
    if (!rec) return NO;
    NSNumber *nx = rec[FLEXingAdSkipPointKeyNX], *ny = rec[FLEXingAdSkipPointKeyNY];
    NSNumber *sw = rec[FLEXingAdSkipPointKeyScreenWidth];
    NSNumber *sh = rec[FLEXingAdSkipPointKeyScreenHeight];
    NSNumber *ori = rec[FLEXingAdSkipPointKeyOrientation];
    CGRect bounds = UIScreen.mainScreen.bounds;
    if (bounds.size.width <= 0 || bounds.size.height <= 0) return NO;
    // 尺寸 / 方向变了就不按旧坐标点（旧记录保留，识别成功后会自动校准覆盖）。
    // 启动早期 statusBarOrientation 可能是 Unknown(0)：任一侧为 0 时跳过方向校验，
    // 否则「学得到、永远判失效」。尺寸校验始终生效。
    NSInteger savedOri = ori.integerValue;
    NSInteger currentOri = UIApplication.sharedApplication.statusBarOrientation;
    BOOL oriMismatch = savedOri != 0 && currentOri != 0 && savedOri != currentOri;
    if (sw.doubleValue < bounds.size.width - 2.0 || sw.doubleValue > bounds.size.width + 2.0 ||
        sh.doubleValue < bounds.size.height - 2.0 || sh.doubleValue > bounds.size.height + 2.0 ||
        oriMismatch) {
        FLEXingTraceLaunch(@"adskip.learned.stale", @"屏幕尺寸/方向变化，旧坐标不投点，交给识别重新校准");
        return NO;
    }
    if (!FLEXingScoutHasLaunchAdContext()) {
        FLEXingTraceLaunch(@"adskip.learned.wait", @"尚未出现开屏广告上下文");
        return NO;
    }

    // ─── 自动学习策略：由历史点位决定这一击走「记忆」还是「只识别」──────────────
    // 位置几乎不变 → 记忆与识别交替（连续 3 次记忆后强制 1 次识别核对）；
    // 位置隔几次变一次 → 在历史里找 2~4 的周期并预测下一个位置；
    // 两者都不是 → 不按记忆盲点，本次只走识别，避免位置变了以后每次都点空。
    CGSize screenSize = bounds.size;
    NSMutableArray<NSDictionary *> *history = [NSMutableArray array];
    id rawHistory = rec[FLEXingAdSkipPointKeyHistory];
    if ([rawHistory isKindOfClass:NSArray.class]) {
        for (id item in rawHistory) {
            if (FLEXingScoutPointMatchesScreen(item, screenSize, currentOri)) [history addObject:item];
        }
    }
    // 只看最近 5 个点判断「位置是否稳定」：按钮挪一次之后，新位置连续成功几次就会
    // 重新算稳定，不会被很久以前的旧位置一直拖着「不稳定」。
    NSUInteger stableCount = MIN(history.count, (NSUInteger)5);
    BOOL stable = YES;
    for (NSUInteger i = history.count - stableCount; i < history.count; i++) {
        NSDictionary *point = history[i];
        if (!FLEXingScoutPointsClose(point[FLEXingAdSkipPointKeyNX],
                                     point[FLEXingAdSkipPointKeyNY], nx, ny)) {
            stable = NO;
            break;
        }
    }
    CGPoint screen = CGPointMake(nx.doubleValue * bounds.size.width,
                                 ny.doubleValue * bounds.size.height);
    NSString *mode = @"stable";
    if (!stable) {
        NSInteger period = FLEXingScoutDetectPeriod(history);
        if (period > 0) {
            NSDictionary *predicted = history[(NSUInteger)(history.count - period)];
            screen = CGPointMake([predicted[FLEXingAdSkipPointKeyNX] doubleValue] * bounds.size.width,
                                 [predicted[FLEXingAdSkipPointKeyNY] doubleValue] * bounds.size.height);
            mode = [NSString stringWithFormat:@"pattern%ld", (long)period];
        } else {
            FLEXingTraceLaunch(@"adskip.learned.unstable",
                [NSString stringWithFormat:@"历史 %lu 点既不稳定也没有 2~4 周期，本次只用识别",
                 (unsigned long)history.count]);
            return NO;
        }
    }
    NSInteger memoryFires = [rec[FLEXingAdSkipPointKeyMemoryFires] integerValue];
    NSMutableDictionary *updated = [rec mutableCopy];
    if (memoryFires >= 3) {
        // 自动纠错：连续 3 次记忆后强制走一次纯识别，防止记忆长期不核对。
        updated[FLEXingAdSkipPointKeyMemoryFires] = @0;
        FLEXingSaveAdSkipLearnedPoint(bundleID, updated);
        FLEXingTraceLaunch(@"adskip.learned.probe", @"连续 3 次记忆抢跑，本轮改用识别核对");
        return NO;
    }

    // 记忆点不止一个：开屏模板在不同启动间可能切换（七猫每次可能换不同自研 adapter），
    // 跳过位置会在几个历史点位间跳动。主点位（最新 / 周期预测）之外，再带最近 2 个
    // 互不重合的历史点位；每个点都要通过 hitTest 的跳过形态校验才会真的点下去，
    // 避免「只记一个点，模板一换就永远点空」。
    NSMutableArray<NSValue *> *candidatePoints =
        [NSMutableArray arrayWithObject:[NSValue valueWithCGPoint:screen]];
    for (NSInteger i = (NSInteger)history.count - 1; i >= 0 && candidatePoints.count < 3; i--) {
        NSDictionary *item = history[(NSUInteger)i];
        NSNumber *hx = item[FLEXingAdSkipPointKeyNX];
        NSNumber *hy = item[FLEXingAdSkipPointKeyNY];
        if (![hx respondsToSelector:@selector(doubleValue)] ||
            ![hy respondsToSelector:@selector(doubleValue)]) continue;
        CGPoint hp = CGPointMake(hx.doubleValue * bounds.size.width,
                                 hy.doubleValue * bounds.size.height);
        BOOL dup = NO;
        for (NSValue *existing in candidatePoints) {
            CGPoint ep = existing.CGPointValue;
            if (fabs(ep.x - hp.x) <= bounds.size.width * 0.05 &&
                fabs(ep.y - hp.y) <= bounds.size.height * 0.05) { dup = YES; break; }
        }
        if (!dup) [candidatePoints addObject:[NSValue valueWithCGPoint:hp]];
    }

    UIApplication *app = UIApplication.sharedApplication;
    NSArray<UIWindow *> *windows =
        [app.windows sortedArrayUsingComparator:^NSComparisonResult(UIWindow *a, UIWindow *b) {
        if (a.windowLevel > b.windowLevel) return NSOrderedAscending;
        if (a.windowLevel < b.windowLevel) return NSOrderedDescending;
        return NSOrderedSame;
    }];

    UIView *chosenHit = nil;
    UIWindow *chosenWindow = nil;
    CGPoint chosenScreen = screen;
    CGPoint chosenInWindow = CGPointZero;
    BOOL chosenCorner = NO, chosenSkipWord = NO;
    NSInteger chosenIndex = 0;
    for (NSInteger pi = 0; pi < (NSInteger)candidatePoints.count && !chosenHit; pi++) {
        CGPoint candidate = candidatePoints[(NSUInteger)pi].CGPointValue;
        for (UIWindow *w in windows) {
            if (w.hidden || w.alpha <= 0.01) continue;
            // 系统浮层窗口（UITextEffectsWindow 等）永远在屏上且覆盖全屏，不跳过的话
            // 记忆坐标最先打到它们身上，命中任意普通视图都失败，抢跑永远无效。
            if (FLEXingScoutIsSystemOverlayWindow(w)) continue;
            NSString *cls = NSStringFromClass(w.class) ?: @"";
            CGPoint inWindow = CGPointMake(candidate.x - w.frame.origin.x,
                                           candidate.y - w.frame.origin.y);
            if (!CGRectContainsPoint(w.bounds, inWindow)) continue;
            UIView *hit = [w hitTest:inWindow withEvent:nil];
            if (!hit || hit == w) continue;
            BOOL corner = FLEXingScoutIsSkipCornerView(hit, w);
            NSString *hitText = FLEXingScoutTextFromView(hit);
            BOOL skipWord = FLEXingScoutIsDedicatedLaunchAdWindow(w)
                ? FLEXingScoutTextContainsAdSkipWord(hitText)
                : FLEXingScoutTextHasExplicitSkipWord(hitText);
            // 只凭「右上角小按钮几何」就点太宽：学习点落到首页右上角搜索 / 会员按钮时
            // 也会命中 corner，点进去就是替用户乱点，还可能把 anchor 拖走让 watcher
            // 误判广告消失。要求跳过文案，或所在窗口 / 命中祖先确实是广告 / 开屏类。
            BOOL hitAdClass = NO;
            UIView *cursorHit = hit;
            NSInteger hitDepth = 0;
            while (cursorHit && cursorHit != w && hitDepth++ < 4) {
                NSString *hc = NSStringFromClass(cursorHit.class) ?: @"";
                if (FLEXingScoutIsAdRelatedClassName(hc) ||
                    FLEXingScoutClassLooksLaunchRelated(hc)) { hitAdClass = YES; break; }
                cursorHit = cursorHit.superview;
            }
            BOOL winsAd = FLEXingScoutIsLaunchAdWindow(w) ||
                          FLEXingScoutIsAdRelatedClassName(cls) ||
                          FLEXingScoutClassLooksLaunchRelated(cls);
            if (!skipWord && !(corner && (winsAd || hitAdClass))) {
                // 2.3.83：开屏窗口重写 hitTest:withEvent:（QMAd.YYSplashWindow）时，
                // hitTest 可能命中整屏画布；按坐标几何找真正的跳过控件再复核一次。
                UIView *alt = FLEXingScoutResolveTargetAtPoint(hit, w, inWindow);
                if (alt && alt != hit) {
                    BOOL altCorner = FLEXingScoutIsSkipCornerView(alt, w);
                    NSString *altText = FLEXingScoutTextFromView(alt);
                    BOOL altSkipWord = FLEXingScoutIsDedicatedLaunchAdWindow(w)
                        ? FLEXingScoutTextContainsAdSkipWord(altText)
                        : FLEXingScoutTextHasExplicitSkipWord(altText);
                    if (altSkipWord || (altCorner && winsAd)) {
                        hit = alt;
                        corner = altCorner;
                        skipWord = altSkipWord;
                    }
                }
            }
            if (!skipWord && !(corner && (winsAd || hitAdClass))) continue;
            chosenHit = hit;
            chosenWindow = w;
            chosenScreen = candidate;
            chosenInWindow = inWindow;
            chosenCorner = corner;
            chosenSkipWord = skipWord;
            chosenIndex = pi;
            break;
        }
    }
    if (!chosenHit) {
        FLEXingTraceLaunch(@"adskip.learned.miss",
            [NSString stringWithFormat:@"%lu 个记忆点都未命中跳过按钮形态，放弃抢跑",
             (unsigned long)candidatePoints.count]);
        return NO;
    }
    // 记忆坐标可能落在首页业务控件上（窗口 / 祖先判据被信息流广告卡片抬高）：
    // 统一按总闸复核命中视图，主窗口首页一律不抢跑。
    if (!FLEXingScoutInjectionScopeAllows(chosenHit, chosenWindow, @"learned.tap", YES)) {
        FLEXingTraceLaunch(@"adskip.learned.guard",
            [NSString stringWithFormat:@"cls=%@ @%.0f,%.0f",
             NSStringFromClass(chosenHit.class) ?: @"?", chosenScreen.x, chosenScreen.y]);
        return NO;
    }

    updated[FLEXingAdSkipPointKeyMemoryFires] = @(memoryFires + 1);
    FLEXingSaveAdSkipLearnedPoint(bundleID, updated);
    FLEXingTraceLaunch(@"adskip.learned.decide",
        [NSString stringWithFormat:@"%@ 第 %ld 次记忆 @%.0f,%.0f(点%ld/%lu) 历史 %lu 点",
         mode, (long)(memoryFires + 1), chosenScreen.x, chosenScreen.y,
         (long)(chosenIndex + 1), (unsigned long)candidatePoints.count,
         (unsigned long)history.count]);
    gFLEXingLearnedTapTries++;
    FLEXingTraceLaunch(@"adskip.learned.tap",
        [NSString stringWithFormat:@"%@ @%.0f,%.0f cls=%@ corner=%@ word=%@",
         bundleID, chosenScreen.x, chosenScreen.y,
         NSStringFromClass(chosenHit.class) ?: @"?",
         chosenCorner ? @"YES" : @"NO", chosenSkipWord ? @"YES" : @"NO"]);
    // 命中视图可能只是按钮里的 UILabel：沿父链找最近的可交互祖先，但仍用下面
    // 记忆的精确坐标投点——不能走 FLEXingScoutSyntheticTapOnView，它会改成「视图
    // 中心」，hit 到全屏大容器时会把这一击偏到屏幕中央。
    UIView *tapTarget = chosenHit;
    if (![chosenHit isKindOfClass:UIControl.class] && chosenHit.gestureRecognizers.count == 0 &&
        !FLEXingScoutViewHandlesCustomTouches(chosenHit)) {
        UIView *cursor = chosenHit.superview;
        NSInteger depth = 0;
        while (cursor && cursor != chosenWindow && depth < 6) {
            if ([cursor isKindOfClass:UIControl.class] ||
                cursor.gestureRecognizers.count > 0 ||
                FLEXingScoutViewHandlesCustomTouches(cursor)) { tapTarget = cursor; break; }
            cursor = cursor.superview;
            depth++;
        }
    }
    // 旧实现只投原始 touchesBegan/Ended：对 UIControl 的 addTarget / 手势 target
    // 都不生效，记忆抢跑每次都「发出一击」却什么也没发生，还照样登记 pending 挡掉
    // 本轮扫描。现在可交互目标先走 sendActions / 手势 action，失败才降级原始触摸。
    BOOL fired = NO;
    if ([tapTarget isKindOfClass:UIControl.class] ||
        tapTarget.gestureRecognizers.count > 0 ||
        FLEXingScoutViewHandlesCustomTouches(tapTarget)) {
        // 2.3.79：记忆点就是精确坐标，别再被 tapTarget 中心覆盖掉（整屏画布会漂到中央）。
        fired = FLEXingScoutTriggerSkipTargetAtPoint(tapTarget, chosenInWindow);
    }
    if (!fired) fired = FLEXingScoutDirectTouchesOnView(tapTarget, chosenInWindow);
    if (fired) {
        if (!FLEXingScoutRegisterPendingSkip(chosenHit, @"learned.tap")) return NO;
        // register 会按 hit 视图中心记坐标；这里覆盖回记忆的精确屏幕坐标，
        // 避免确认成功后把坐标「漂移」成容器中心。（后续识别通道若真的点中
        // 新位置的按钮，register 会再次重算，位置变动即可自愈。）
        gFLEXingPendingScreenPoint = chosenScreen;
        return YES;
    }
    return NO;
}

#pragma mark - 启动期事件钩子（AdSkip 式文字 / 入窗拦截）

// gFLEXingLaunchSkipArmed / gFLEXingLaunchSkipArmedAt 已在文件头部统一定义（注入总闸也要读）。
static IMP gOrigLabelSetText = NULL;
static IMP gOrigLabelSetAttributedText = NULL;
static IMP gOrigButtonSetTitle = NULL;
static IMP gOrigButtonSetAttributedTitle = NULL;
static IMP gOrigDidMoveToWindow = NULL;

// 2.3.81：基准 10 秒 + 广告仍存在时最多延长到 20 秒（watcher 33 轮后进入低频
// 观察）；事件钩子与注入总闸同窗口，硬上限 20.5 秒后 watcher 必定 disarm。
static BOOL FLEXingScoutHooksActive(void) {
    // 2.3.86：已成功跳过一次后钩子仍保持武装（直到 watcher 基准轮 / 硬上限 disarm）：
    // 有些 App 同一次冷启动有多套开屏（先自家启动页 / 占位跳过，随后 SDK 开屏）。
    // 旧实现一成功就还原 IMP，第二套开屏的「跳过」入窗时已无人处理，只能等倒计时。
    // 重新武装由 TrySkipHookedViewNow 里的 hook.rearm 分支严格校验后触发。
    return gFLEXingLaunchSkipArmed &&
           (FLEXingProcessElapsedSinceLaunch() - gFLEXingLaunchSkipArmedAt) <= 20.5;
}

/// UIKit 已知属性的廉价文本读取：didMoveToWindow 会对每个入窗视图调用，
/// 这里只碰固定属性，不做 CATextLayer / KVC 全通道（那在延迟队列里做一次）。
static NSString *FLEXingScoutCheapSkipText(UIView *view) {
    if ([view isKindOfClass:UILabel.class]) {
        UILabel *l = (UILabel *)view;
        NSString *t = l.text.length ? l.text : l.attributedText.string;
        if (t.length) return t;
    } else if ([view isKindOfClass:UIButton.class]) {
        UIButton *b = (UIButton *)view;
        NSString *t = b.currentTitle.length ? b.currentTitle : b.currentAttributedTitle.string;
        if (!t.length) t = b.titleLabel.text;
        if (t.length) return t;
    }
    return view.accessibilityLabel;   // 图片按钮 / 自绘控件常见通道
}

static NSHashTable<UIView *> *gFLEXingHookPendingViews = nil;
static BOOL gFLEXingHookDrainScheduled = NO;
static void FLEXingScoutDrainHookedViews(void);

/// 文字/入窗钩子命中后**不立即触发**：setText: 发生时视图通常还没入窗，
/// 命中测试 / 合成触摸 / HID 全部依赖 window，此刻必然失败——这正是旧版事件钩子
/// 形同虚设、只剩 0.3s 轮询兜底（2 秒延迟）的根本原因。延后到下一个主队列
/// runloop，届时视图层级已就绪，再跑完整触发链，才是「文字一出现就即时触发」。
static void FLEXingScoutDeferHookedView(UIView *view) {
    if (!view || !FLEXingScoutHooksActive()) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gFLEXingHookPendingViews = [NSHashTable weakObjectsHashTable]; });
    @synchronized (gFLEXingHookPendingViews) {
        [gFLEXingHookPendingViews addObject:view];
        if (gFLEXingHookDrainScheduled) return;
        gFLEXingHookDrainScheduled = YES;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        FLEXingScoutDrainHookedViews();
    });
}

/// 统一触发链：按通道族依次尝试，跳过上一轮已试过仍没让广告消失的族。
/// 返回 YES 只代表「本次发起了一次触发」，是否成功由 FLEXingScoutValidatePendingSkip 复核。
static BOOL FLEXingScoutRunSkipTriggerChain(UIView *view, UIView *target,
                                            UIWindow *window, NSString *prefix) {
    if (!view || !window) return NO;
    // 统一触发链总闸：scan. / hook. 两条入口在这里汇合，无论上游用哪个启发式
    // 选中候选，都必须在允许注入的作用域里才允许发起 target/touch/close/hid。
    if (gFLEXingLaunchSkipArmed &&
        (!FLEXingScoutInjectionScopeAllows(view, window, prefix, YES) ||
         (target && !FLEXingScoutInjectionScopeAllows(target, window,
                                                     [prefix stringByAppendingString:@"target"], NO)))) return NO;
    NSString *channel = nil;
    // 轮转选族：上一轮奏效的族之后从下一族开始，而不是永远 target→touch→close→hid
    // 固定顺序。配合冷却窗口，开屏刚出现时点空的那一族在 1 秒后还能重试；HID 的
    // 3 次进程内预算分散到整个 10 秒窗口，不会被前 1.2 秒连打同一个坐标耗光。
    for (NSInteger step = 0; step < 4 && !channel; step++) {
        NSInteger idx = (NSInteger)((gFLEXingChainCursor + step) % 4);
        NSString *family = nil;
        switch (idx) {
            case 0: {
                if (!target || FLEXingScoutChannelFamilyTried(@"target")) break;
                CGRect vr = [view convertRect:view.bounds toView:window];
                CGPoint vp = CGPointMake(CGRectGetMidX(vr), CGRectGetMidY(vr));
                if (FLEXingScoutTriggerSkipTargetAtPoint(target, vp)) family = @"target";
                break;
            }
            case 1:
                if (!FLEXingScoutChannelFamilyTried(@"touch") &&
                    FLEXingScoutSyntheticTapOnView(view, window)) family = @"touch";
                break;
            case 2:
                if (!FLEXingScoutChannelFamilyTried(@"close") &&
                    FLEXingScoutTryCloseAdObject(view)) family = @"close";
                break;
            case 3:
                if (!FLEXingScoutChannelFamilyTried(@"hid")) {
                    CGRect rect = [view convertRect:view.bounds toView:window];
                    CGPoint center = CGPointMake(CGRectGetMidX(rect), CGRectGetMidY(rect));
                    CGPoint onScreen = [window convertPoint:center toView:nil];
                    onScreen.x += window.frame.origin.x;
                    onScreen.y += window.frame.origin.y;
                    if (FLEXingScoutHIDTapAtScreenPoint(onScreen, view, window)) family = @"hid";
                }
                break;
            default: break;
        }
        if (family) {
            channel = [prefix stringByAppendingString:family];
            gFLEXingChainCursor = (idx + 1) % 4;
            FLEXingScoutMarkChannelFamilyTried(family);
        }
    }
    if (channel) {
        FLEXingScoutRegisterPendingSkip(view, channel);
        return YES;
    }
    return NO;
}

/// 2.3.84：通用的「可交互目标」判定：启用的 UIControl、挂着手势的视图，或自行实现
/// touchesBegan/Ended 的自绘控件（不绑具体 SDK / 类名）。跳过目标查找、坐标解析、
/// 几何扫描统一使用该口径，避免各通道各写一套条件导致某个 SDK 形态全漏。
static BOOL FLEXingScoutViewIsInteractiveTarget(UIView *v) {
    if (!v || ![v isKindOfClass:UIView.class] || v.hidden || v.alpha <= 0.01) return NO;
    if ([v isKindOfClass:UIControl.class] && ((UIControl *)v).enabled) return YES;
    if (v.gestureRecognizers.count > 0) return YES;
    return FLEXingScoutViewHandlesCustomTouches(v);
}

/// 2.3.84：视图子树（浅层 ≤2 / ≤36 节点）是否含显式跳过文案。用于把「类名被混淆、
/// 无 UIControl / 无手势、只实现 touchesBegan/Ended 的自绘跳过控件」识别成跳过角色，
/// 不依赖任何 SDK 专属类名。
static BOOL FLEXingScoutSubtreeHasExplicitSkipText(UIView *root) {
    if (!root) return NO;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
    NSMutableArray<NSNumber *> *depths = [NSMutableArray arrayWithObject:@0];
    NSInteger budget = 36;
    while (stack.count > 0 && budget-- > 0) {
        UIView *v = stack.lastObject; [stack removeLastObject];
        NSInteger d = depths.lastObject.integerValue; [depths removeLastObject];
        if (v != root && (v.hidden || v.alpha <= 0.01)) continue;
        NSString *t = FLEXingScoutTextFromView(v) ?: @"";
        if (t.length > 0 && FLEXingScoutTextHasExplicitSkipWord(t)) return YES;
        if (d >= 2) continue;
        for (UIView *s in v.subviews) { [stack addObject:s]; [depths addObject:@(d + 1)]; }
    }
    return NO;
}

/// OCR 文字框坐标 → 真实交互目标解析器（2.3.81）。
/// 像素文字框中心 hitTest 到的常是整屏自绘画布 / 普通文字层，真正接收点击的
/// 可能是父链上的手势容器、盖在文案上的透明 UIControl，或旁边紧贴的按钮。
/// 解析顺序：hitTest 点 → atPoint 父链（≤6 层）→ hit 父链（≤6 层）→ 向上 4 层
/// 在每层兄弟视图中找 frame 覆盖命中点（外扩 10pt）且面积最小的可交互控件。
static UIView *FLEXingScoutResolveTargetAtPoint(UIView *hit, UIWindow *window,
                                                CGPoint pointInWindow) {
    if (!window) return nil;
    UIView *atPoint = [window hitTest:pointInWindow withEvent:nil] ?: hit;
    UIView *roots[2] = { atPoint, hit };
    for (int i = 0; i < 2; i++) {
        UIView *cursor = roots[i];
        NSInteger depth = 0;
        while (cursor && depth++ < 6) {
            if ([cursor isKindOfClass:UIControl.class] && ((UIControl *)cursor).enabled) return cursor;
            if (cursor.gestureRecognizers.count > 0) return cursor;
            if (cursor == window) break;
            cursor = cursor.superview;
        }
    }
    UIView *ancestor = atPoint ?: hit;
    NSInteger up = 0;
    while (ancestor && up++ < 4) {
        UIView *best = nil;
        CGFloat bestArea = CGFLOAT_MAX;
        NSInteger checked = 0;
        for (UIView *sub in ancestor.subviews) {
            if (++checked > 80) break;
            if (sub == hit || sub == atPoint) continue;
            if (sub.hidden || sub.alpha <= 0.01 || sub.window != window) continue;
            CGRect fr = [sub convertRect:sub.bounds toView:window];
            if (CGRectIsEmpty(fr)) continue;
            CGRect expanded = CGRectInset(fr, -10.0, -10.0);
            if (!CGRectContainsPoint(expanded, pointInWindow)) continue;
            UIView *t = FLEXingScoutViewIsInteractiveTarget(sub) ? sub : nil;
            if (!t) continue;
            CGFloat area = fr.size.width * fr.size.height;
            if (area > 0 && area < bestArea) { bestArea = area; best = t; }
        }
        if (best) return best;
        if (ancestor == window) break;
        ancestor = ancestor.superview;
    }
    // 2.3.83 第三层：整窗子树几何扫描。部分开屏窗口（QMAd.YYSplashWindow）重写了
    // hitTest:withEvent:，OCR 文字框中心 hitTest 可能落在整屏画布而不是真正的跳过
    // 控件上；这里按「frame 包含坐标 + 可交互 / 自绘触摸处理」找面积最小的那个。
    UIView *best = nil;
    CGFloat bestArea = CGFLOAT_MAX;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:window];
    NSMutableArray<NSNumber *> *depths = [NSMutableArray arrayWithObject:@0];
    NSInteger budget = 1200;
    while (stack.count > 0 && budget-- > 0) {
        UIView *v = stack.lastObject; [stack removeLastObject];
        NSInteger d = depths.lastObject.integerValue; [depths removeLastObject];
        if (v != window && !v.hidden && v.alpha > 0.01 && v.window == window) {
            if (FLEXingScoutViewIsInteractiveTarget(v)) {
                CGRect fr = [v convertRect:v.bounds toView:window];
                if (!CGRectIsEmpty(fr) && CGRectContainsPoint(fr, pointInWindow)) {
                    CGFloat area = fr.size.width * fr.size.height;
                    if (area > 0 && area < bestArea) { bestArea = area; best = v; }
                }
            }
        }
        if (d >= 24) continue;
        for (UIView *s in v.subviews) { [stack addObject:s]; [depths addObject:@(d + 1)]; }
    }
    return best;
}

/// OCR 命中点专用触发链：坐标来自像素文字框中心，必须按坐标投触摸 / HID。
/// 旧实现把 OCR 点 hitTest 出的视图当普通候选交给 RunSkipTriggerChain，合成触摸与
/// HID 都落在「hitView 中心」——自绘开屏的 hitView 常是整屏画布，中心是广告主体，
/// 等于没点；1.6.7 原本按 OCR 坐标投 HID 的兜底在改成统一触发链时被丢掉了。
/// 通道顺序：命中点处可交互控件 target → 坐标合成触摸 → 关闭方法对象 → 坐标 HID。
static BOOL FLEXingScoutRunSkipTriggerChainAtPoint(UIView *hit, CGPoint pointInWindow,
                                                   UIWindow *window, NSString *prefix) {
    if (!hit || !window) return NO;
    UIView *atPoint = [window hitTest:pointInWindow withEvent:nil] ?: hit;
    // OCR 坐标通道同样过总闸：像素识别可能把首页业务文字误读成「跳过」，
    // 命中视图与坐标实际落点都不能是主窗口首页控件。
    if (gFLEXingLaunchSkipArmed) {
        if (!FLEXingScoutInjectionScopeAllows(hit, window, prefix, YES) ||
            !FLEXingScoutInjectionScopeAllows(atPoint, window,
                                             [prefix stringByAppendingString:@"point"], NO)) return NO;
    }
    // 2.3.81：文字框中心 → 真实交互目标（父链 / 透明覆盖控件 / 邻近按钮）。
    UIView *resolvedTarget = FLEXingScoutResolveTargetAtPoint(hit, window, pointInWindow);
    if (resolvedTarget && gFLEXingLaunchSkipArmed &&
        !FLEXingScoutInjectionScopeAllows(resolvedTarget, window,
                                          [prefix stringByAppendingString:@"target"], NO)) {
        resolvedTarget = nil;
    }
    FLEXingTraceLaunch(@"adskip.ocr.target",
        [NSString stringWithFormat:@"hit=%@ at=%@ target=%@ @%.0f,%.0f",
         NSStringFromClass(hit.class) ?: @"?", NSStringFromClass(atPoint.class) ?: @"?",
         resolvedTarget ? (NSStringFromClass(resolvedTarget.class) ?: @"?") : @"none",
         pointInWindow.x, pointInWindow.y]);
    CGPoint onScreen = FLEXingScoutScreenPointFromWindowPoint(window, pointInWindow);
    NSString *channel = nil;
    // 2.3.80：OCR 坐标通道用独立族（ocr.*）与固定顺序，不读 / 不写组件链的
    // gFLEXingChainCursor。此前两者共用游标与冷却，组件通道在广告画面正中打空一次
    // 后，OCR 的坐标触摸/HID 也一起被判「本轮已试过」，像素兜底形同虚设。
    for (NSInteger idx = 0; idx < 4 && !channel; idx++) {
        NSString *family = nil;
        switch (idx) {
            case 0: {
                if (!FLEXingScoutChannelFamilyTried(@"ocr.target") && resolvedTarget &&
                    FLEXingScoutTriggerSkipTargetAtPoint(resolvedTarget, pointInWindow))
                    family = @"target";
                break;
            }
            case 1: {
                // 2.3.84：坐标解析出的真实交互目标优先于 hitTest 命中（后者可能
                // 被广告窗口重写落到整屏画布上）。
                UIView *touchTarget = resolvedTarget ?: hit;
                if (!FLEXingScoutChannelFamilyTried(@"ocr.touch") &&
                    FLEXingScoutDirectTouchesOnView(touchTarget, pointInWindow)) family = @"touch";
                break;
            }
            case 2:
                if (!FLEXingScoutChannelFamilyTried(@"ocr.close") &&
                    (FLEXingScoutTryCloseAdObject(hit) ||
                     (resolvedTarget && resolvedTarget != hit &&
                      FLEXingScoutTryCloseAdObject(resolvedTarget)))) family = @"close";
                break;
            case 3:
                if (!FLEXingScoutChannelFamilyTried(@"ocr.hid") &&
                    FLEXingScoutHIDTapAtScreenPoint(onScreen, resolvedTarget ?: hit, window))
                    family = @"hid";
                break;
            default: break;
        }
        if (family) {
            channel = [prefix stringByAppendingString:family];
            FLEXingScoutMarkChannelFamilyTried([@"ocr." stringByAppendingString:family]);
        }
    }
    if (!channel) {
        FLEXingTraceLaunch(@"adskip.ocr.failureStage", @"ACTION_FAILED:no-channel-accepted");
        return NO;
    }
    if (!FLEXingScoutRegisterPendingSkip(hit, channel)) {
        FLEXingTraceLaunch(@"adskip.ocr.failureStage", @"ACTION_FAILED:pending-register-rejected");
        return NO;
    }
    // OCR 通道的学习点必须是 OCR 命中的文字坐标：hitView 中心是整屏画布中心，
    // 写进去下次抢跑就会点在广告画面正中间。
    FLEXingScoutSetPendingScreenPoint(onScreen);
    FLEXingTraceLaunch(@"adskip.ocr.dispatch",
        [NSString stringWithFormat:@"channel=%@ target=%@ hit=%@",
         channel, resolvedTarget ? (NSStringFromClass(resolvedTarget.class) ?: @"?") : @"none",
         NSStringFromClass(hit.class) ?: @"?"]);
    return YES;
}

/// 2.3.80：像素 OCR 的独立兜底执行权。
/// 旧结构里 runOCR 定义在窗口循环内、且排在直达通道之后：直达通道一登记 pending
/// 就 `triggered = YES; break`，整轮 OCR / 组件通道都不再执行；OCR 触发链又与组件
/// 链共用族冷却，被前面打空的一击连带锁死。所谓「OCR + 坐标记忆抢跑兜底」因此
/// 几乎没有真正跑过的机会。这里在每轮窗口循环结束后给像素 OCR 一次独立机会，
/// 不受 triggered / 直达通道 break 影响；仍严格限定在「备用跳过已武装 + 注入总闸
/// 放行的开屏窗口」内，并带独立节奏与 pending 间隔，不会在首页乱点。
static BOOL FLEXingScoutRunOCRFallbackPass(NSArray<UIWindow *> *windows) {
    if (!gFLEXingLaunchSkipArmed || gFLEXingLaunchSkipFired) return NO;
    static NSTimeInterval lastPassAt = -10.0;
    static NSTimeInterval lastPassFireAt = -10.0;
    NSTimeInterval now = FLEXingProcessElapsedSinceLaunch();
    if (now - lastPassAt < 0.28) return NO;
    // 只用「自己上次发起触发」留出效果等待期，不看全局 pending：直达通道 / 组件
    // 通道常常每轮都登记 pending（且未必生效），若按全局 pending 判等待期，
    // 这个像素兜底又会被其它通道无限期挤掉。0.10s 只防同一帧双发。
    if (now - lastPassFireAt < 0.60) return NO;
    if (now - gFLEXingPendingLastRegisterAt < 0.10) {
        FLEXingTraceLaunch(@"adskip.fallback.skip", @"同帧已有触发，不叠加像素通道");
        return NO;
    }
    lastPassAt = now;
    for (UIWindow *w in windows ?: @[]) {
        if (![w isKindOfClass:UIWindow.class] || w.hidden || w.alpha <= 0.01) continue;
        if (FLEXingScoutIsSystemOverlayWindow(w)) continue;
        // 与总闸同口径：独立开屏广告窗口，或主窗口里已确认的整屏开屏容器。
        if (!FLEXingScoutIsLaunchAdWindow(w) && !FLEXingScoutVisibleSplashOverlay(w)) {
            FLEXingTraceLaunch(@"adskip.fallback.guard",
                [NSString stringWithFormat:@"noSplash %@", NSStringFromClass(w.class) ?: @"?"]);
            continue;
        }
        if (!FLEXingScoutInjectionScopeAllows(w, w, @"ocrfb.window", NO)) continue;
        CGPoint p = CGPointZero;
        if (!FLEXingScoutOCRSkipPointInWindow(w, &p)) continue;
        UIView *hit = [w hitTest:p withEvent:nil] ?: w;
        UIView *overlay = FLEXingScoutVisibleSplashOverlay(w);
        if (overlay && !(hit == overlay || [hit isDescendantOfView:overlay])) {
            FLEXingTraceLaunch(@"adskip.fallback.guard", @"OCR 坐标落在开屏容器之外");
            continue;
        }
        FLEXingTraceLaunch(@"adskip.fallback.ocr.hit",
            [NSString stringWithFormat:@"%@ @%.0f,%.0f hit=%@",
             NSStringFromClass(w.class) ?: @"?", p.x, p.y,
             NSStringFromClass(hit.class) ?: @"?"]);
        if (FLEXingScoutRunSkipTriggerChainAtPoint(hit, p, w, @"ocrfb.")) {
            lastPassFireAt = now;
            return YES;
        }
    }
    return NO;
}

/// 事件钩子命中视图是否处在开屏广告上下文里：提升层级 / 广告类窗口、开屏类窗口或
/// 顶层 VC，或命中视图自身 / 父链（≤6 层）挂着广告 / 开屏类。首页 / 新手引导里的
/// 「跳过」文字不在开屏上下文，事件钩子绝不能点，否则会提前消耗掉唯一一次确认。
static BOOL FLEXingScoutHookViewHasSplashContext(UIView *view, UIWindow *window) {
    if (!view || !window) return NO;
    // 2.3.86：提升层级窗口也必须是全屏才算开屏窗口（见 WindowCoversScreen）。
    if (FLEXingScoutIsLaunchAdWindow(window)) return YES;
    NSString *wcls = NSStringFromClass(window.class) ?: @"";
    if (FLEXingScoutIsAdRelatedClassName(wcls) ||
        FLEXingLaunchAdTerminatorClassLooksLaunch(wcls)) return YES;
    UIViewController *top = FLEXingScoutTopViewController(window.rootViewController);
    if (top) {
        NSString *tc = NSStringFromClass(top.class) ?: @"";
        if (FLEXingScoutIsAdRelatedClassName(tc) ||
            FLEXingLaunchAdTerminatorClassLooksLaunch(tc)) return YES;
    }
    UIView *cursor = view;
    NSInteger depth = 0;
    while (cursor && depth++ < 6) {
        NSString *c = NSStringFromClass(cursor.class) ?: @"";
        if (FLEXingScoutIsAdRelatedClassName(c) ||
            FLEXingLaunchAdTerminatorClassLooksLaunch(c)) return YES;
        cursor = cursor.superview;
    }
    return FLEXingScoutHasLaunchAdContext();
}

/// 延迟队列消费：视图已入窗，重读全通道文本并跑触发链。
static BOOL FLEXingScoutTrySkipHookedViewNow(UIView *view, NSString *text) {
    if (!FLEXingScoutHooksActive() || !view || !view.window || text.length == 0) return NO;
    // 规则已经处置开屏：事件钩子不再叠加点击，交给下一次定时轮次收尾。
    if (FLEXingLaunchAdTerminatorRuleHasHandledLaunchAd()) return NO;
    if (view.hidden || view.alpha <= 0.01) return NO;
    NSString *cls = NSStringFromClass(view.class) ?: @"";
    if ([cls hasPrefix:@"FLEX"]) return NO;
    UIWindow *window = view.window;
    // 不在开屏上下文里的「跳过」不触发（例如首页/引导层的同名文字）。
    if (!FLEXingScoutHookViewHasSplashContext(view, window)) return NO;
    BOOL corner = FLEXingScoutIsSkipCornerView(view, window);
    // 事件钩子以严格跳过词为主，避免误触普通弹窗；右上角几何可放宽到关闭词/符号。
    // 主窗口（与首页共存）不认 ">>" 弱符号：首页业务箭头不该触发合成点击。
    BOOL skipWord = FLEXingScoutIsDedicatedLaunchAdWindow(window)
        ? FLEXingScoutTextContainsAdSkipWord(text)
        : FLEXingScoutTextHasExplicitSkipWord(text);
    if (!skipWord && !(corner && FLEXingScoutTextMatchesAdSkip(text, YES))) return NO;
    if (gFLEXingLaunchSkipFired) {
        // 2.3.86：已成功跳过一次后，同一次冷启动里又出现新的开屏（多套启动广告 /
        // 先占位跳过、后 SDK 开屏）。此前 fired 后钩子立即失效，第二套开屏只能等
        // 倒计时结束。这里只在该控件仍是严格跳过词、仍处于开屏上下文且通过注入
        // 总闸（独立全屏开屏窗口 / 主窗口里确认的整屏开屏容器）时，才重新武装
        // pending 周期；正常首页没有确认开屏容器，总闸直接拒绝，不会乱点。
        if (!skipWord ||
            !FLEXingScoutInjectionScopeAllows(view, window, @"hook.rearm", YES)) return NO;
        gFLEXingLaunchSkipFired = NO;
        FLEXingScoutResetPendingCycle();
        FLEXingTraceLaunch(@"adskip.rearm",
            [NSString stringWithFormat:@"cls=%@ text=%@", cls, text]);
    } else {
        // 已确认广告消失、正在等 0.5 秒稳定复核：不再叠加触发。
        if (gFLEXingPendingGoneSince > 0) return NO;
        // 刚触发过（< 0.28s）：等上一击的退场动画 / 回调落定，别在动画上重复点。
        if (FLEXingScoutPendingGraceActive()) return NO;
    }

    // 同一帧内可能连续设置文字（倒计时刷新），限流到 20Hz。
    // 这里只取单调时钟的「差值」，systemUptime 作差值是正确的，无需换基准。
    static NSTimeInterval lastAttempt = 0;
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (now - lastAttempt < 0.05) return NO;
    lastAttempt = now;

    UIView *target = FLEXingScoutSkipTarget(view, window);
    if (!target) target = FLEXingScoutInteractiveTargetAtText(view, window);
    FLEXingTraceLaunch(@"adskip.hooktext",
        [NSString stringWithFormat:@"cls=%@ text=%@ target=%@ corner=%@",
         cls, text, target ? NSStringFromClass(target.class) : @"none",
         corner ? @"YES" : @"NO"]);
    return FLEXingScoutRunSkipTriggerChain(view, target, window, @"hook.");
}

static void FLEXingScoutDrainHookedViews(void) {
    NSArray<UIView *> *views;
    @synchronized (gFLEXingHookPendingViews) {
        views = [gFLEXingHookPendingViews allObjects] ?: @[];
        [gFLEXingHookPendingViews removeAllObjects];
        gFLEXingHookDrainScheduled = NO;
    }
    for (UIView *view in views) {
        if (!FLEXingScoutHooksActive()) break;
        if (!view.window) continue;   // 仍未入窗：交给 0.3s 定时扫描兜底
        NSString *text = FLEXingScoutTextFromView(view);
        if (text.length > 0) FLEXingScoutTrySkipHookedViewNow(view, text);
    }
}

static void FLEXingScoutHookedLabelSetText(id self, SEL cmd, id text) {
    if (gOrigLabelSetText) ((void (*)(id, SEL, id))gOrigLabelSetText)(self, cmd, text);
    if (!gFLEXingLaunchSkipArmed) return;
    if ([text isKindOfClass:NSString.class] &&
        FLEXingScoutTextContainsAdSkipWord((NSString *)text)) {
        FLEXingScoutDeferHookedView((UIView *)self);
    }
}

static void FLEXingScoutHookedLabelSetAttributedText(id self, SEL cmd, id text) {
    if (gOrigLabelSetAttributedText)
        ((void (*)(id, SEL, id))gOrigLabelSetAttributedText)(self, cmd, text);
    if (!gFLEXingLaunchSkipArmed) return;
    if ([text isKindOfClass:NSAttributedString.class] &&
        FLEXingScoutTextContainsAdSkipWord(((NSAttributedString *)text).string)) {
        FLEXingScoutDeferHookedView((UIView *)self);
    }
}

static void FLEXingScoutHookedButtonSetTitle(id self, SEL cmd, id title, NSUInteger state) {
    if (gOrigButtonSetTitle)
        ((void (*)(id, SEL, id, NSUInteger))gOrigButtonSetTitle)(self, cmd, title, state);
    if (!gFLEXingLaunchSkipArmed) return;
    if ([title isKindOfClass:NSString.class] &&
        FLEXingScoutTextContainsAdSkipWord((NSString *)title)) {
        FLEXingScoutDeferHookedView((UIView *)self);
    }
}

static void FLEXingScoutHookedButtonSetAttributedTitle(id self, SEL cmd, id title, NSUInteger state) {
    if (gOrigButtonSetAttributedTitle)
        ((void (*)(id, SEL, id, NSUInteger))gOrigButtonSetAttributedTitle)(self, cmd, title, state);
    if (!gFLEXingLaunchSkipArmed) return;
    if ([title isKindOfClass:NSAttributedString.class] &&
        FLEXingScoutTextContainsAdSkipWord(((NSAttributedString *)title).string)) {
        FLEXingScoutDeferHookedView((UIView *)self);
    }
}

/// 2.3.85：开屏窗口 / 视图「入窗」事件驱动的快速抢跳。
/// 启动广告常在 App 启动后 0.2~0.8s 才创建并挂到窗口上；此前无论记忆抢跑还是
/// 定时扫描都只挂在固定时间点（0.12s 与 0.3s 网格），恰好错过就要等下一拍，
/// 表现就是「固定跳过按钮也要 0.3~0.5s 广告可见后才消失」。
/// 这里在属于独立开屏窗口的视图入窗时（合并到下一主队列回合、限流 0.10s）：
/// 先试记忆抢跑（零识别成本，固定按钮一出现就点），没有记忆或未命中再补一次
/// 常规扫描。只在独立开屏窗口里触发；主窗口首页构建热路径一次判定即返回。
/// 所有实际点击仍走注入总闸，重复/误触风险与原通道一致。
static void FLEXingScoutNotifyLaunchAdUIChanged(UIView *view) {
    if (!gFLEXingLaunchSkipArmed || gFLEXingLaunchSkipFired) return;
    if (![view isKindOfClass:UIView.class] || !view.window) return;
    NSTimeInterval elapsed = FLEXingProcessElapsedSinceLaunch() - gFLEXingLaunchSkipArmedAt;
    if (elapsed < 0 || elapsed > 6.0) return;
    // 只认独立开屏广告窗口（提升层级 / 广告或开屏类名 / 开屏顶层 VC），
    // 首页普通视图入窗时这里毫秒级返回，不会拖慢启动。
    if (!FLEXingScoutWindowLooksLikeLaunchWindowCheap(view.window)) return;
    static BOOL sweepScheduled = NO;
    static NSTimeInterval lastSweepAt = -10.0;
    if (sweepScheduled) return;
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (now - lastSweepAt < 0.10) return;
    sweepScheduled = YES;
    lastSweepAt = now;
    dispatch_async(dispatch_get_main_queue(), ^{
        sweepScheduled = NO;
        if (!gFLEXingLaunchSkipArmed || gFLEXingLaunchSkipFired) return;
        if (gFLEXingPendingChannel.length > 0) return;   // 已有待验证的一击，不重复点
        // 记忆抢跑优先：固定跳过按钮的 App 在开屏窗口/跳过控件入窗的下一回合就点下去。
        if (FLEXingScoutTryLearnedSkipTap()) return;
        if (FLEXingScoutTrySkipVisibleLaunchAd()) {
            // 2.3.86：不在这里立即 disarm；钩子保持到 watcher 基准轮 / 硬上限，
            // 以便同一冷启动里后续再出现的开屏能通过 hook.rearm 被处理。
            FLEXingScoutMarkLaunchSkipFired();
            FLEXingTraceLaunch(@"adskip.hook.sweep", @"event-driven skip confirmed");
        }
    });
}

static void FLEXingScoutHookedDidMoveToWindow(id self, SEL cmd) {
    if (gOrigDidMoveToWindow) ((void (*)(id, SEL))gOrigDidMoveToWindow)(self, cmd);
    if (!gFLEXingLaunchSkipArmed) return;
    UIView *view = (UIView *)self;
    if (!view.window) return;
    NSString *cls = NSStringFromClass(view.class) ?: @"";
    if ([cls hasPrefix:@"FLEX"]) return;
    // 2026-12-07 补：去掉「类名含 skip/广告词」门禁。真正写「跳过」的通常是
    // 普通 UILabel/UIButton 子类，旧门禁把事件钩子 100% 挡掉了（只剩定时扫描）。
    // 改用廉价文本判定，容器无文字时自然跳过，成本可控。
    NSString *text = FLEXingScoutCheapSkipText(view);
    if (text.length > 0 && FLEXingScoutTextContainsAdSkipWord(text)) {
        FLEXingScoutDeferHookedView(view);
    }
    // 2.3.85：开屏窗口 / 跳过控件入窗即触发快速抢跳，不等 0.3s 扫描轮次。
    FLEXingScoutNotifyLaunchAdUIChanged(view);
}

/// 用 libobjc 的 method_setImplementation 安装，不依赖 libsubstrate 的
/// MSHookMessageEx 弱符号：roothide/ellekit 下该符号可能解析为 NULL，旧版在
/// dispatch_once 里 `if (MSHookMessageEx == NULL) return;` 会静默跳过且 once
/// 已消耗，钩子永远装不上——这是「事件钩子完全没运行」的头号嫌疑。
static void FLEXingScoutInstallLaunchSkipHooks(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSInteger installed = 0;
        Method m = NULL;
#define FLEXING_SWIZZLE(cls, sel, hook, orig) do { \
    m = class_getInstanceMethod((cls), (sel)); \
    if (m) { (orig) = method_setImplementation(m, (IMP)(hook)); \
             if ((orig)) installed++; } \
} while (0)
        FLEXING_SWIZZLE(UILabel.class, @selector(setText:),
                        FLEXingScoutHookedLabelSetText, gOrigLabelSetText);
        FLEXING_SWIZZLE(UILabel.class, @selector(setAttributedText:),
                        FLEXingScoutHookedLabelSetAttributedText, gOrigLabelSetAttributedText);
        FLEXING_SWIZZLE(UIButton.class, @selector(setTitle:forState:),
                        FLEXingScoutHookedButtonSetTitle, gOrigButtonSetTitle);
        FLEXING_SWIZZLE(UIButton.class, @selector(setAttributedTitle:forState:),
                        FLEXingScoutHookedButtonSetAttributedTitle, gOrigButtonSetAttributedTitle);
        FLEXING_SWIZZLE(UIView.class, @selector(didMoveToWindow),
                        FLEXingScoutHookedDidMoveToWindow, gOrigDidMoveToWindow);
#undef FLEXING_SWIZZLE
        FLEXingTraceLaunch(@"adskip.hooks.installed",
            [NSString stringWithFormat:@"count=%ld setText=%@ attrText=%@ setTitle=%@ attrTitle=%@ didMove=%@",
             (long)installed,
             gOrigLabelSetText ? @"YES" : @"NO",
             gOrigLabelSetAttributedText ? @"YES" : @"NO",
             gOrigButtonSetTitle ? @"YES" : @"NO",
             gOrigButtonSetAttributedTitle ? @"YES" : @"NO",
             gOrigDidMoveToWindow ? @"YES" : @"NO"]);
    });
}

void FLEXingScoutArmLaunchSkipHooks(void) {
    FLEXingScoutInstallLaunchSkipHooks();
    // S2：同一窗口内记录开屏相关的重复定时器（窗口结束随 Disarm 还原）。
    FLEXingLaunchAdTerminatorArmTimerCapture();
    gFLEXingLaunchSkipArmedAt = FLEXingProcessElapsedSinceLaunch();
    gFLEXingLaunchSkipArmed = YES;
    FLEXingTraceLaunch(@"adskip.hooks.armed",
        [NSString stringWithFormat:@"at=%.2f", gFLEXingLaunchSkipArmedAt]);
}

void FLEXingScoutDisarmLaunchSkipHooks(void) {
    if (!gFLEXingLaunchSkipArmed) return;   // 幂等：watcher 多个退出点都会调用，只收尾一次
    gFLEXingLaunchSkipArmed = NO;
    // 10 秒窗口结束就还原 IMP：不能让 5 个 UIKit 高频方法在 App 整个生命周期里
    // 每次调用都多绕一层 hook。只在「当前 IMP 仍是我们装的那个」时还原，
    // 避免覆盖其它 tweak / App 后续对同名方法的二次 swizzle。
#define FLEXING_RESTORE(cls, sel, hook, orig) do { \
    Method m = class_getInstanceMethod((cls), (sel)); \
    if (m && (orig) && method_getImplementation(m) == (IMP)(hook)) \
        method_setImplementation(m, (orig)); \
} while (0)
    FLEXING_RESTORE(UILabel.class, @selector(setText:),
                    FLEXingScoutHookedLabelSetText, gOrigLabelSetText);
    FLEXING_RESTORE(UILabel.class, @selector(setAttributedText:),
                    FLEXingScoutHookedLabelSetAttributedText, gOrigLabelSetAttributedText);
    FLEXING_RESTORE(UIButton.class, @selector(setTitle:forState:),
                    FLEXingScoutHookedButtonSetTitle, gOrigButtonSetTitle);
    FLEXING_RESTORE(UIButton.class, @selector(setAttributedTitle:forState:),
                    FLEXingScoutHookedButtonSetAttributedTitle, gOrigButtonSetAttributedTitle);
    FLEXING_RESTORE(UIView.class, @selector(didMoveToWindow),
                    FLEXingScoutHookedDidMoveToWindow, gOrigDidMoveToWindow);
#undef FLEXING_RESTORE
    FLEXingLaunchAdTerminatorDisarmTimerCapture();
    FLEXingTraceLaunch(@"adskip.hooks.disarmed", @"restored=YES");
}

#pragma mark - 冷启动备用跳过（一次性、有界）

/// 窗口里是否有正在拖动 / 减速 / 按住跟踪的滚动容器。
/// 合成触摸与 HID 都是「按坐标点」，一旦落进正在滚动的列表，点中的是随滚动位移的
/// 任意控件（信息流广告的关闭按钮、卡片、视频封面……）。宿主被我们点出来的跳转 /
/// 释放会把主线程带崩（1.7.40 中国移动首页下滑闪退就是这条把关闭按钮点进了信息流）。
/// 真实开屏按钮不会处在滚动状态，所以滚动中一律不注入，等滚动停下后的下一轮再做。
static BOOL FLEXingScoutWindowIsScrolling(UIWindow *window) {
    if (!window) return NO;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:window];
    NSInteger budget = 240;
    while (stack.count > 0 && budget-- > 0) {
        UIView *view = stack.lastObject;
        [stack removeLastObject];
        if ([view isKindOfClass:UIScrollView.class]) {
            UIScrollView *scroll = (UIScrollView *)view;
            if (scroll.isDragging || scroll.isDecelerating || scroll.isTracking) return YES;
        }
        for (UIView *subview in view.subviews) [stack addObject:subview];
    }
    return NO;
}

#pragma mark - 开屏直达通道（跳过计时视图 / 开屏包装对象的结束入口）

/// 同一个跳过视图 / 包装对象两次直达调用之间的最小间隔（秒）。
static const NSTimeInterval kFLEXingDirectCooldownSeconds = 0.9;
/// 进程内直达调用总次数上限（一次冷启动）。跳过视图 / timerEnd 本身是幂等的，
/// 但「提前调用可能因为内部状态未就绪而不生效」，所以冷却后允许重试，同时封顶。
static const NSInteger kFLEXingDirectCallCap = 24;
static NSInteger gFLEXingDirectCallCount = 0;

static NSMapTable *FLEXingScoutDirectLastAtTable(void) {
    static NSMapTable *table;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ table = [NSMapTable weakToStrongObjectsMapTable]; });
    return table;
}

static BOOL FLEXingScoutDirectCooldownActive(id obj, NSTimeInterval now) {
    NSNumber *last = obj ? [FLEXingScoutDirectLastAtTable() objectForKey:obj] : nil;
    return last != nil && (now - last.doubleValue) < kFLEXingDirectCooldownSeconds;
}

static void FLEXingScoutMarkDirectAttempt(id obj, NSTimeInterval now) {
    if (obj) [FLEXingScoutDirectLastAtTable() setObject:@(now) forKey:obj];
}

/// 运行时基础类：沿父类链找方法时遇到它们就停（不碰 UIKit / Foundation 自身方法）。
static BOOL FLEXingScoutClassIsRuntimeBase(Class cls) {
    if (!cls) return YES;
    if (cls == NSObject.class || cls == UIView.class || cls == UIResponder.class ||
        cls == UIControl.class || cls == UIButton.class || cls == UILabel.class ||
        cls == UIWindow.class || cls == UIApplication.class) return YES;
    return NO;
}

/// 沿继承链（≤5 层、遇运行时基础类停）按 names 的先后优先级找**零参**方法。
/// 只遍历 class_copyMethodList，不触发消息转发，也不调用 class_getInstanceMethod。
static Method FLEXingScoutFindZeroArgMethod(Class cls, NSArray<NSString *> *names) {
    if (!cls || names.count == 0) return NULL;
    NSMutableDictionary<NSString *, NSValue *> *found = [NSMutableDictionary dictionary];
    NSInteger guard = 0;
    while (cls && guard++ < 5 && !FLEXingScoutClassIsRuntimeBase(cls)) {
        unsigned int count = 0;
        Method *methods = class_copyMethodList(cls, &count);
        for (unsigned int i = 0; i < count; i++) {
            NSString *m = NSStringFromSelector(method_getName(methods[i])) ?: @"";
            if (![names containsObject:m] || found[m] != nil) continue;
            if (method_getNumberOfArguments(methods[i]) != 2) continue;  // self + _cmd
            found[m] = [NSValue valueWithPointer:methods[i]];
        }
        free(methods);
        cls = class_getSuperclass(cls);
    }
    for (NSString *name in names) {
        NSValue *v = found[name];
        if (v) return (Method)v.pointerValue;
    }
    return NULL;
}

/// 沿继承链找恰好 1 个参数、名字精确匹配的方法（如 skipClickWithTime:）。
static Method FLEXingScoutFindOneArgMethod(Class cls, NSString *name) {
    if (!cls || name.length == 0) return NULL;
    NSInteger guard = 0;
    while (cls && guard++ < 5 && !FLEXingScoutClassIsRuntimeBase(cls)) {
        unsigned int count = 0;
        Method *methods = class_copyMethodList(cls, &count);
        Method hit = NULL;
        for (unsigned int i = 0; i < count; i++) {
            if (method_getNumberOfArguments(methods[i]) != 3) continue;  // self + _cmd + 1
            if (![NSStringFromSelector(method_getName(methods[i])) isEqualToString:name]) continue;
            hit = methods[i];
            break;
        }
        free(methods);
        if (hit) return hit;
        cls = class_getSuperclass(cls);
    }
    return NULL;
}

static BOOL FLEXingScoutInvokeZeroArg(id obj, SEL sel) {
    if (!obj || !sel) return NO;
    @try {
        ((void (*)(id, SEL))objc_msgSend)(obj, sel);
        return YES;
    } @catch (__unused NSException *e) { return NO; }
}

/// 跳过 / 关闭入口类名（跳过计时视图、跳过按钮、关闭按钮等）。类名含业务词
/// （列表 / Cell / 信息流 / 阅读器）的即使带 skip 也不算，避免误伤首页控件。
static BOOL FLEXingScoutLooksLikeSkipEntryClass(NSString *className) {
    NSString *lower = className.lowercaseString ?: @"";
    if (lower.length == 0) return NO;
    for (NSString *t in @[@"skiptimer", @"skipbutton", @"skipbtn", @"skipview", @"skipbar",
                          @"splashskip", @"adskip", @"closeicon", @"adclose", @"closebutton",
                          @"closeview"]) {
        if ([lower containsString:t]) return YES;
    }
    if ([lower containsString:@"skip"]) {
        for (NSString *bad in @[@"list", @"cell", @"feed", @"reader", @"chapter", @"search"]) {
            if ([lower containsString:bad]) return NO;
        }
        return YES;
    }
    return NO;
}

/// 跳过角色视图允许直接调用的零参方法（按优先级）。
static NSArray<NSString *> *FLEXingScoutDirectSkipSelectors(void) {
    static NSArray<NSString *> *list;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        list = @[@"tapSkip", @"skip", @"skipAd", @"skipSplash", @"skipAdView",
                 @"closeAd", @"closeSplash", @"closeAdView", @"close", @"dismiss",
                 @"dismissAd", @"dismissSplash", @"onSkipClick", @"skipClick",
                 @"clickSkip", @"tapClose"];
    });
    return list;
}

/// 2.3.86：选择器名是否是属性 / ivar 的 getter（而不是动作方法）。
/// 沿继承链查同名 property 与 `_name` ivar；命中即视为 getter。
static BOOL FLEXingScoutSelectorLooksLikeGetter(Class cls, NSString *name) {
    if (!cls || name.length == 0) return NO;
    const char *sel = name.UTF8String;
    if (!sel) return NO;
    NSString *ivarName = [@"_" stringByAppendingString:name];
    const char *iv = ivarName.UTF8String;
    Class c = cls;
    NSInteger guard = 0;
    while (c && guard++ < 6 && !FLEXingScoutClassIsRuntimeBase(c)) {
        unsigned int pc = 0;
        objc_property_t *props = class_copyPropertyList(c, &pc);
        for (unsigned int i = 0; i < pc; i++) {
            const char *pn = property_getName(props[i]);
            if (pn && strcmp(pn, sel) == 0) { free(props); return YES; }
        }
        if (props) free(props);
        unsigned int ic = 0;
        Ivar *ivars = class_copyIvarList(c, &ic);
        for (unsigned int i = 0; i < ic; i++) {
            const char *in = ivar_getName(ivars[i]);
            if (in && iv && strcmp(in, iv) == 0) { free(ivars); return YES; }
        }
        if (ivars) free(ivars);
        c = class_getSuperclass(c);
    }
    return NO;
}

/// 第三方 SDK 的跳过 / 结束入口名字不固定：优量汇 GDTSplashSkipView 之类的自绘控件
/// 既不叫 tapSkip 也不在固定白名单里。在「已确认的开屏窗口 / 整屏开屏容器」作用域内，
/// 允许按方法名启发式补找零参的 skip / close / dismiss / end 方法。只沿继承链用
/// class_copyMethodList（绝不触发消息转发），排除 setter、私有方法、结构体返回和
/// 生命周期 / 代理 / 布局 / 动画词，调用侧仍有注入总闸、冷却与进程内次数上限。
/// mode 0 = 仅零参；mode 1 = 仅 1 个对象参数（第三方 SDK 的点击 handler 常是
/// -onSkipTapped:(id)sender / -handleSkipGesture:(UIGestureRecognizer *)g，
/// 旧实现一律要求零参，把真实入口全过滤掉了）。
/// 2.3.86：只接受 void 返回且不是属性 getter 的方法——`skipText` / `skipString` /
/// `skipButton` 这类名字含 skip 的 getter 曾被当成跳过入口调用，直达通道每次都
/// “触发成功”却毫无效果，还 break 掉整个窗口扫描，是 CSJSkipButton 这类
/// “类名/属性带 skip 的 UIButton 跳过按钮”完全点不到的直接原因之一。
static Method FLEXingScoutFindSdkSkipEntryMethodInMode(Class cls, NSInteger mode) {
    if (!cls) return NULL;
    NSArray<NSString *> *banned = FLEXingScoutBannedMethodTokens();
    NSInteger guard = 0;
    while (cls && guard++ < 5 && !FLEXingScoutClassIsRuntimeBase(cls)) {
        unsigned int count = 0;
        Method *methods = class_copyMethodList(cls, &count);
        Method best = NULL;
        for (unsigned int i = 0; i < count; i++) {
            Method m = methods[i];
            unsigned int argc = method_getNumberOfArguments(m);
            if (mode == 0 && argc != 2) continue;   // self + _cmd
            if (mode == 1 && argc != 3) continue;   // self + _cmd + 1
            if (mode == 1) {
                char at[16] = {0};
                method_getArgumentType(m, 2, at, sizeof(at));
                if (at[0] != '@' && at[0] != '#') continue;  // 只接受对象参数，sender 传视图自身
            }
            NSString *name = NSStringFromSelector(method_getName(m)) ?: @"";
            NSString *low = name.lowercaseString;
            if (low.length == 0 || [low hasPrefix:@"set"] || [low hasPrefix:@"_"]) continue;
            char ret[16] = {0};
            method_getReturnType(m, ret, sizeof(ret));
            if (ret[0] == '{' || ret[0] == '(' || ret[0] == '[') continue;  // 结构体返回 ABI 不兼容
            // 2.3.86：启发式入口必须是 void 动作方法，且不能是属性 / ivar 的 getter。
            if (ret[0] != 'v') continue;
            if (FLEXingScoutSelectorLooksLikeGetter(cls, name)) continue;
            BOOL skipLike = [low containsString:@"skip"] || [low containsString:@"close"] ||
                            [low containsString:@"dismiss"] || [low containsString:@"timerend"] ||
                            [low containsString:@"splashend"] || [low containsString:@"stopad"] ||
                            [low containsString:@"finishad"] || [low isEqualToString:@"finish"] ||
                            [low isEqualToString:@"stop"] ||
                            ((mode == 1) && ([low containsString:@"tap"] || [low containsString:@"click"]));
            if (!skipLike) continue;
            BOOL bad = NO;
            for (NSString *t in banned) {
                if ([low containsString:t]) { bad = YES; break; }
            }
            if (bad) continue;
            if (!best) best = m;
        }
        free(methods);
        if (best) return best;
        cls = class_getSuperclass(cls);
    }
    return NULL;
}

static Method FLEXingScoutFindSdkSkipEntryMethod(Class cls) {
    return FLEXingScoutFindSdkSkipEntryMethodInMode(cls, 0);
}

static Method FLEXingScoutFindSdkSenderEntryMethod(Class cls) {
    return FLEXingScoutFindSdkSkipEntryMethodInMode(cls, 1);
}

/// 按方法真实签名调用跳过入口：零参直接调，1 个对象参数时把视图自身当 sender。
/// 全程 @try；调用侧还有注入总闸、冷却与进程内次数上限。
static BOOL FLEXingScoutInvokeSdkSkipEntry(id obj, Method m) {
    if (!obj || !m) return NO;
    SEL sel = method_getName(m);
    unsigned int argc = method_getNumberOfArguments(m);
    @try {
        if (argc == 2) {
            ((void (*)(id, SEL))objc_msgSend)(obj, sel);
        } else if (argc == 3) {
            ((void (*)(id, SEL, id))objc_msgSend)(obj, sel, obj);
        } else return NO;
        return YES;
    } @catch (__unused NSException *e) { return NO; }
}

/// 从种子对象（跳过视图 / 开屏容器 / 开屏 VC / 开屏窗口）的 ivar 里找开屏包装对象
/// （如七猫 QMAd.YYBaseSplashAd 的各 adapter 子类）：它统一实现 timerEnd /
/// skipClickWithTime:，是所有广告模板跳过 / 结束的公共入口。只读对象类型 ivar，
/// 最多 5 层类、每个对象最多 64 个 ivar，全程 @try。
static id FLEXingScoutSplashWrapperFromObject(id seed, NSHashTable *visited) {
    if (!seed) return nil;
    Class cls = object_getClass(seed);
    NSInteger guard = 0;
    while (cls && guard++ < 5 && !FLEXingScoutClassIsRuntimeBase(cls)) {
        unsigned int count = 0;
        Ivar *ivars = class_copyIvarList(cls, &count);
        if (count > 64) count = 64;
        id found = nil;
        for (unsigned int i = 0; i < count && !found; i++) {
            const char *enc = ivar_getTypeEncoding(ivars[i]);
            if (!enc || enc[0] != '@' || enc[1] == '?') continue;  // 只看对象 ivar，跳过 block
            id val = nil;
            @try { val = object_getIvar(seed, ivars[i]); } @catch (__unused NSException *e) { val = nil; }
            if (!val || ![val isKindOfClass:NSObject.class]) continue;
            if (val == seed || [visited containsObject:val]) continue;
            [visited addObject:val];
            NSString *vcls = NSStringFromClass(object_getClass(val)) ?: @"";
            NSString *vlow = vcls.lowercaseString;
            BOOL launchLike = FLEXingLaunchAdTerminatorClassLooksLaunch(vcls) ||
                              [vlow containsString:@"splashad"] ||
                              [vlow containsString:@"splashloader"] ||
                              [vlow containsString:@"splashmanager"];
            if (!launchLike) continue;
            // 第三方 SDK 包装对象不实现七猫自研的 timerEnd / skipClickWithTime:，
            // 但大多有 closeAd / dismissAd / xxxSkip 之类的结束入口，一并认作包装对象。
            if ([val respondsToSelector:NSSelectorFromString(@"timerEnd")] ||
                [val respondsToSelector:NSSelectorFromString(@"skipClickWithTime:")] ||
                FLEXingScoutFindZeroArgMethod(object_getClass(val), FLEXingScoutDirectSkipSelectors()) ||
                FLEXingScoutFindSdkSkipEntryMethod(object_getClass(val))) {
                found = val;
            }
        }
        free(ivars);
        if (found) return found;
        cls = class_getSuperclass(cls);
    }
    return nil;
}

/// 调开屏包装对象的结束入口：优先 timerEnd（与倒计时归零走同一条关闭路径，
/// 自然结束一定有效）；没有才退回 skipClickWithTime:（按参数真实类型传已过毫秒数）。
static BOOL FLEXingScoutInvokeWrapperEnd(id wrapper) {
    if (!wrapper) return NO;
    Class cls = object_getClass(wrapper);
    NSString *cname = NSStringFromClass(cls) ?: @"?";
    NSMutableArray<NSString *> *wrapperNames = [NSMutableArray arrayWithObject:@"timerEnd"];
    [wrapperNames addObjectsFromArray:FLEXingScoutDirectSkipSelectors()];
    Method zm = FLEXingScoutFindZeroArgMethod(cls, wrapperNames);
    if (!zm) zm = FLEXingScoutFindSdkSkipEntryMethod(cls);
    if (!zm) zm = FLEXingScoutFindSdkSenderEntryMethod(cls);
    if (zm) {
        SEL sel = method_getName(zm);
        BOOL ok = FLEXingScoutInvokeSdkSkipEntry(wrapper, zm);
        FLEXingTraceLaunch(@"adskip.direct.wrapper",
            [NSString stringWithFormat:@"%@ -%@ ok=%@ argc=%u", cname,
             NSStringFromSelector(sel), ok ? @"YES" : @"NO",
             method_getNumberOfArguments(zm)]);
        return ok;
    }
    Method click = FLEXingScoutFindOneArgMethod(cls, @"skipClickWithTime:");
    if (!click) return NO;
    char at[8] = {0};
    method_getArgumentType(click, 2, at, sizeof(at));
    SEL sel = method_getName(click);
    BOOL ok = NO;
    @try {
        if (at[0] == 'q' || at[0] == 'Q' || at[0] == 'l' || at[0] == 'L') {
            long long ms = (long long)(FLEXingProcessElapsedSinceLaunch() * 1000.0);
            ((void (*)(id, SEL, long long))objc_msgSend)(wrapper, sel, ms);
            ok = YES;
        } else if (at[0] == 'd') {
            ((void (*)(id, SEL, double))objc_msgSend)(wrapper, sel, FLEXingProcessElapsedSinceLaunch());
            ok = YES;
        } else if (at[0] == 'f') {
            ((void (*)(id, SEL, float))objc_msgSend)(wrapper, sel, (float)FLEXingProcessElapsedSinceLaunch());
            ok = YES;
        }
    } @catch (__unused NSException *e) { ok = NO; }
    FLEXingTraceLaunch(@"adskip.direct.wrapper",
        [NSString stringWithFormat:@"%@ -%@ type=%c ok=%@", cname, NSStringFromSelector(sel),
         at[0] ? at[0] : '?', ok ? @"YES" : @"NO"]);
    return ok;
}

/// 诊断：每类窗口只记一次，把「为什么这个窗口算 / 不算开屏」写进 trace，
/// 免得再靠猜 SDK 行为去解释漏跳（优量汇连续两轮修不中就是缺这份证据）。
static void FLEXingScoutLogDirectWindow(UIWindow *window, BOOL splashWindow,
                                        BOOL launchVC, UIView *splashRoot, NSInteger skipViews) {
    static NSMutableSet<NSString *> *logged;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ logged = [NSMutableSet set]; });
    NSString *wcls = NSStringFromClass(window.class) ?: @"?";
    NSString *key = [NSString stringWithFormat:@"%@|%.0f|%d", wcls, window.windowLevel, splashWindow];
    @synchronized (logged) {
        if ([logged containsObject:key]) return;
        [logged addObject:key];
    }
    FLEXingTraceLaunch(@"adskip.direct.window",
        [NSString stringWithFormat:@"%@ level=%.0f splash=%d launchVC=%d adWindow=%d root=%@ skipViews=%ld",
         wcls, window.windowLevel, splashWindow, launchVC,
         FLEXingScoutIsLaunchAdWindow(window),
         splashRoot ? (NSStringFromClass(splashRoot.class) ?: @"?") : @"none",
         (long)skipViews]);
}

/// 诊断：每类跳过视图只记一次真实方法清单（含参数个数），下一次抓 trace 就能直接
/// 看到第三方 SDK 的跳过入口叫什么、是不是带 sender，而不是继续猜 selector 白名单。
static void FLEXingScoutLogSkipViewMethods(UIView *v) {
    static NSMutableSet<NSString *> *logged;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ logged = [NSMutableSet set]; });
    NSString *cls = NSStringFromClass(v.class) ?: @"?";
    @synchronized (logged) {
        if ([logged containsObject:cls]) return;
        [logged addObject:cls];
    }
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    Class c = object_getClass(v);
    NSInteger guard = 0;
    while (c && guard++ < 3 && names.count < 40) {
        unsigned int n = 0;
        Method *ms = class_copyMethodList(c, &n);
        for (unsigned int i = 0; i < n && names.count < 40; i++) {
            NSString *s = NSStringFromSelector(method_getName(ms[i])) ?: @"";
            if (s.length == 0 || [s hasPrefix:@"set"] || [s hasPrefix:@"_"]) continue;
            [names addObject:[NSString stringWithFormat:@"%@(%u)", s,
                              method_getNumberOfArguments(ms[i])]];
        }
        free(ms);
        c = class_getSuperclass(c);
    }
    FLEXingTraceLaunch(@"adskip.direct.methods",
        [NSString stringWithFormat:@"%@ -> %@", cls, [names componentsJoinedByString:@","]]);
}

/// 开屏直达通道（每轮扫描在普通候选 / OCR 之前调用）：
/// 1) 开屏窗口树内所有「跳过计时 / 跳过按钮 / 关闭」角色视图，直接调 0 参
///    tapSkip / skip / close —— 不依赖文案、几何、候选上限、深度上限与手势 state；
/// 2) 从跳过视图 / 开屏容器 / 开屏 VC / 开屏窗口的 ivar 找开屏包装对象，调 timerEnd。
/// 纯主窗口（无铺满窗口的广告容器）会先被浅探测拒绝，不会在首页乱调方法。
static BOOL FLEXingScoutRunDirectSplashFunnel(UIWindow *window) {
    if (!window || window.hidden || window.alpha <= 0.01) return NO;
    if (FLEXingScoutIsSystemOverlayWindow(window)) return NO;
    NSTimeInterval now = FLEXingProcessElapsedSinceLaunch();
    if (now - gFLEXingPendingLastRegisterAt < 0.10) return NO;
    if (gFLEXingDirectCallCount >= kFLEXingDirectCallCap) return NO;

    // 2.3.78：与注入总闸完全同一口径（含顶层开屏 VC 语义）。此前直达通道认
    // launchVC、总闸不认，直达通道进得来但每次方法调用都在总闸被 noSplash 拒掉，
    // 是 2.3.77 修不中优量汇的直接原因。优量汇常用普通 UIWindow 类名 + 开屏 VC
    // 承载深视图树，窗口类名与 level 都没有广告语义，只有 VC 语义能认出来。
    UIViewController *top = FLEXingScoutTopViewController(window.rootViewController);
    NSString *topCls = top ? (NSStringFromClass(top.class) ?: @"") : @"";
    BOOL launchVC = topCls.length > 0 && FLEXingLaunchAdTerminatorClassLooksLaunch(topCls);
    BOOL splashWindow = FLEXingScoutIsLaunchAdWindow(window);

    CGSize wbSize = window.bounds.size;
    // 主窗口（非广告窗口）里找到的「铺满整屏 + 广告/开屏语义」容器。找到后直达通道的
    // 遍历范围只限它的子树：主窗口里同时挂着首页，不能拿整窗当候选池去调方法。
    UIView *splashRoot = nil;
    if (!splashWindow && wbSize.width > 0 && wbSize.height > 0) {
        // 主窗口：只做 ≤3 层浅探测，找铺满窗口的广告 / 开屏容器。信息流横幅与卡片
        // 达不到 70% 窗口尺寸，不会把首页误判成开屏上下文而在首页上乱调方法。
        NSMutableArray<UIView *> *shallow = [NSMutableArray arrayWithObject:window];
        NSMutableArray<NSNumber *> *sd = [NSMutableArray arrayWithObject:@0];
        NSInteger budget = 150;
        while (shallow.count > 0 && budget-- > 0) {
            UIView *v = shallow.lastObject;
            [shallow removeLastObject];
            NSInteger d = sd.lastObject.integerValue;
            [sd removeLastObject];
            if (v != window && !v.hidden && v.alpha > 0.01) {
                NSString *c = NSStringFromClass(v.class) ?: @"";
                BOOL adLike = FLEXingScoutIsAdRelatedClassName(c) ||
                              FLEXingLaunchAdTerminatorClassLooksLaunch(c) ||
                              [c.lowercaseString containsString:@"splash"];
                if (adLike) {
                    CGRect r = [v convertRect:v.bounds toView:window];
                    if (r.size.width >= wbSize.width * 0.70 &&
                        r.size.height >= wbSize.height * 0.70) {
                        // 必须是当前真正在最上层、能接到触摸的容器：被盖住 / 仅存在于
                        // 层级里的旧广告容器不能把主窗口变成「可注入」。
                        CGPoint mid = CGPointMake(CGRectGetMidX(r), CGRectGetMidY(r));
                        UIView *hit = [window hitTest:mid withEvent:nil];
                        if (hit && (hit == v || [hit isDescendantOfView:v])) {
                            splashWindow = YES;
                            splashRoot = v;
                            break;
                        }
                    }
                }
            }
            if (d >= 3) continue;
            for (UIView *s in v.subviews) { [shallow addObject:s]; [sd addObject:@(d + 1)]; }
        }
    }
    if (!splashWindow) return NO;

    UIView *traversalRoot = splashRoot ?: window;
    NSMutableArray<UIView *> *skipViews = [NSMutableArray array];
    NSMutableArray *seeds = [NSMutableArray array];
    NSHashTable *seedSet = [NSHashTable weakObjectsHashTable];
    __block NSInteger seedBudget = 48;
    void (^addSeed)(id) = ^(id obj) {
        if (!obj || seedBudget <= 0 || [seedSet containsObject:obj]) return;
        [seedSet addObject:obj];
        [seeds addObject:obj];
        seedBudget--;
    };
    // 主窗口里 splashRoot 存在时 seeds 只保留开屏容器子树：window / rootVC / top
    // 都是首页对象，从它们的 ivar 里找 timerEnd 包装对象等于在主界面上乱调方法。
    addSeed(traversalRoot);
    if (!splashRoot) {
        addSeed(window);
        if (window.rootViewController) addSeed(window.rootViewController);
        if (top) { addSeed(top); if (top.viewIfLoaded) addSeed(top.viewIfLoaded); }
    }

    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:traversalRoot];
    NSMutableArray<NSNumber *> *depths = [NSMutableArray arrayWithObject:@0];
    NSInteger budget = 3000;
    while (stack.count > 0 && budget-- > 0) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        NSInteger depth = depths.lastObject.integerValue;
        [depths removeLastObject];
        if (v != traversalRoot && !v.hidden && v.alpha > 0.01) {
            NSString *c = NSStringFromClass(v.class) ?: @"";
            BOOL role = FLEXingScoutLooksLikeSkipEntryClass(c);
            if (!role) {
                // 类名不含跳过词的混淆类：只在非系统类上补查是否实现 tapSkip（避免对几千个
                // UILabel / UIImageView 逐个 class_copyMethodList）。
                BOOL systemPrefixed = [c hasPrefix:@"UI"] || [c hasPrefix:@"_UI"] || [c hasPrefix:@"NS"];
                if (!systemPrefixed) {
                    if (FLEXingScoutFindZeroArgMethod(object_getClass(v), @[@"tapSkip"])) role = YES;
                    // 第三方 SDK（优量汇等）的跳过入口类名未必带 skip，但广告/开屏类
                    // 上实现了零参或带 sender 的 skip/close/end 方法，同样作为直达候选。
                    else if ((FLEXingScoutIsAdRelatedClassName(c) ||
                              FLEXingLaunchAdTerminatorClassLooksLaunch(c)) &&
                             (FLEXingScoutFindSdkSkipEntryMethod(object_getClass(v)) ||
                              FLEXingScoutFindSdkSenderEntryMethod(object_getClass(v)))) role = YES;
                    // 2.3.84：通用自绘跳过控件识别——类名被混淆、无 UIControl / 手势，
                    // 只实现 touchesBegan/Ended，但子树内有显式「跳过」文案，即视为跳过角色。
                    else if (FLEXingScoutViewHandlesCustomTouches(v) &&
                             FLEXingScoutSubtreeHasExplicitSkipText(v)) role = YES;
                }
            }
            if (role && skipViews.count < 16) [skipViews addObject:v];
            if (depth <= 4 &&
                (FLEXingLaunchAdTerminatorClassLooksLaunch(c) ||
                 FLEXingScoutIsAdRelatedClassName(c))) addSeed(v);
        }
        if (depth >= 24) continue;
        for (UIView *s in v.subviews) { [stack addObject:s]; [depths addObject:@(depth + 1)]; }
    }

    // 2.3.83：跳过控件本身优先于整屏开屏容器 / 广告根视图。此前按遍历顺序随机，
    // 优量汇 UBiX 的 UBiXSplashAdView（ad 类名 + stopAd）排在前，先被调 stopAd
    // 消耗掉本轮并登记错误锚点，真正可点的 UBiXSkipTextView 反而轮不到。
    NSInteger (^roleRank)(UIView *) = ^NSInteger(UIView *v) {
        NSString *low = (NSStringFromClass(v.class) ?: @"").lowercaseString;
        if ([low containsString:@"skip"]) return 0;
        if ([low containsString:@"close"]) return 1;
        if (FLEXingScoutViewHandlesCustomTouches(v)) return 2;
        return 3;
    };
    [skipViews sortUsingComparator:^NSComparisonResult(UIView *a, UIView *b) {
        NSInteger ra = roleRank(a), rb = roleRank(b);
        if (ra < rb) return NSOrderedAscending;
        if (ra > rb) return NSOrderedDescending;
        return NSOrderedSame;
    }];
    FLEXingScoutLogDirectWindow(window, splashWindow, launchVC, splashRoot, (NSInteger)skipViews.count);

    // 1) 跳过角色视图：直接调零参 tapSkip / skip / close（等价于用户点中跳过控件本身）。
    // 2.3.78：第三方 SDK 的真实入口常是「带 1 个对象参数的点击 handler」或
    // 挂在 UITapGestureRecognizer 的 target/action 上；旧实现只认零参，把这类
    // 入口全过滤掉，直达通道等于空跑。补上带 sender 签名与手势 action 直达。
    for (UIView *sv in skipViews) {
        if (gFLEXingDirectCallCount >= kFLEXingDirectCallCap) break;
        if (FLEXingScoutDirectCooldownActive(sv, now)) continue;
        FLEXingScoutLogSkipViewMethods(sv);
        if (gFLEXingLaunchSkipArmed &&
            !FLEXingScoutInjectionScopeAllows(sv, window, @"direct.skipview", NO)) continue;
        Method m = FLEXingScoutFindZeroArgMethod(object_getClass(sv), FLEXingScoutDirectSkipSelectors());
        if (!m) m = FLEXingScoutFindSdkSkipEntryMethod(object_getClass(sv));
        if (!m) m = FLEXingScoutFindSdkSenderEntryMethod(object_getClass(sv));
        BOOL fired = NO;
        NSString *how = nil;
        if (m && FLEXingScoutInvokeSdkSkipEntry(sv, m)) {
            fired = YES;
            how = [NSString stringWithFormat:@"-%@", NSStringFromSelector(method_getName(m))];
        }
        if (!fired && FLEXingScoutFireSkipGestureActions(sv)) {
            fired = YES;
            how = @"gesture.action";
        }
        // 2.3.86：通用 UIControl 跳过按钮（SDK 常见 UIButton / UIControl 子类，如
        // CSJSkipButton）：按控件实际注册的 control event 直接触发 target-action，
        // 不再等文案扫描 / OCR，也不受 touches 拦截影响。只对已验证处于开屏作用域
        // 且被识别为跳过角色的视图生效（上面的注入总闸已放行）。
        if (!fired && [sv isKindOfClass:UIControl.class] &&
            ((UIControl *)sv).allTargets.count > 0) {
            CGRect rect = [sv convertRect:sv.bounds toView:window];
            CGPoint center = CGPointMake(CGRectGetMidX(rect), CGRectGetMidY(rect));
            if (FLEXingScoutTriggerSkipTargetAtPoint(sv, center)) {
                fired = YES;
                how = @"control.actions";
            }
        }
        // 2.3.83：自绘触摸跳过控件（优量汇 UBiXSkipTextView / UBiXSkipView）：没有
        // UIControl、没有手势、也没有 skip/close 方法，只在 touchesBegan/Ended 里
        // 处理点击。直接给它投一次合成触摸（touch.view = 该控件本身），无需等待
        // 文案识别 / OCR / hitTest 命中，开屏出现后第一时间就能跳过。
        // 只对类名带 skip/close 或文案为显式跳过词的视图生效，避免对整屏画布
        // （同样实现了 touchesEnded:）误投成广告点击。
        if (!fired && FLEXingScoutViewHandlesCustomTouches(sv)) {
            NSString *lowCls = (NSStringFromClass(sv.class) ?: @"").lowercaseString;
            BOOL skipNamed = [lowCls containsString:@"skip"] || [lowCls containsString:@"close"];
            BOOL skipText = FLEXingScoutTextHasExplicitSkipWord(FLEXingScoutTextFromView(sv)) ||
                            FLEXingScoutSubtreeHasExplicitSkipText(sv);
            if (skipNamed || skipText) {
                CGRect rect = [sv convertRect:sv.bounds toView:window];
                CGPoint center = CGPointMake(CGRectGetMidX(rect), CGRectGetMidY(rect));
                if (FLEXingScoutDirectTouchesOnView(sv, center)) {
                    fired = YES;
                    how = @"touches";
                }
            }
        }
        if (!fired) continue;
        gFLEXingDirectCallCount++;
        FLEXingScoutMarkDirectAttempt(sv, now);
        FLEXingTraceLaunch(@"adskip.direct.skipview",
            [NSString stringWithFormat:@"%@ %@", NSStringFromClass(sv.class) ?: @"?", how]);
        UIView *anchor = FLEXingScoutSplashAnchorView();
        if (FLEXingScoutRegisterPendingSkip(anchor ?: sv, @"direct.skipview")) {
            // 学习点必须是跳过控件中心，不能是整屏开屏锚点的中心（否则下次抢跑点在广告画面正中）。
            FLEXingScoutCapturePendingPoint(sv);
            return YES;
        }
        return NO;
    }

    // 2) 开屏包装对象：timerEnd ≈ 倒计时归零，是任何模板都走得通的收尾路径。
    NSHashTable *visited = [NSHashTable weakObjectsHashTable];
    for (id seed in seeds) {
        if (gFLEXingDirectCallCount >= kFLEXingDirectCallCap) break;
        if (gFLEXingLaunchSkipArmed && [seed isKindOfClass:UIView.class] &&
            !FLEXingScoutInjectionScopeAllows((UIView *)seed, window, @"direct.wrapper", NO)) continue;
        id wrapper = FLEXingScoutSplashWrapperFromObject(seed, visited);
        if (!wrapper || FLEXingScoutDirectCooldownActive(wrapper, now)) continue;
        if (!FLEXingScoutInvokeWrapperEnd(wrapper)) continue;
        gFLEXingDirectCallCount++;
        FLEXingScoutMarkDirectAttempt(wrapper, now);
        UIView *anchor = FLEXingScoutSplashAnchorView();
        if (FLEXingScoutRegisterPendingSkip(anchor ?: window, @"direct.wrapper")) {
            if (skipViews.count > 0) FLEXingScoutCapturePendingPoint(skipViews.firstObject);
            else gFLEXingPendingPointValid = NO;  // 整屏锚点中心不是跳过位置，本次不固化坐标
            return YES;
        }
        return NO;
    }
    return NO;
}

/// 给 tweak 启动期调用的一次性跳过入口。主判据：严格跳过文案
/// + 可触发控件；广告类名指纹与「提升层级窗口」只作旁证，不再作为文本/兜底
/// 通道的前置门禁（混淆类名、盖在 Normal 主 window 上的开屏此前因此全部漏过）。
/// 硬预算：每个窗口最多 400 视图、深度 ≤10，总上限 1200；高 windowLevel 窗口优先。
/// 流程：阶段 1 收集窗口广告文本信号与候选按钮 → 阶段 2 用完整上下文跑触发链 →
/// 阶段 3 像素 OCR 兜底。触发只登记 pending（不立即停），下一轮由
/// FLEXingScoutValidatePendingSkip 复核广告是否真的消失。不改 hidden/alpha、
/// 不做常驻轮询、不调亮度；全部限定在开关 + 10 秒窗口内。
/// 返回 YES 仅代表「已确认成功 / 可收尾」，发起触发当轮返回 NO 继续观察。
BOOL FLEXingScoutTrySkipVisibleLaunchAd(void) {
    // 未武装（10 秒窗口已收尾 / 已确认成功）时绝不再扫描与注入：旧版收尾那一轮
    // 还会继续跑一次全量扫描 + 合成点击，正好赶在用户下滑首页信息流时。
    if (!gFLEXingLaunchSkipArmed) return NO;
    UIApplication *app = UIApplication.sharedApplication;
    if (!app) return NO;

    // 每轮开头复核上一次触发是否真的让广告消失：确认成功（或换满通道放弃）
    // 才返回 YES 让观察器收尾。旧版「发起一次 sendActions 就永久停」会在打偏后
    // 让稍后真正出现的跳过按钮再无人处理——这是「压根没跳过」和「等很久」的放大器。
    if (FLEXingScoutValidatePendingSkip()) return YES;
    // 广告已经消失、正在等 0.5 秒稳定确认：这一轮别再扫描、别再叠加点击。
    if (gFLEXingPendingGoneSince > 0) return NO;
    // 上一击刚发出不到 0.45 秒：等动画 / 回调体现效果，不要在这一轮就换下一族再点。
    if (FLEXingScoutPendingGraceActive()) return NO;
    // 走到这里还有 pending 且锚点仍可见：说明上一击已经发出但没让广告消失（多半是
    // 开屏刚挂出、跳过按钮/手势/回调还没就绪时点空了）。这一轮先让 OCR 像素通道按
    // 坐标核对，不再让「组件候选每轮都返回已触发」把 OCR 整轮饿死。
    BOOL pendingWasIneffective = (gFLEXingPendingChannel.length > 0);

    // 关闭方法每次调用都允许尝试一次（探索页清扫时也会重置，互不干扰）。
    FLEXingScoutResetCloseFired();

    const NSInteger kLaunchSkipMaxNodesPerWindow = 1600;
    const NSInteger kLaunchSkipTotalNodes = 4000;
    const NSInteger kLaunchSkipMaxDepth = 22;
    const NSInteger kLaunchSkipMaxCandidates = 60;
    NSInteger totalNodes = 0;
    NSInteger failedSkippedTotal = 0;
    __block NSInteger textCandidates = 0;
    __block BOOL triggered = NO;   // 本轮是否发起过触发；不代表成功
    // 2.3.80 诊断：把「这一轮注入类 / OCR 通道到底有没有准入资格」写进 scan.done，
    // 下次抓设备 trace 就能直接区分「没识别到文案」与「识别到了但门禁不让点」。
    __block BOOL anyMayInject = NO;
    __block BOOL anyOcrReady = NO;

    // 提升层级的窗口（开屏常用独立 window）先扫，避免被主界面耗尽预算。
    NSArray<UIWindow *> *windows =
        [app.windows sortedArrayUsingComparator:^NSComparisonResult(UIWindow *a, UIWindow *b) {
        if (a.windowLevel > b.windowLevel) return NSOrderedAscending;
        if (a.windowLevel < b.windowLevel) return NSOrderedDescending;
        return NSOrderedSame;
    }];

    static BOOL loggedWindowOverview = NO;
    if (!loggedWindowOverview) {
        loggedWindowOverview = YES;
        NSMutableArray<NSString *> *describe = [NSMutableArray array];
        for (UIWindow *w in windows) {
            [describe addObject:[NSString stringWithFormat:@"%@:%.0f",
                NSStringFromClass(w.class) ?: @"?", w.windowLevel]];
        }
        FLEXingTraceLaunch(@"adskip.scan.windows",
            [describe componentsJoinedByString:@","]);
    }

    for (UIWindow *window in windows) {
        if (triggered || totalNodes >= kLaunchSkipTotalNodes) break;
        if (![window isKindOfClass:UIWindow.class]) continue;
        if (window.hidden || window.alpha <= 0.01) continue;
        NSString *windowClass = NSStringFromClass(window.class) ?: @"";
        // 键盘 / 文本特效 / 状态栏等系统浮层窗口不是开屏（七猫冷启动时有两个
        // UITextEffectsWindow，层级还高于 Normal）：旧实现把它们当提升层级广告窗口跑完
        // 三阶段，OCR 的 5 次进程内预算每轮被它们空烧 2 次，开屏真出来时已经没 OCR 了。
        if (FLEXingScoutIsSystemOverlayWindow(window)) continue;
        BOOL elevatedWindow = window.windowLevel > UIWindowLevelNormal + 0.5;
        BOOL adClassWindow = FLEXingScoutIsAdRelatedClassName(windowClass);
        BOOL scrollingNow = FLEXingScoutWindowIsScrolling(window);
        // 直达通道（先于一切文本 / 几何 / OCR 启发式）：开屏窗口内直接调用跳过计时视图的
        // 0 参 tapSkip / skip / close，或开屏包装对象（QMAd.YYBaseSplashAd 子类）的
        // timerEnd。七猫所有自研 / 聚合模板最终都汇到这两处入口，不再依赖候选上限、
        // 深度上限、手势 state，也不会被 target/touch 冷却 + 等待期拖到 5 秒自然结束。
        if (!scrollingNow && FLEXingScoutRunDirectSplashFunnel(window)) {
            triggered = YES;
            break;
        }
        // 注入类通道（合成触摸 / HID / 调关闭方法 / OCR 坐标点击）只允许在
        // 「开屏自己的窗口」里做：提升层级的独立窗口、窗口类名带广告语义，
        // 或主窗口里已确认的整屏开屏容器（见下方 fullScreenAdOverlay）。
        // 普通主窗口首页里的关闭词 / 无文字右上角按钮 / 广告卡片关闭方法一律不投
        // —— 点下去等于替用户乱点业务按钮，宿主很可能当场崩，或弹出业务弹窗。
        // 另外所有底层通道都会再过一次注入总闸 FLEXingScoutInjectionScopeAllows。
        // 2.3.80：与注入总闸 / 直达通道完全同一口径。此前只有 elevatedWindow /
        // adClassWindow，而总闸与直达通道还认「窗口类名 splash」「顶层开屏 VC」；
        // 对这类窗口总闸放行、直达通道也进得来，OCR / 组件 / HID / 结束层却全被
        // mayInject=NO 卡死 —— 这就是「明明有 OCR 兜底却像从没跑过」的直接原因。
        // 安全性不变：所有底层点击通道仍逐个过 FLEXingScoutInjectionScopeAllows，
        // 主窗口首页业务控件照旧被 adskip.guard.noSplash / business 拦住。
        BOOL mayInject = (FLEXingScoutIsLaunchAdWindow(window) ||
                          elevatedWindow || adClassWindow) && !scrollingNow;

        // 2026-12-07 补：网页跳过脚本不再只投「提升层级窗口」。H5 开屏常直接
        // 盖在 Normal 主 UIWindow 上，旧门禁让这类广告完全读不到跳过文案。
        // 函数内部保留 3 秒 WebKit 安全门禁 + 进程内 8 次硬上限，命中只登记
        // pending，由下一轮 validate 收尾，不会空转满 33 轮。
        FLEXingScoutTapSkipInWebViews(window);

        NSInteger budget = kLaunchSkipMaxNodesPerWindow;
        BOOL windowAdSignal = NO;   // 同窗口倒计时 / 广告标识 / 强转化 CTA
        BOOL countdownSeen = NO;    // 同窗口识别到可读倒计时（优先快进计时）
        UIView *fullScreenAdOverlay = nil;  // 主窗口里「可见且在最上层」的整屏开屏容器
        NSMutableArray<UIView *> *candidates = [NSMutableArray array];
        NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:window];
        NSMutableArray<NSNumber *> *depths = [NSMutableArray arrayWithObject:@0];

        // 阶段 1：一次遍历只收集，不触发。广告文案（倒计时 / 「广告」/ CTA）往往
        // 排在跳过按钮之后，若在遍历中就地判定，轮到按钮时窗口级「广告上下文」
        // 还没算出来，会把关闭词 / × / 纯图片按钮全判死——这是旧版漏识别的根因。
        while (stack.count > 0 && budget > 0) {
            UIView *view = stack.lastObject;
            [stack removeLastObject];
            NSInteger depth = depths.lastObject.integerValue;
            [depths removeLastObject];
            budget--;
            totalNodes++;

            // 隐藏 / 透明子树既接不到触摸，也不该贡献「当前有开屏广告」的文本证据：
            // 虎扑首页信息流里有两条被规则藏掉的「广告」角标（HPUILabel hidden=YES），
            // 旧实现照样读它们的文本，主窗口于是恒有广告文本信号，备用跳过的
            // 上下文判据（adContext / OCR / 记忆抢跑）全部被抬高一级。
            if (view != window && (view.hidden || view.alpha <= 0.01)) continue;

            NSString *className = NSStringFromClass(view.class) ?: @"";
            BOOL adClass = FLEXingScoutIsAdRelatedClassName(className) ||
                           FLEXingScoutClassLooksLaunchRelated(className);
            NSString *text = FLEXingScoutTextFromView(view);
            if (text.length > 0) {
                if (FLEXingScoutTextIsAdSignal(text)) windowAdSignal = YES;
                if (FLEXingScoutIsCountdownText(text)) countdownSeen = YES;
            }

            // 主窗口与首页共存：只认「跳过/跳過/skip」这类显式词，不认 ">>" 等
            // 首页常见的箭头 / 更多符号（虎扑内容反馈按钮被误点的入口之一）。
            // 独立开屏广告窗口里没有首页业务 UI，仍按原词表（含 >>）识别。
            BOOL skipWord = (elevatedWindow || adClassWindow)
                ? FLEXingScoutTextMatchesAdSkip(text, NO)
                : FLEXingScoutTextHasExplicitSkipWord(text);
            BOOL corner = FLEXingScoutIsSkipCornerView(view, window);
            // 广告类名里带 skip/close 的视图是跳过/关闭入口（如 QMAd.YYSkipTimerView、
            // QMAd.YYAdCloseView、QMAd.CloseIconView）：哪怕没有文案也不是右上角几何，
            // 也必须进候选表走关闭方法通道，不能被 30 个广告类名候选挤掉。
            NSString *lowerClass = className.lowercaseString;
            BOOL actionLikeClass = adClass &&
                ([lowerClass containsString:@"skip"] || [lowerClass containsString:@"close"]);
            // 跳过文字 / 右上角按钮是主通道，不受 30 个候选上限影响：先巡到的广告类名
            // 视图再多，也不能把真正的跳过按钮挤出候选表。
            if (view != window) {
                if (skipWord || corner || actionLikeClass) [candidates addObject:view];
                else if (adClass && candidates.count < kLaunchSkipMaxCandidates)
                    [candidates addObject:view];
            }

            // 主窗口里也允许注入的唯一条件：存在「当前可见 + 位于最上层 + 铺满整屏 +
            // 带广告/跳过语义」的开屏容器（国内 App 常把开屏直接盖在主 window 上）。
            // 旧实现只看尺寸与类名/文字，不对隐藏状态和层级做校验：被规则藏掉的旧开屏
            // 容器、或者只挂在层级里的广告类视图也能把整个主窗口判成「可注入」，于是
            // 同一窗口里首页右上角的业务按钮（虎扑首页频道菜单）被当成跳过按钮点下去，
            // 弹出了「全部频道」面板。现在要求：可见 + 触摸命中点在它子树内（真正在最上层）。
            if (!fullScreenAdOverlay && view != window &&
                !view.hidden && view.alpha > 0.01 && view.window == window &&
                (skipWord || corner || adClass)) {
                CGRect inWindow = [view convertRect:view.bounds toView:window];
                CGRect bounds = window.bounds;
                if (bounds.size.width > 0 && bounds.size.height > 0 &&
                    inWindow.size.width >= bounds.size.width * 0.85 &&
                    inWindow.size.height >= bounds.size.height * 0.85) {
                    CGPoint center = CGPointMake(CGRectGetMidX(inWindow), CGRectGetMidY(inWindow));
                    UIView *hit = [window hitTest:center withEvent:nil];
                    if (hit && (hit == view || [hit isDescendantOfView:view])) {
                        fullScreenAdOverlay = view;
                    }
                }
            }

            if (depth >= kLaunchSkipMaxDepth) continue;
            for (UIView *subview in view.subviews) {
                [stack addObject:subview];
                [depths addObject:@(depth + 1)];
            }
        }

        // 主窗口 + 铺满整屏的开屏容器：补开注入。文件系统里没有更可靠的「这是开屏」
        // 信号，尺寸 + 广告/跳过语义已经是信息流横幅不可能满足的条件。
        if (!mayInject && !scrollingNow && fullScreenAdOverlay) mayInject = YES;

        // 主窗口（非独立广告窗口 / 非提升层级窗口）里的注入只能落在开屏容器自己的子树内：
        // 主窗口还同时挂着首页，旧实现以整窗为候选池，首页右上的频道菜单等小控件落在
        // 「右上角」几何里就被当成跳过按钮触发（虎扑「全部频道」面板即由此被点开）。
        if (!(elevatedWindow || adClassWindow) && fullScreenAdOverlay) {
            NSMutableArray<UIView *> *scoped = [NSMutableArray array];
            for (UIView *candidate in candidates) {
                if (candidate == fullScreenAdOverlay ||
                    [candidate isDescendantOfView:fullScreenAdOverlay]) {
                    [scoped addObject:candidate];
                }
            }
            candidates = scoped;
        }

        // 阶段 2：上下文已完整。广告上下文 = 窗口文本信号 || 提升层级 || 广告类名窗口。
        // 先把候选按「最像跳过按钮」排序再试：显式跳过文案 > 关闭文案 > 可交互角落按钮
        // （无文字纯图片 / 只显示秒数「5」「5s」的倒计时按钮）> 广告类名对象（关闭方法）。
        // 旧实现按视图树顺序拿到第一个能触发的就 break：如果排在前面的候选是误判
        // （广告容器 / 装饰视图），每轮换族重试都停在它身上，真正的跳过按钮永远轮不到，
        // 10 秒窗口耗光后由广告自己 5 秒倒计时收尾 —— 就是「5 秒后自动进入」。
        BOOL adContext = windowAdSignal || elevatedWindow || adClassWindow ||
                         (fullScreenAdOverlay != nil);
        NSHashTable *failedViews = FLEXingScoutFailedTriggerViews();
        NSMutableArray<NSDictionary *> *ranked = [NSMutableArray array];
        NSInteger failedSkipped = 0;
        for (UIView *view in candidates) {
            if ([failedViews containsObject:view]) { failedSkipped++; continue; }
            NSString *text = FLEXingScoutTextFromView(view);
            NSString *className = NSStringFromClass(view.class) ?: @"";
            // 与阶段 1 同口径：主窗口候选不认 ">>" 弱符号。
            BOOL skipWord = (elevatedWindow || adClassWindow)
                ? FLEXingScoutTextMatchesAdSkip(text, NO)
                : FLEXingScoutTextHasExplicitSkipWord(text);
            BOOL corner = FLEXingScoutIsSkipCornerView(view, window);
            BOOL closeWord = !skipWord && mayInject && adContext && corner &&
                             FLEXingScoutTextMatchesAdSkip(text, YES);
            // 右上角纯图片按钮（无文字）或只显示秒数（「5」/「5s」）的倒计时按钮：
            // 广告上下文 + 右上角几何 + 存在可交互证据时同样算跳过入口。
            BOOL cornerControl = NO;
            if (!skipWord && !closeWord && mayInject && adContext && corner &&
                (text.length == 0 || FLEXingScoutTextLooksLikeCountdownValue(text))) {
                cornerControl = [view isKindOfClass:UIControl.class] ||
                    view.gestureRecognizers.count > 0 ||
                    FLEXingScoutSkipTarget(view, window) != nil ||
                    FLEXingScoutInteractiveTargetAtText(view, window) != nil;
            }
            NSInteger score = 0;
            if (skipWord && !scrollingNow) score = 100;
            else if (closeWord) score = 90;
            else if (cornerControl) score = 80;
            else if (mayInject && FLEXingScoutIsAdRelatedClassName(className) &&
                     !FLEXingScoutChannelFamilyTried(@"close")) score = 50;
            if (score == 0) continue;
            CGRect r = [view convertRect:view.bounds toView:window];
            CGFloat area = MAX(r.size.width, 1) * MAX(r.size.height, 1);
            [ranked addObject:@{@"view": view, @"score": @(score), @"area": @(area),
                                @"skipWord": @(skipWord), @"corner": @(corner),
                                @"text": text ?: @"", @"cls": className}];
        }
        [ranked sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            NSInteger sa = [a[@"score"] integerValue], sb = [b[@"score"] integerValue];
            if (sa != sb) return sa > sb ? NSOrderedAscending : NSOrderedDescending;
            double aa = [a[@"area"] doubleValue], ab = [b[@"area"] doubleValue];
            if (aa != ab) return aa < ab ? NSOrderedAscending : NSOrderedDescending;
            return NSOrderedSame;
        }];
        failedSkippedTotal += failedSkipped;

        __block BOOL componentTriggered = NO;
        // 阶段 2：找组件通道（跳过文案 / 关闭文案 / 右上角按钮 / 广告类名关闭方法）。
        // 候选按「最像跳过按钮」排序试：显式跳过文案 > 关闭文案 > 可交互角落按钮
        // （含纯图片、倒计时角标/秒数）> 广告类名对象。
        void (^runComponents)(void) = ^{
            for (NSDictionary *item in ranked) {
                if (triggered) break;
                UIView *view = item[@"view"];
                NSString *className = item[@"cls"];
                NSString *text = item[@"text"];
                NSInteger score = [item[@"score"] integerValue];
                BOOL corner = [item[@"corner"] boolValue];
                // 主窗口（非独立开屏广告窗口）且没有整屏开屏容器时 mayInject=NO：
                // 即便命中「跳过」形近文案也绝不发起触发链。旧实现这里不看
                // mayInject，首页右上角业务按钮被当成跳过按钮投合成触摸 / HID，
                // 正是「触击首页并点开内容反馈弹窗」的直接入口。
                if (score >= 80 && mayInject) {
                    textCandidates++;
                    UIView *target = FLEXingScoutSkipTarget(view, window);
                    if (!target) target = FLEXingScoutInteractiveTargetAtText(view, window);
                    // 2.3.79 诊断：把父链上的第三方自定义手势类名写进 trace，
                    // 下次抓日志即可确认 DL 模板手势路径是否存在，不用再猜。
                    NSString *gestName = @"-";
                    UIView *gc = view;
                    NSInteger gd = 0;
                    while (gc && gd++ < 10 && [gestName isEqualToString:@"-"]) {
                        for (UIGestureRecognizer *g in gc.gestureRecognizers ?: @[]) {
                            NSString *n = NSStringFromClass(g.class) ?: @"";
                            if ([n hasPrefix:@"UI"] || [n hasPrefix:@"_UI"] ||
                                [n hasPrefix:@"NS"] ||
                                [g isKindOfClass:UITapGestureRecognizer.class]) continue;
                            gestName = n;
                            break;
                        }
                        gc = gc.superview;
                    }
                    FLEXingTraceLaunch(@"adskip.skiptext",
                        [NSString stringWithFormat:@"score=%ld cls=%@ text=%@ target=%@ corner=%@ inject=%@ gest=%@",
                         (long)score, className, text, target ? NSStringFromClass(target.class) : @"none",
                         corner ? @"YES" : @"NO", mayInject ? @"YES" : @"NO", gestName]);
                    // 统一走触发链：按通道族冷却/轮转，命中登记 pending，成功与否下一轮验证。
                    if (FLEXingScoutRunSkipTriggerChain(view, target, window, @"scan.")) {
                        componentTriggered = YES;
                        triggered = YES;
                        break;
                    }
                }
                // 文本 / 几何通道没发起（或纯广告类名候选）：走白名单关闭方法通道。
                if (view && mayInject && !FLEXingScoutChannelFamilyTried(@"close") &&
                    FLEXingScoutIsAdRelatedClassName(className) &&
                    FLEXingScoutInjectionScopeAllows(view, window, @"scan.close", NO) &&
                    FLEXingScoutTryCloseAdObject(view)) {
                    FLEXingScoutRegisterPendingSkip(view, @"scan.close");
                    componentTriggered = YES;
                    triggered = YES;
                    break;
                }
            }
        };

        BOOL terminatorReady = mayInject && adContext &&
            gFLEXingTerminatorAttempts < kFLEXingMaxTerminatorAttempts;
        // 2.3.81：OCR 与视图树识别并行，不再要求「同窗口先识别出广告文案 / 角落控件」。
        // 只要窗口属于已确认的开屏作用域（独立开屏窗口 / 提升层级 / 广告类名），
        // 或主窗口里找到整屏开屏容器，OCR 就运行；真正注入仍由坐标落点 + 注入总闸把关。
        BOOL ocrReady = mayInject || (fullScreenAdOverlay != nil && !scrollingNow);
        anyMayInject = anyMayInject || mayInject;
        anyOcrReady = anyOcrReady || ocrReady;

        // 结束信号层（跳过计时 / 结束回调）：不占点击通道的 6 次预算。
        void (^runTerminator)(void) = ^{
            if (triggered || !terminatorReady) return;
            UIView *anchorView = nil;
            for (UIView *c in candidates) {
                if (FLEXingLaunchAdTerminatorClassLooksLaunch(NSStringFromClass(c.class))) { anchorView = c; break; }
            }
            if (!anchorView) anchorView = candidates.firstObject ?: FLEXingScoutSplashAnchorView();
            if (!anchorView && window.subviews.count > 0) anchorView = window.subviews.lastObject;
            if (!anchorView) return;
            gFLEXingTerminatorAttempts++;
            NSString *layer = nil;
            if (FLEXingLaunchAdTerminatorFinishSplash(anchorView, &layer)) {
                FLEXingTraceLaunch(@"adskip.layer", layer ?: @"?");
                FLEXingScoutRegisterTerminatorPending(anchorView,
                    [@"term." stringByAppendingString:layer ?: @"?"]);
                triggered = YES;
            }
        };
        // 像素 OCR 兜底：命中严格跳过文案后按 OCR 坐标投触摸 / HID。
        // 函数内部有 30 次上限 + 0.12s 间隔，不会再被空白帧几轮烧光。
        void (^runOCR)(void) = ^{
            if (triggered || !ocrReady) return;
            CGPoint ocrPoint = CGPointZero;
            if (!FLEXingScoutOCRSkipPointInWindow(window, &ocrPoint)) return;
            textCandidates++;
            UIView *hit = [window hitTest:ocrPoint withEvent:nil] ?: window;
            // 主窗口里的开屏容器：OCR 命中的坐标必须落在容器子树内，否则 OCR 把
            // 首页上的普通文字误读成「跳过」时会把坐标点打在首页业务控件上。
            if (!(elevatedWindow || adClassWindow) && fullScreenAdOverlay &&
                !(hit == fullScreenAdOverlay || [hit isDescendantOfView:fullScreenAdOverlay])) {
                FLEXingTraceLaunch(@"adskip.ocr.outside",
                    [NSString stringWithFormat:@"cls=%@ @%.0f,%.0f",
                     NSStringFromClass(hit.class) ?: @"?", ocrPoint.x, ocrPoint.y]);
                return;
            }
            FLEXingTraceLaunch(@"adskip.ocr.hit",
                [NSString stringWithFormat:@"cls=%@ @%.0f,%.0f",
                 NSStringFromClass(hit.class) ?: @"?", ocrPoint.x, ocrPoint.y]);
            // 必须按 OCR 坐标触发：hitView 常是整屏自绘画布，用它当候选会把
            // 合成触摸 / HID 打在画布中心（广告画面），跳过按钮纹丝不动。
            if (FLEXingScoutRunSkipTriggerChainAtPoint(hit, ocrPoint, window, @"ocr."))
                triggered = YES;
            else
                FLEXingTraceLaunch(@"adskip.ocr.failureStage",
                    @"ACTION_FAILED:injection-blocked-or-no-action");
        };

        if (pendingWasIneffective) {
            // 上一击没生效的轮次：OCR 先按像素坐标核对，再让组件通道按冷却重试，
            // 最后才是结束信号层。跳过文案可见但组件通道打不中时，OCR 从 0.6 秒
            // 就能参与，而不是等 6 次尝试耗尽（约 3.6 秒）后的重置轮。
            runOCR();
            if (!triggered) runComponents();
            if (!triggered) runTerminator();
        } else {
            // 首轮：先组件；没触发再按「识别到的情况 + 上次成功策略」排 OCR / 结束层。
            runComponents();
            if (!componentTriggered) {
                NSString *hint = FLEXingScoutLearnedStrategyHint();
                BOOL hintOCR = [hint isEqualToString:@"ocr"];
                BOOL preferOCR = hintOCR || !countdownSeen;
                if (preferOCR) {
                    runOCR();
                    runTerminator();
                } else {
                    runTerminator();
                    runOCR();
                }
            }
        }
    }

    // 2.3.80：每轮末尾给像素 OCR 一次独立兜底机会。放在窗口循环之外，直达通道
    // 的 `triggered = YES; break` 再也饿不死它；本轮是否触发过其它通道都不影响。
    if (FLEXingScoutRunOCRFallbackPass(windows)) triggered = YES;

    // 所有候选都在失败表里且本轮没触发任何通道：清空失败表，下一轮从头再试，
    // 避免把「失败」永久固化（换了广告模板 / 位置后仍能重新尝试点击）。
    if (!triggered && failedSkippedTotal > 0) {
        [FLEXingScoutFailedTriggerViews() removeAllObjects];
        FLEXingTraceLaunch(@"adskip.failed.reset",
            [NSString stringWithFormat:@"skipped=%ld", (long)failedSkippedTotal]);
    }
    // 只记首轮与每 10 轮，避免 33 轮刷屏；用候选数区分「没识别到跳过文案」
    // 与「识别到了但没触发成功」——这是这次盲修两轮后最需要的诊断信息。
    static NSInteger scanPass = 0;
    scanPass++;
    if (scanPass == 1 || scanPass % 10 == 0 || textCandidates > 0) {
        FLEXingTraceLaunch(@"adskip.scan.done",
            [NSString stringWithFormat:@"pass=%ld nodes=%ld candidates=%ld triggered=%@ inject=%@ ocrReady=%@",
             (long)scanPass, (long)totalNodes, (long)textCandidates,
             triggered ? @"YES" : @"NO", anyMayInject ? @"YES" : @"NO",
             anyOcrReady ? @"YES" : @"NO"]);
    }
    // 返回值语义：YES = 已确认成功 / 可收尾；本轮发起的触发返回 NO，交给下一轮
    // FLEXingScoutValidatePendingSkip 复核，不再「打偏一次即永久停」。
    return NO;
}

#pragma mark - 结构 / 几何辅助

/// 结构签名：用于「与同级多数 Cell 结构差异大」的异构判定。
static NSString *FLEXingScoutStructureSignature(UIView *view, NSInteger depth) {
    if (!view || depth < 0) return @"";
    NSMutableString *s = [NSMutableString stringWithString:NSStringFromClass(view.class) ?: @"?"];
    if (depth > 0 && view.subviews.count > 0) {
        [s appendString:@"["];
        NSInteger i = 0;
        for (UIView *sub in view.subviews) {
            if (i++ >= 6) break;
            [s appendString:FLEXingScoutStructureSignature(sub, depth - 1)];
            [s appendString:@","];
        }
        [s appendString:@"]"];
    }
    return s;
}

/// 沿父链找到最近的复用 Cell。
static UIView *FLEXingScoutEnclosingCell(UIView *view) {
    UIView *cursor = view;
    NSInteger depth = 0;
    while (cursor && depth < 8) {
        if ([cursor isKindOfClass:UITableViewCell.class] ||
            [cursor isKindOfClass:UICollectionReusableView.class]) return cursor;
        cursor = cursor.superview;
        depth++;
    }
    return nil;
}

/// FLEX 自身与系统公共组件不参与分析，避免把调试工具或单元格当成广告。
static BOOL FLEXingScoutClassExcluded(NSString *className) {
    if (className.length == 0) return YES;
    if ([className hasPrefix:@"FLEX"] || [className hasPrefix:@"FHS"] ||
        [className hasPrefix:@"FlexPatch"]) return YES;
    if ([className hasPrefix:@"UI"] || [className hasPrefix:@"_UI"] ||
        [className hasPrefix:@"WK"] || [className hasPrefix:@"NS"]) return YES;
    return NO;
}

/// 类名推断的广告类型（几何判不出时的兜底 / 静态类专用）。
static FLEXingAdType FLEXingScoutClassAdType(NSString *className) {
    NSString *lower = className.lowercaseString;
    if ([lower containsString:@"splash"] || [lower containsString:@"launch"] ||
        [lower containsString:@"openscreen"] || [lower containsString:@"openingscreen"] ||
        [lower containsString:@"flashscreen"] || [lower containsString:@"kaiping"] ||
        [lower containsString:@"boot"] ||
        [lower containsString:@"welcome"] || [lower containsString:@"startup"]) {
        return FLEXingAdTypeLaunch;
    }
    if ([lower containsString:@"banner"]) return FLEXingAdTypeBanner;
    if ([lower containsString:@"interstitial"] || [lower containsString:@"fullscreen"] ||
        [lower containsString:@"popup"] || [lower containsString:@"dialog"]) {
        return FLEXingAdTypeInterstitial;
    }
    if ([lower containsString:@"floatball"] || [lower containsString:@"floatwindow"] ||
        [lower containsString:@"floating"]) return FLEXingAdTypeFloating;
    if ([lower containsString:@"feed"] || [lower containsString:@"native"] ||
        [lower containsString:@"stream"] || [lower containsString:@"cell"] ||
        [lower containsString:@"card"]) return FLEXingAdTypeFeed;
    return FLEXingAdTypeEmbedded;
}

static BOOL FLEXingScoutClassLooksLaunchRelated(NSString *className) {
    NSString *lower = className.lowercaseString;
    if ([lower containsString:@"splash"] || [lower containsString:@"launch"] ||
        [lower containsString:@"openscreen"] || [lower containsString:@"openingscreen"] ||
        [lower containsString:@"flashscreen"] || [lower containsString:@"kaiping"] ||
        [lower containsString:@"boot"] ||
        [lower containsString:@"welcome"] || [lower containsString:@"startup"]) return YES;
    // 国内 App 的开屏命名五花八门：StartView / StartAD / OpenAd / ColdStart / 开屏页。
    // 只做「类名旁证」，真正评级还要整屏形态或跳过控件联合命中，不会单靠类名定罪。
    return [lower containsString:@"startview"] || [lower containsString:@"startad"] ||
           [lower containsString:@"startpage"] || [lower containsString:@"openad"] ||
           [lower containsString:@"coldstart"] || [lower containsString:@"adstart"];
}

/// 与 FLEXingAdControlHeuristics 同一套家族后缀剥离（含 Imp / Mediator / Adapter /
/// ViewModel / Ad）。多 SDK 聚合 App 里 GDTSplashAd / GDTSplashAdImp /
/// GDTSplashAdMediator / GDTSplashAdAdapter 是同一个开屏的四个层，必须归一族，
/// 否则「启动广告」清单会按层重新膨胀成几十条。
static NSString *FLEXingScoutLaunchFamilyKey(NSString *className) {
    return [FLEXingAdControlHeuristics classNameFamilyKey:className];
}

/// 类是否属于启动链路：类名命中开屏命名，或它的家族已被判定为启动链路家族。
static BOOL FLEXingScoutClassInLaunchChain(NSString *className,
                                           NSSet<NSString *> *chainFamilies) {
    if (className.length == 0) return NO;
    if (FLEXingScoutClassLooksLaunchRelated(className)) return YES;
    // 运行时元数据指纹（BUSplashAdDelegate / splashAd / adImageView…）同样算
    // 启动链路：类名可能叫 BS_AppGuideView，但它是真正的开屏宿主。
    if (FLEXingScoutClassNameHasLaunchAdMetadata(className)) return YES;
    NSString *family = FLEXingScoutLaunchFamilyKey(className);
    return family.length > 0 && [chainFamilies containsObject:family];
}

/// 当前 App / 内嵌 Framework 中已加载、但当前页面未出现的广告相关类名。
/// 只返回类名线索，不从这里推导 SDK selector 或直接执行 Hook。
static BOOL FLEXingScoutClassNameHasExplicitAdMarker(NSString *className) {
    if (className.length == 0) return NO;
    NSString *lower = className.lowercaseString;
    static NSArray<NSString *> *tokens;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        tokens = @[@"advert", @"adview", @"adcontainer", @"admanager", @"adcell",
                   @"adslot", @"adunit", @"adloader", @"adcontroller", @"admodule",
                   @"adsdk", @"adnetwork", @"nativead", @"bannerad", @"adbanner",
                   @"interstitialad", @"interstitial", @"splashad", @"feedad", @"rewardedad",
                   @"rewardedvideo", @"nativeexpress", @"banner", @"floatingad", @"floatball",
                   @"sponsored", @"promoted"];
    });
    for (NSString *token in tokens) if ([lower containsString:token]) return YES;
    // PascalCase 中的独立 Ad：GDTAdView / MyAdContainer / LoadAd。
    NSRange range = [className rangeOfString:@"Ad" options:NSLiteralSearch];
    if (range.location != NSNotFound) {
        NSUInteger next = NSMaxRange(range);
        if (next >= className.length ||
            [[NSCharacterSet uppercaseLetterCharacterSet] characterIsMember:[className characterAtIndex:next]]) {
            return YES;
        }
    }
    return NO;
}

/// 运行时元数据里能直接看出「这是开屏广告宿主」的协议 / 成员名。
/// 有些 App 的开屏宿主类名完全不含启动或广告词（如 BS_AppGuideView），但它
/// 实现了 BUSplashAdDelegate、持有 splashAd / isShowSplash / adImageView，
/// 这正是「隐藏它既能清广告、又能清掉残留启动图」的那个容器。
static BOOL FLEXingScoutNameLooksLikeLaunchAdMetadata(NSString *rawName) {
    if (rawName.length == 0) return NO;
    NSString *lower = rawName.lowercaseString;
    // 必须带 splash/launch + ad 的组合语义，不能只凭 adImageView：
    // BUNativeAdRelatedView.logoADImageView 是信息流广告图标，不是开屏宿主。
    if ([lower containsString:@"splashad"] || [lower containsString:@"launchad"] ||
        [lower containsString:@"openscreenad"] || [lower containsString:@"flashscreenad"] ||
        [lower containsString:@"isshowsplash"] || [lower containsString:@"showsplash"] ||
        [lower containsString:@"splashskip"] || [lower containsString:@"splashcountdown"] ||
        [lower containsString:@"splashdelegate"] || [lower containsString:@"splashadapter"]) {
        return YES;
    }
    return NO;
}

static BOOL FLEXingScoutClassIsUIViewSubclass(Class cls) {
    Class uiview = NSClassFromString(@"UIView");
    for (Class cursor = cls; cursor; cursor = class_getSuperclass(cursor)) {
        if (uiview && cursor == uiview) return YES;
        if (cursor == NSObject.class) break;
    }
    return NO;
}

/// 返回命中证据（协议 / ivar / 属性名，最多 4 个）；空串表示不是开屏宿主类。
/// 全部使用 class_copy* 只读接口，不向 Class 发消息，避免触发 +initialize。
static NSString *FLEXingScoutLaunchAdMetadataEvidence(NSString *className) {
    if (className.length == 0) return @"";
    static NSMutableDictionary<NSString *, NSString *> *cache;
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [NSMutableDictionary dictionary];
        lock = [NSLock new];
    });
    [lock lock];
    NSString *cached = cache[className];
    [lock unlock];
    if (cached) return cached;

    NSString *evidence = @"";
    Class cls = NSClassFromString(className);
    if (cls && FLEXingScoutClassIsUIViewSubclass(cls) &&
        !FLEXingScoutClassExcluded(className) &&
        ![className hasPrefix:@"FLEX"] && ![className hasPrefix:@"FHS"] &&
        ![FLEXingElementPriors isSystemClassName:className]) {
        NSMutableArray<NSString *> *hits = [NSMutableArray array];
        unsigned int protocolCount = 0;
        Protocol *__unsafe_unretained *protocols = class_copyProtocolList(cls, &protocolCount);
        for (unsigned int i = 0; i < protocolCount && hits.count < 4; i++) {
            NSString *name = NSStringFromProtocol(protocols[i]) ?: @"";
            if (FLEXingScoutNameLooksLikeLaunchAdMetadata(name)) [hits addObject:name];
        }
        if (protocols) free(protocols);

        unsigned int ivarCount = 0;
        Ivar *ivars = class_copyIvarList(cls, &ivarCount);
        for (unsigned int i = 0; i < ivarCount && hits.count < 4; i++) {
            NSString *name = [NSString stringWithUTF8String:ivar_getName(ivars[i]) ?: ""] ?: @"";
            if (FLEXingScoutNameLooksLikeLaunchAdMetadata(name)) [hits addObject:name];
        }
        if (ivars) free(ivars);

        if (hits.count == 0) {
            unsigned int propertyCount = 0;
            objc_property_t *properties = class_copyPropertyList(cls, &propertyCount);
            for (unsigned int i = 0; i < propertyCount && hits.count < 4; i++) {
                NSString *name = [NSString stringWithUTF8String:property_getName(properties[i]) ?: ""] ?: @"";
                if (FLEXingScoutNameLooksLikeLaunchAdMetadata(name)) [hits addObject:name];
            }
            if (properties) free(properties);
        }
        if (hits.count > 0) evidence = [hits componentsJoinedByString:@" / "];
    }

    [lock lock];
    cache[className] = evidence;
    [lock unlock];
    return evidence;
}

static BOOL FLEXingScoutClassNameHasLaunchAdMetadata(NSString *className) {
    return FLEXingScoutLaunchAdMetadataEvidence(className).length > 0;
}

static NSArray<NSString *> *FLEXingScoutStaticClassNamesForBundle(NSString *bundleID) {
    int capacity = objc_getClassList(NULL, 0);
    @synchronized (FLEXingGlobalAdScoutController.class) {
        if (gFLEXingScoutStaticClassNamesCache &&
            [gFLEXingScoutStaticClassNamesBundleID isEqualToString:bundleID ?: @""] &&
            gFLEXingScoutStaticRuntimeClassCount == capacity) {
            return gFLEXingScoutStaticClassNamesCache;
        }
    }

    NSString *bundlePath = NSBundle.mainBundle.bundlePath ?: @"";
    if (capacity <= 0 || bundlePath.length == 0) return @[];
    Class *classes = (__unsafe_unretained Class *)calloc((size_t)capacity, sizeof(Class));
    if (!classes) return @[];
    int count = objc_getClassList(classes, capacity);
    NSMutableSet<NSString *> *names = [NSMutableSet set];
    for (int i = 0; i < count; i++) {
        Class cls = classes[i];
        if (!cls) continue;
        const char *imageCString = class_getImageName(cls);
        if (!imageCString) continue;
        NSString *imagePath = [NSString stringWithUTF8String:imageCString];
        if (imagePath.length == 0 || ![imagePath hasPrefix:bundlePath]) continue;
        NSString *name = NSStringFromClass(cls);
        if (name.length == 0 || FLEXingScoutClassExcluded(name) ||
            [FLEXingElementPriors isSystemClassName:name]) continue;
        BOOL launchToken = FLEXingScoutClassLooksLaunchRelated(name);
        BOOL adClassToken = FLEXingScoutClassNameHasExplicitAdMarker(name);
        // 类名完全不含开屏/广告词，但运行时协议或成员暴露了开屏宿主身份。
        BOOL launchMeta = FLEXingScoutClassNameHasLaunchAdMetadata(name);
        if (!launchToken && !adClassToken && !launchMeta) continue;
        if (!launchToken && !launchMeta && FLEXingScoutClassNameIsBusinessPositive(name)) continue;
        [names addObject:name];
    }
    free(classes);

    NSArray<NSString *> *sorted = [[names allObjects] sortedArrayUsingComparator:
        ^NSComparisonResult(NSString *a, NSString *b) {
            // 开屏宿主（协议 / 成员直接暴露 splashAd）排最前：它比 SDK 子视图
            // 更接近「隐藏后广告和残留启动图一起消失」的根点。
            BOOL aHost = FLEXingScoutClassNameHasLaunchAdMetadata(a);
            BOOL bHost = FLEXingScoutClassNameHasLaunchAdMetadata(b);
            if (aHost != bHost) return aHost ? NSOrderedAscending : NSOrderedDescending;
            BOOL aLaunch = FLEXingScoutClassLooksLaunchRelated(a);
            BOOL bLaunch = FLEXingScoutClassLooksLaunchRelated(b);
            if (aLaunch != bLaunch) return aLaunch ? NSOrderedAscending : NSOrderedDescending;
            BOOL aAd = FLEXingScoutClassNameHasExplicitAdMarker(a);
            BOOL bAd = FLEXingScoutClassNameHasExplicitAdMarker(b);
            if (aAd != bAd) return aAd ? NSOrderedAscending : NSOrderedDescending;
            return [a compare:b];
        }];
    @synchronized (FLEXingGlobalAdScoutController.class) {
        gFLEXingScoutStaticClassNamesCache = sorted;
        gFLEXingScoutStaticClassNamesBundleID = [bundleID copy] ?: @"";
        gFLEXingScoutStaticRuntimeClassCount = capacity;
    }
    return sorted;
}

#pragma mark - 扫描中间态模型

@interface FLEXingScoutProfile : NSObject
@property (nonatomic, strong) UIView *view;
@property (nonatomic, copy) NSString *className;
@property (nonatomic, copy, nullable) NSString *sdkName;
@property (nonatomic) CGFloat wRatio;
@property (nonatomic) CGFloat hRatio;
@property (nonatomic) CGFloat areaRatio;
@property (nonatomic) CGFloat heightPt;
@property (nonatomic) BOOL fullScreen;
@property (nonatomic) BOOL bannerShaped;
@property (nonatomic) BOOL floating;
@property (nonatomic) BOOL edgeAligned;
@property (nonatomic) BOOL reusableCell;
@property (nonatomic) BOOL inCell;
@property (nonatomic) BOOL highWindowLevel;
@property (nonatomic) BOOL separateWindow;
@property (nonatomic) BOOL protectedView;
@property (nonatomic) BOOL suspiciousClass;
@property (nonatomic) BOOL externalIntelClass;
@property (nonatomic) BOOL tappable;
@property (nonatomic) BOOL hasLargeImage;
@property (nonatomic) BOOL sdkIntegrated;
@property (nonatomic) BOOL highValueBusiness;
// 类名命中开屏命名（Splash / Launch / StartView / ColdStart 等）。
@property (nonatomic) BOOL launchClassToken;
@property (nonatomic) BOOL isRootView;
@property (nonatomic) NSInteger depth;
@property (nonatomic) NSInteger subviewCount;
@property (nonatomic) NSInteger strongTextHits;
@property (nonatomic) NSInteger ctaHits;
@property (nonatomic) NSInteger skipHits;
@property (nonatomic) NSInteger negativeTextHits;
@property (nonatomic, weak, nullable) UIView *skipTarget;
@property (nonatomic, copy, nullable) NSString *cellSignature;
// ── 精准度：内容构成 / 同类重复 / 混合容器 / 下钻锚点 ──
@property (nonatomic) NSInteger subtreeNodeCount;
@property (nonatomic) NSInteger contentTextNodes;
@property (nonatomic) NSInteger contentImageNodes;
@property (nonatomic) NSInteger businessControlHits;
@property (nonatomic) NSInteger adBranchCount;
@property (nonatomic) NSInteger contentBranchCount;
@property (nonatomic, strong, nullable) UIView *preciseAdAnchor;
@property (nonatomic) CGFloat preciseAnchorCoverage;
@property (nonatomic) NSInteger preciseAnchorDepth;
@property (nonatomic) NSInteger sameClassInstances;
@property (nonatomic) NSInteger sameClassMaxSiblings;
@property (nonatomic) BOOL mixedContent;
@property (nonatomic) BOOL genericContainer;
@property (nonatomic) BOOL broadContentHost;
@property (nonatomic) BOOL preciseTarget;
@property (nonatomic, copy, nullable) NSString *preciseFromClass;
// ── 多维证据：D1 祖先 / D2 配方 / D3 尺寸 / D4 窗口 / D5 形态 / D6 兄弟 /
//    D9 同帧复现 / D12 交互 / D14 业务正向闸门 ──
@property (nonatomic) BOOL standardAdSlot;
@property (nonatomic) BOOL systemUIHeight;
@property (nonatomic) BOOL ancestorAdSignal;
@property (nonatomic) BOOL independentWindowEvidence;
@property (nonatomic) BOOL shallowWideSubtree;
@property (nonatomic) BOOL deepSubtree;
@property (nonatomic) BOOL inProtectedScroll;
@property (nonatomic) BOOL jumpOrCloseAction;
@property (nonatomic) BOOL businessPositive;
@property (nonatomic) BOOL crossHostRecurrence;
@property (nonatomic) BOOL templateLargeImageBadge;
@property (nonatomic) BOOL templateCountdownClose;
@property (nonatomic) BOOL templateSingleWebView;
@property (nonatomic) BOOL templateBareImageSlot;
@property (nonatomic) NSInteger subtreeMaxDepth;
@property (nonatomic) NSInteger sameClassSiblings;
@property (nonatomic, copy, nullable) NSString *hostVCClassName;
// 评估结果
@property (nonatomic) NSInteger score;
@property (nonatomic) FLEXingAdType adType;
@property (nonatomic) FLEXingScoutTier tier;
@property (nonatomic) FLEXingScoutAction action;
@property (nonatomic) BOOL conflicted;
@property (nonatomic, copy) NSArray<NSString *> *reasons;
@property (nonatomic, copy) NSArray<NSString *> *negativeReasons;
@end

@implementation FLEXingScoutProfile
@end

#pragma mark - 多维证据（D1~D6 / D10~D12 / D14 的可行子集）

/// D3：IAB 常见广告位尺寸 ±4pt 容差，外加按当前屏幕换算的全屏 / 半屏启动位。
/// 只识别尺寸，不代表「是广告」；_evaluate 里必须联合其它证据才补分。
static BOOL FLEXingScoutIsStandardAdSlot(CGSize size) {
    CGFloat w = size.width, h = size.height;
    if (w <= 0 || h <= 0) return NO;
    static const CGFloat slots[][2] = {
        {320, 50}, {300, 250}, {320, 480}, {300, 50}, {728, 90}, {468, 60},
    };
    CGFloat tol = kScoutAdSizeTolerance;
    for (NSUInteger i = 0; i < sizeof(slots) / sizeof(slots[0]); i++) {
        if (w >= slots[i][0] - tol && w <= slots[i][0] + tol &&
            h >= slots[i][1] - tol && h <= slots[i][1] + tol) return YES;
    }
    CGSize screen = UIScreen.mainScreen.bounds.size;
    if (screen.width > 0 && screen.height > 0 &&
        w >= screen.width - tol && w <= screen.width + tol) {
        if (h >= screen.height - tol && h <= screen.height + tol) return YES;
        CGFloat half = screen.height * 0.5;
        if (h >= half - tol && h <= half + tol) return YES;
    }
    return NO;
}

/// D3 负面：导航栏 / TabBar / 状态栏等系统 UI 的常见高度，防止和系统控件撞车。
/// 与标准广告位互斥取高（320×50 的 Banner 高度也是 50，不能被误降权）。
static BOOL FLEXingScoutIsSystemUIHeight(CGFloat height) {
    static const CGFloat heights[] = {20, 44, 47, 49, 50, 59, 64, 83, 88, 96};
    for (NSUInteger i = 0; i < sizeof(heights) / sizeof(heights[0]); i++) {
        if (height >= heights[i] - 2.0 && height <= heights[i] + 2.0) return YES;
    }
    return NO;
}

/// D1：祖先链前 4 层里的 SDK / 广告类名证据。很多广告容器把可疑类名放在父容器
/// （GDTUnifiedBannerView 外包一层通用 UIView），只看自身会整类漏判。
static BOOL FLEXingScoutAncestorHasAdSignal(UIView *view) {
    UIView *cursor = view.superview;
    NSInteger depth = 0;
    while (cursor && depth < kScoutAncestorScanDepth) {
        NSString *name = NSStringFromClass(cursor.class);
        BOOL system = [name hasPrefix:@"UI"] || [name hasPrefix:@"_UI"] ||
                      [name hasPrefix:@"NS"]  || [name hasPrefix:@"WK"]  ||
                      [name hasPrefix:@"FLEX"];
        if (!system) {
            if ([FLEXingAdSDKPresets sdkNameForClassName:name].length > 0) return YES;
            if ([FLEXingElementPriors isSuspiciousClassName:name]) return YES;
        }
        cursor = cursor.superview;
        depth++;
    }
    return NO;
}

/// D9 弱近似：沿 nextResponder 找宿主 VC 类名。只用于「同帧是否出现在多个
/// 不同宿主 VC 分支」，绝不等于文档 D9 的跨页面时间序列证据。
static NSString *FLEXingScoutHostVCClassName(UIView *view) {
    UIResponder *responder = view.nextResponder;
    NSInteger depth = 0;
    while (responder && depth < 8) {
        if ([responder isKindOfClass:UIViewController.class]) {
            NSString *name = NSStringFromClass(responder.class);
            if ([name hasPrefix:@"UI"] || [name hasPrefix:@"_UI"] ||
                [name hasPrefix:@"FLEX"] || [name hasPrefix:@"FLEXing"]) return nil;
            return name;
        }
        responder = responder.nextResponder;
        depth++;
    }
    return nil;
}

/// 祖先链签名：只拼类名，供缓存复用。同一父容器下的大量子视图共享同一条链，
/// 候选筛选是单帧同步执行的，不做这层缓存会退化成逐视图 4 层类名分词（卡顿源）。
static NSString *FLEXingScoutAncestorChainKey(UIView *view) {
    UIView *cursor = view.superview;
    NSInteger depth = 0;
    NSMutableString *key = [NSMutableString string];
    while (cursor && depth < kScoutAncestorScanDepth) {
        [key appendString:NSStringFromClass(cursor.class) ?: @"?"];
        [key appendString:@"|"];
        cursor = cursor.superview;
        depth++;
    }
    return key;
}

/// D5：是否位于滚动 / 列表 / StackView 的保护子树内。业务列表内容不该用
/// 「浅宽子树」这条广告形态证据加分。
static BOOL FLEXingScoutIsInProtectedScrollContainer(UIView *view) {
    UIView *cursor = view.superview;
    NSInteger depth = 0;
    while (cursor && depth < 6) {
        if ([cursor isKindOfClass:UIScrollView.class] ||
            [cursor isKindOfClass:UIStackView.class]) return YES;
        cursor = cursor.superview;
        depth++;
    }
    return NO;
}

/// D12：只读反射 UIControl 的 target/action 名字，命中跳转 / 关闭类命名即记证据。
/// 不模拟点击、不触发任何方法、不 hook；纯手势或 block-based 控件返回 NO（未采集）。
static BOOL FLEXingScoutControlHasJumpOrCloseAction(UIView *view) {
    if (![view isKindOfClass:UIControl.class]) return NO;
    @try {
        UIControl *control = (UIControl *)view;
        static NSArray<NSString *> *tokens;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            tokens = @[@"openurl", @"appstore", @"itunes", @"landing", @"jump",
                       @"adclick", @"clickad", @"close", @"dismiss", @"skip"];
        });
        for (id target in control.allTargets) {
            NSArray<NSString *> *actions =
                [control actionsForTarget:target forControlEvent:UIControlEventTouchUpInside];
            for (NSString *action in actions) {
                NSString *lower = action.lowercaseString;
                for (NSString *token in tokens) {
                    if ([lower containsString:token]) return YES;
                }
            }
        }
    } @catch (NSException *exception) {
        (void)exception;
        return NO;
    }
    return NO;
}

/// D14：业务正向类名（导航 / 输入 / 播放器控制 / 评论 / 支付等）。
/// 只产出「不是广告」的证据，不反向用来找广告。
static BOOL FLEXingScoutClassNameIsBusinessPositive(NSString *name) {
    if (name.length == 0) return NO;
    NSString *lower = name.lowercaseString;
    for (NSString *token in FLEXingScoutBusinessClassTokens()) {
        if ([lower containsString:token]) return YES;
    }
    return NO;
}

/// 本次判定是否真的用上了新增维度（页头统计用，不参与打分）。
static BOOL FLEXingScoutProfileUsedMultiEvidence(FLEXingScoutProfile *p) {
    return p.standardAdSlot || p.systemUIHeight || p.ancestorAdSignal ||
           p.independentWindowEvidence || p.shallowWideSubtree || p.deepSubtree ||
           p.jumpOrCloseAction || p.businessPositive || p.crossHostRecurrence ||
           p.templateLargeImageBadge || p.templateCountdownClose ||
           p.templateSingleWebView || p.templateBareImageSlot ||
           p.sameClassSiblings >= kScoutSiblingTemplateMin;
}

/// 「大概率是广告」准入：只有建议屏蔽档（>=80）、无证据冲突、且能落盘为规则的画像
/// 才进入清单。观察 / 可疑 / 冲突 / 共用 Cell 的数据层建议都不列入，避免误伤。
/// 精准度加固：混合内容容器 / 通用复用容器 / 主窗口大面积内容宿主一律不进清单——
/// 它们子树里确实有广告，但整类隐藏会连正常内容一起抹掉。
static BOOL FLEXingScoutProfileAdmits(FLEXingScoutProfile *p) {
    if (!p) return NO;
    if (p.tier < FLEXingScoutTierRecommend) return NO;
    if (p.conflicted) return NO;
    if (p.mixedContent || p.genericContainer || p.broadContentHost) return NO;
    // D14 硬闸门：保护名单与业务正向类不进建议屏蔽档。分数侧还有 <=15 / <=40
    // 钳制兜底，这里再拦一道，保证任何补分路径都无法绕过。
    if (p.protectedView) return NO;
    // 业务正向词命中但类名明确属于已集成广告 SDK 时，以实测 SDK 证据为准（§4.4）。
    if (p.businessPositive && p.sdkName.length == 0 && !p.sdkIntegrated) return NO;
    if (p.action == FLEXingScoutActionTemporary ||
        p.action == FLEXingScoutActionDataLayerOnly) return NO;
    return YES;
}

/// 只有自定义类名才能作为精确锚点落盘：系统 / FLEX 通用类与宿主同类都不行，
/// 否则会生成一条命中全 App UILabel / UIImageView 的灾难性规则。
static BOOL FLEXingScoutAnchorClassUsable(NSString *className, NSString *hostClassName) {
    if (className.length == 0) return NO;
    if ([className isEqualToString:hostClassName]) return NO;
    return !FLEXingScoutClassExcluded(className);
}

/// 子树特征采集：一次 DFS 同时拿文本 / 跳过控件 / CTA / 大图 / 业务负面 / 可点特征，
/// 以及「广告信号落在哪些直接子分支」「哪些分支是正常内容」，用来区分
/// 「容器本身就是广告」与「容器里混了一个广告位」。
/// 深度、单视图节点数、全局节点数三重硬预算，避免全树扫描卡死主线程。
static void FLEXingScoutInspectSubtree(UIView *root, FLEXingScoutProfile *p, NSInteger *budget) {
    if (!root || !p || *budget <= 0) return;
    CGFloat screenW = MAX(1.0, CGRectGetWidth(UIScreen.mainScreen.bounds));
    CGFloat screenH = MAX(1.0, CGRectGetHeight(UIScreen.mainScreen.bounds));
    CGFloat hostCoverage = (CGRectGetWidth(root.bounds) / screenW) *
                           (CGRectGetHeight(root.bounds) / screenH);
    NSString *hostClass = NSStringFromClass(root.class);

    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
    NSMutableArray<NSNumber *> *depths = [NSMutableArray arrayWithObject:@0];
    // branch = 属于 root 的哪个直接子视图；-1 表示 root 自身。
    NSMutableArray<NSNumber *> *branches = [NSMutableArray arrayWithObject:@(-1)];
    NSMutableSet<NSNumber *> *adBranches = [NSMutableSet set];
    NSMutableSet<NSNumber *> *contentBranches = [NSMutableSet set];
    NSInteger used = 0;
    // D2 配方采样（只在深度 <=2 内统计，复用同一次 DFS，不新增遍历）：
    // 大图 + 角标 / 倒计时 + 右上关闭 / 单 WebView 子节点 / 纯图片标准位。
    BOOL hasLargeImageChild = NO, hasBadgeText = NO, hasCountdown = NO, hasCornerClose = NO;
    NSInteger webViewCount = 0;
    p.subtreeMaxDepth = 0;
    p.inProtectedScroll = FLEXingScoutIsInProtectedScrollContainer(root);

    while (stack.count > 0 && used < kScoutTextNodesPerView && *budget > 0) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        NSInteger d = depths.lastObject.integerValue;
        [depths removeLastObject];
        NSInteger branch = branches.lastObject.integerValue;
        [branches removeLastObject];
        used++;
        (*budget)--;
        p.subtreeNodeCount++;
        p.subtreeMaxDepth = MAX(p.subtreeMaxDepth, d);

        NSString *cn = NSStringFromClass(v.class);
        NSString *text = FLEXingScoutTextFromView(v);
        BOOL strongText = NO, cta = NO, skip = NO;
        BOOL negativeBoundary = text.length > 0 &&
            FLEXingScoutTextMatchesAny(text, FLEXingScoutNegativeBoundaryTexts(), NO);
        if (text.length > 0) {
            strongText = !negativeBoundary && FLEXingScoutTextMatchesAny(text, FLEXingScoutAdMarkerTexts(), YES);
            cta = !negativeBoundary && FLEXingScoutTextMatchesAny(text, FLEXingScoutCTATexts(), NO);
            // 倒计时剥离后的严格匹配补上「5s 跳过」这类真实跳过按钮；
            // 原有的宽松词表与倒计时形状判定保持不变。
            skip = !negativeBoundary && (FLEXingScoutTextMatchesAny(text, FLEXingScoutSkipTexts(), NO) ||
                   FLEXingScoutIsCountdownText(text) ||
                   FLEXingScoutTextMatchesStrictSkip(text));
            if (strongText) p.strongTextHits++;
            if (cta) p.ctaHits++;
            if (skip) p.skipHits++;
            // 关闭符号（× ✕ …）只用于定位目标，不推高分数，避免普通弹窗误入建议屏蔽档。
            if ((skip || FLEXingScoutTextLooksLikeSkipControl(text)) && !p.skipTarget) {
                p.skipTarget = FLEXingScoutSkipTarget(v, root);
            }
            if (text.length > 60 || negativeBoundary) p.negativeTextHits++;
            // D2：角标短文案 / 倒计时 / 右上角小关闭按钮（符号本身只定位不计分）。
            if (d <= kScoutTemplateMaxDepth) {
                if (!negativeBoundary && text.length <= 12 &&
                    FLEXingScoutTextMatchesAny(text, FLEXingScoutAdMarkerTexts(), YES)) {
                    hasBadgeText = YES;
                }
                if (FLEXingScoutIsCountdownText(text)) hasCountdown = YES;
                if (skip || FLEXingScoutTextLooksLikeSkipControl(text)) {
                    CGFloat vw = CGRectGetWidth(v.bounds);
                    CGFloat vh = CGRectGetHeight(v.bounds);
                    if (vw > 0 && vw <= 32 && vh > 0 && vh <= 32) {
                        CGRect inRoot = [v convertRect:v.bounds toView:root];
                        CGFloat rootW = CGRectGetWidth(root.bounds);
                        if (rootW > 0 &&
                            CGRectGetMinX(inRoot) > rootW * 0.62 &&
                            CGRectGetMinY(inRoot) < CGRectGetHeight(root.bounds) * 0.4) {
                            hasCornerClose = YES;
                        }
                    }
                }
            }
        }

        BOOL classSignal = (v == root)
            ? (p.sdkName.length > 0 || p.suspiciousClass)
            : ([FLEXingAdSDKPresets sdkNameForClassName:cn].length > 0 ||
               [FLEXingElementPriors isSuspiciousClassName:cn]);
        BOOL adNode = strongText || skip || cta || classSignal;
        if (adNode && branch >= 0) [adBranches addObject:@(branch)];

        // 正常内容节点：有实质文本 / 图片 / 业务控件，且自身完全不带广告信号。
        BOOL contentNode = NO;
        if (text.length > 2 && !adNode) { p.contentTextNodes++; contentNode = YES; }
        if ([v isKindOfClass:UIImageView.class] && CGRectGetWidth(v.bounds) > 40) {
            p.contentImageNodes++;
            contentNode = YES;
        }
        if ([v isKindOfClass:UIImageView.class] &&
            CGRectGetWidth(v.bounds) > 120 && CGRectGetHeight(v.bounds) > 120) {
            p.hasLargeImage = YES;
            if (d > 0 && d <= kScoutTemplateMaxDepth) hasLargeImageChild = YES;
        }
        if (d > 0 && d <= kScoutTemplateMaxDepth &&
            ([cn hasSuffix:@"WKWebView"] || [cn isEqualToString:@"UIWebView"])) {
            webViewCount++;
        }
        // D12：只读 target/action 名字，不调用、不模拟点击。
        if (d <= 1 && !p.jumpOrCloseAction &&
            FLEXingScoutControlHasJumpOrCloseAction(v)) {
            p.jumpOrCloseAction = YES;
        }
        if ([v isKindOfClass:UIControl.class] || v.gestureRecognizers.count > 0) p.tappable = YES;
        if (FLEXingScoutIsHighValueBusinessView(v)) {
            p.highValueBusiness = YES;
            p.businessControlHits++;
            contentNode = YES;
        }
        if (contentNode && branch >= 0) [contentBranches addObject:@(branch)];

        // 精确锚点：含广告信号、自定义类名、占比明显小于宿主的子视图。
        // 优先取最浅的命中节点，同层取覆盖更大的，避免只隐藏「广告」两字的
        // 小 label 而把广告素材留在屏幕上，也避免锚点自己又是一整屏。
        if (adNode && v != root && FLEXingScoutAnchorClassUsable(cn, hostClass)) {
            CGFloat cov = (CGRectGetWidth(v.bounds) / screenW) *
                          (CGRectGetHeight(v.bounds) / screenH);
            if (cov <= kScoutAnchorMaxCoverage && cov < hostCoverage * 0.6) {
                BOOL better = !p.preciseAdAnchor || d < p.preciseAnchorDepth ||
                              (d == p.preciseAnchorDepth && cov > p.preciseAnchorCoverage);
                if (better) {
                    p.preciseAdAnchor = v;
                    p.preciseAnchorCoverage = cov;
                    p.preciseAnchorDepth = d;
                }
            }
        }

        if (d >= kScoutTextDepth) continue;
        NSInteger idx = 0;
        for (UIView *sub in v.subviews) {
            NSInteger childBranch = (v == root) ? idx : branch;
            [stack addObject:sub];
            [depths addObject:@(d + 1)];
            [branches addObject:@(childBranch)];
            idx++;
        }
    }
    p.adBranchCount = (NSInteger)adBranches.count;
    p.contentBranchCount = (NSInteger)contentBranches.count;
    // 配方与形态只在「已扫描到的子树」上判定：DFS 被硬预算截断时按现有部分计分，
    // 不因截断整体判负（对应设计文档 §3.5 的异常分支）。
    p.templateLargeImageBadge = hasLargeImageChild && hasBadgeText;
    p.templateCountdownClose = hasCountdown && hasCornerClose;
    p.templateSingleWebView = (webViewCount == 1 && p.subviewCount <= 2 &&
                               p.subtreeMaxDepth <= 2);
    p.templateBareImageSlot = (p.standardAdSlot && p.subtreeMaxDepth <= 1 &&
                               p.strongTextHits == 0);
    p.shallowWideSubtree = (p.subtreeMaxDepth <= kScoutShallowSubtreeDepth &&
                            p.subtreeNodeCount <= kScoutShallowSubtreeNodes &&
                            !p.inProtectedScroll);
    p.deepSubtree = (p.subtreeNodeCount >= kScoutDeepSubtreeNodes &&
                     p.contentTextNodes >= kScoutMinContentNodes);
}

/// 是否值得做深挖（文本子树采集）。只挑有信号或处于关键层级的视图，控制成本。
static BOOL FLEXingScoutProfileWorthDeepScan(FLEXingScoutProfile *p) {
    if (!p) return NO;
    // 【优化点】不再只依赖类名/SDK/几何特征。启动时间线、广告模板、
    // 祖先链和列表结构异常也可单独触发深挖，减少未知广告组件漏检。
    return p.suspiciousClass || p.externalIntelClass || p.sdkName.length > 0 || p.sdkIntegrated ||
           p.fullScreen || p.bannerShaped || p.floating || p.inCell ||
           p.highWindowLevel || p.separateWindow || p.depth <= 2 ||
           p.launchClassToken || p.templateCountdownClose ||
           p.templateLargeImageBadge || p.templateSingleWebView ||
           p.templateBareImageSlot || p.standardAdSlot ||
           p.independentWindowEvidence || p.ancestorAdSignal ||
           p.shallowWideSubtree || p.crossHostRecurrence;
}

/// 多维打分 + 类型分类 + 分档 + 动作决策。
/// 对齐设计文档 §4.2：强证据与负面证据同时命中时把置信度钳制到 <=59（转人工复核）。
static void FLEXingScoutEvaluateProfile(FLEXingScoutProfile *p,
                                        NSInteger totalCells,
                                        NSDictionary<NSString *, NSNumber *> *signatureCounts,
                                        NSDictionary<NSString *, NSSet<NSString *> *> *classSignatures) {
    NSMutableArray<NSString *> *reasons = [NSMutableArray array];
    NSMutableArray<NSString *> *negatives = [NSMutableArray array];
    NSInteger score = 0;
    BOOL hasStrong = NO;

    // ── 正面证据 ──────────────────────────────────────────────────────────
    if (p.strongTextHits > 0) {
        score += 40; hasStrong = YES;
        [reasons addObject:@"文本含广告 / 推广 / 赞助 / Sponsored 标识"];
    }
    if (p.sdkIntegrated) {
        score += hasStrong ? 8 : 38; hasStrong = YES;
        [reasons addObject:@"命中已集成广告 SDK 的真实类"];
    }
    if (p.sdkName.length > 0) {
        score += 22;
        [reasons addObject:[NSString stringWithFormat:@"类名命中广告 SDK 前缀（%@）", p.sdkName]];
    }
    if (p.suspiciousClass) {
        score += 18;
        [reasons addObject:@"类名含广告词（CamelCase 整词判定）"];
    }
    if (p.externalIntelClass) {
        score += 25;
        [reasons addObject:@"命中用户导入的 App 专属类名情报（仅候选先验，未启用执行规则）"];
    }
    if (p.skipHits > 0) {
        score += 30; hasStrong = YES;
        [reasons addObject:@"存在跳过 / 倒计时 / 关闭控件"];
    }
    if (p.ctaHits > 0) {
        score += 18;
        [reasons addObject:@"存在强转化 CTA（立即下载 / 查看详情 / Install 等）"];
    }
    // ── 启动广告（开屏）：整屏形态 + 跳过 / 倒计时，或开屏专用类名 ──────────
    // 开屏是最该判、也最好判的一类：整屏单层、必须有跳过 / 倒计时、类名基本落在
    // Splash / Launch / StartView / ColdStart / 广告 SDK 开屏类上。旧逻辑把它绑死在
    // 「独立窗口 / 高层级」上，凡是在主 window 里铺满整屏渲染的开屏（国内 App 常见）
    // 全部掉进观察档，探索页根本看不到启动广告建议。
    BOOL launchGeometry = (p.fullScreen || p.areaRatio >= kScoutLaunchCoverage) &&
                          !p.inProtectedScroll && !p.inCell;
    BOOL launchSkipSignal = (p.skipHits > 0 || p.templateCountdownClose);
    BOOL launchEvidence = (launchGeometry && (launchSkipSignal || p.launchClassToken)) ||
                          (p.launchClassToken && p.skipHits > 0);
    if (launchEvidence) {
        score += launchSkipSignal ? 26 : 18;
        hasStrong = YES;
        [reasons addObject:launchSkipSignal
            ? @"开屏形态：整屏 + 跳过 / 倒计时控件"
            : @"开屏形态：整屏 + 开屏专用类名"];
    }
    if (p.launchClassToken) {
        // 类名旁证：单独只给少量分，避免把 WelcomeViewController 之类正常页面当广告；
        // 与整屏 / 跳过联合命中时会把开屏稳稳推到推荐档。
        score += 14;
        [reasons addObject:@"类名命中开屏命名（Splash / Launch / StartView 等）"];
    }
    // 明显的广告：SDK 类 + 广告标识文本同时命中，直接抬到推荐档（原本 78 分悬在
    // 推荐线附近，补 6 分消除边界抖动）。
    if (p.sdkIntegrated && p.strongTextHits > 0) {
        score += 6;
        [reasons addObject:@"广告 SDK 类且文本带广告标识（强特征叠加）"];
    }
    if (p.inCell && p.cellSignature.length > 0 && totalCells >= 4) {
        NSInteger count = [signatureCounts[p.cellSignature] integerValue];
        if (count > 0 && count <= MAX(1, totalCells / 6)) {
            score += 20;
            [reasons addObject:@"与同级多数 Cell 结构差异明显（异构广告模板）"];
        }
    }
    if (p.fullScreen && (p.separateWindow || p.highWindowLevel)) {
        score += 22;
        [reasons addObject:@"独立窗口 / 高层级全屏遮罩"];
    } else if (p.bannerShaped) {
        score += 20;
        [reasons addObject:@"符合横幅广告尺寸特征（通栏、贴边、固定高度）"];
    } else if (p.floating && p.tappable) {
        score += 16;
        [reasons addObject:@"可交互悬浮小窗"];
    }
    if (p.hasLargeImage && p.fullScreen) {
        score += 8;
        [reasons addObject:@"全屏大图广告素材"];
    } else if (p.hasLargeImage && (p.bannerShaped || p.floating || p.inCell)) {
        // 横幅 / 悬浮 / 信息流里的整块大图素材同样是常见广告形态。
        score += 6;
        [reasons addObject:@"子树含大图广告素材"];
    }
    if (p.edgeAligned && (p.bannerShaped || p.floating)) {
        // 通栏 banner 贴顶/贴底、悬浮小窗贴边，是比单纯尺寸更强的布局特征。
        score += 6;
        [reasons addObject:@"贴边布局（顶部/底部通栏或边缘悬浮小窗）"];
    }

    // ── 多维证据补分（设计文档 §十一，批次 4a′）──────────────────────────
    // 上面所有既有正向分数保持不动；这里只做「必须有联合证据才生效」的有限补分。
    // 刻意不设置 hasStrong：弱维度不改变冲突钳制 (<=59) 的判定基础。
    BOOL hasBaseAdEvidence = (p.strongTextHits > 0 || p.skipHits > 0 || p.ctaHits > 0 ||
                              p.sdkName.length > 0 || p.suspiciousClass || p.externalIntelClass || p.sdkIntegrated ||
                              p.ancestorAdSignal || p.bannerShaped || p.floating ||
                              p.fullScreen || p.templateLargeImageBadge || p.templateCountdownClose);
    BOOL semanticOrSDK = (p.strongTextHits > 0 || p.skipHits > 0 || p.ctaHits > 0 ||
                          p.sdkName.length > 0 || p.sdkIntegrated || p.suspiciousClass ||
                          p.ancestorAdSignal);
    BOOL compositionHit = (p.templateLargeImageBadge || p.templateCountdownClose);

    if (p.standardAdSlot && hasBaseAdEvidence) {
        score += 8;
        [reasons addObject:@"尺寸命中标准广告位（±4pt）"];
    }
    if (compositionHit) {
        score += 10;
        [reasons addObject:@"内部元素组成命中广告模板配方（大图+角标 / 倒计时+右上关闭）"];
    } else if (p.templateSingleWebView && semanticOrSDK) {
        score += 4;
        [reasons addObject:@"单 WebView 子节点配方（有语义 / SDK 旁证）"];
    } else if (p.templateSingleWebView) {
        // §4.4：单 WKWebView 无语义 / SDK 证据时降权 50%，只贡献观察档分数。
        score += 2;
        [reasons addObject:@"单 WebView 子节点（无语义旁证，证据已降权 50%）"];
    } else if (p.templateBareImageSlot && hasBaseAdEvidence) {
        score += 4;
        [reasons addObject:@"纯图片占位 + 标准广告位尺寸"];
    }
    // D1 与 D11 互斥取高：自身已是 SDK 类时不再叠加祖先链信号，避免重复加权。
    if (p.ancestorAdSignal && p.sdkName.length == 0 && !p.sdkIntegrated) {
        score += 8;
        [reasons addObject:@"祖先链命中广告 SDK / 广告命名"];
    }
    // D4：独立窗口不能单独成立（§8），必须 D1/D2/D10/D11 任一同时命中。
    if (p.independentWindowEvidence && (semanticOrSDK || compositionHit)) {
        score += 6;
        [reasons addObject:@"独立 / 高层级窗口，且同时命中类名或语义证据"];
    }
    if (p.shallowWideSubtree && !p.inProtectedScroll && hasBaseAdEvidence) {
        score += 4;
        [reasons addObject:@"浅宽子树（≤3 层 / ≤12 节点），不在滚动列表内"];
    }
    if (p.jumpOrCloseAction) {
        score += 6;
        [reasons addObject:@"控件 target/action 指向跳转或关闭类方法（只读反射）"];
    }
    if (p.crossHostRecurrence && hasBaseAdEvidence) {
        score += 5;
        [reasons addObject:@"同帧出现于多个不同宿主 VC 分支（弱证据，非跨页面复现）"];
    }

    // ── 负面证据 ──────────────────────────────────────────────────────────
    if (p.protectedView) {
        score -= 50;
        [negatives addObject:@"位于系统关键容器 / 保护名单（导航栏、TabBar 等）"];
    }
    if (p.highValueBusiness) {
        score -= 50;
        [negatives addObject:@"子树含输入框 / 滑块 / 播放器控制栏等业务控件"];
    }
    if (p.negativeTextHits > 0 && !launchEvidence) {
        // 开屏上的广告语 / 文案本来就可能很长，不按「长正文 = 业务内容」扣分。
        score -= 25;
        [negatives addObject:@"子树含长正文文本"];
    }
    BOOL rootLike = (p.depth <= 1 && !p.separateWindow && p.subviewCount > 4 &&
                     p.strongTextHits == 0 && p.skipHits == 0 && p.ctaHits == 0 &&
                     !launchEvidence);
    if (rootLike) {
        score -= 30;
        [negatives addObject:@"疑似页面根视图（承载主业务交互）"];
    }

    // ── 精准度：识别「子树里有广告、容器本身却承载正常内容」的混合容器 ──────
    // 实测 NBContainerView：名称不含广告词、几乎占满全屏、前后上下同类名重复，
    // 子树里确实有一个广告位。旧逻辑把子树信号全算到容器头上，直接生成整类
    // 隐藏规则，正常内容一起被抹掉。这里从三个维度同时判定：
    //   ① 名称证据弱（不是 SDK 类 / 不含广告词）  ② 主窗口内的大面积内容宿主
    //   ③ 同类名重复 / 同父兄弟同类 + 广告与正常内容分布在不同分支
    // 名称已有明确广告证据、或位于独立窗口 / 高层级的真开屏、插屏不受影响。
    BOOL weakName = !(p.sdkName.length > 0 || p.sdkIntegrated || p.suspiciousClass);
    BOOL mainHost = (p.areaRatio >= kScoutBroadHostCoverage &&
                     !p.separateWindow && !p.highWindowLevel);
    BOOL contentRich = (p.contentTextNodes >= kScoutMinContentNodes ||
                        p.businessControlHits > 0 || p.contentImageNodes >= 3);
    // 开屏不受这套降权约束：整屏开屏在主窗口里同样满足「面积大 + 含图片」，
    // 但它本身就是纯广告页，按混合容器扣分会把唯一的启动广告建议扣没。
    if (!p.preciseTarget && !launchEvidence) {
        // 三条都要「确实承载了正常内容」才拒绝：纯广告素材的全屏遮罩、只有一个
        // 图标的小 banner 不会因为占比大或类名重复就被误拒。
        p.broadContentHost = weakName && mainHost && contentRich;
        p.genericContainer = weakName && contentRich &&
            (p.sameClassInstances >= kScoutGenericInstanceMin ||
             p.sameClassMaxSiblings >= 2);
        p.mixedContent = weakName && contentRich &&
            ((p.adBranchCount >= 1 && p.contentBranchCount >= 2) ||
             (p.broadContentHost && p.subtreeNodeCount >= 4));
    }
    if (p.broadContentHost) {
        score -= 40;
        [negatives addObject:@"主窗口内接近全屏的内容宿主，整类隐藏会带走正常内容"];
    }
    if (p.genericContainer) {
        score -= 35;
        [negatives addObject:[NSString stringWithFormat:
            @"同类容器重复 %ld 次 / 同父兄弟 %ld 个，属通用或复用模板",
            (long)p.sameClassInstances, (long)p.sameClassMaxSiblings]];
    }
    if (p.mixedContent) {
        score -= 45;
        [negatives addObject:@"广告与正常内容混排，只能屏蔽其中的广告子视图"];
    }

    // 多维证据的负面闸门：都放在 genericContainer 判定之后，避免与既有
    // 「通用复用模板 -35」重复扣分。这是本轮防误杀的主要增益来源。
    if (p.deepSubtree && !launchEvidence) {
        score -= 12;
        [negatives addObject:@"子树节点多且含多条正文，更像完整业务模块"];
    }
    // 名称证据弱才按「模板复用」降权：SDK 明确的多个同类广告位不能被误拒。
    if (p.sameClassSiblings >= kScoutSiblingTemplateMin && !p.genericContainer &&
        p.sdkName.length == 0 && !p.sdkIntegrated) {
        score -= 15;
        [negatives addObject:[NSString stringWithFormat:
            @"同层同类兄弟 %ld 个，属模板复用组件", (long)p.sameClassSiblings]];
    }
    // 无强证据时才按系统控件高度降权：高度 88pt 的横幅广告不受影响。
    if (p.systemUIHeight && !p.standardAdSlot && p.strongTextHits == 0 &&
        p.skipHits == 0 && p.sdkName.length == 0) {
        score -= 6;
        [negatives addObject:@"高度接近系统导航栏 / TabBar / 状态栏"];
    }

    // ── 不明朗候选降档 ────────────────────────────────────────────────────
    // 只靠几何 / 形态（横幅尺寸、悬浮小窗、贴边、大图、异构模板）撑起来的候选，
    // 完全相同地也长在正常模块上；没有类名语义、SDK、广告文本、跳过控件、开屏命名
    // 之一时一律不给推荐档，只留观察 / 临时隐藏。这是「明显广告优先、模糊的降权」
    // 的落点，避免为了多抓几个把误杀率一起抬上去。
    BOOL hasSemanticEvidence = (p.strongTextHits > 0 || p.skipHits > 0 || p.ctaHits > 0 ||
                                p.sdkName.length > 0 || p.sdkIntegrated ||
                                p.suspiciousClass || p.ancestorAdSignal ||
                                p.launchClassToken);
    if (!hasSemanticEvidence) score = MIN(score, 59);

    BOOL conflicted = (hasStrong && negatives.count > 0);
    if (conflicted) score = MIN(score, 59);
    score = MAX(0, MIN(100, score));
    // D14 硬闸门放在最后，不受任何补分或其它维度影响。
    if (p.protectedView) score = MIN(score, FLEXingScoutProtectedClamp);
    if (p.businessPositive && p.sdkName.length == 0 && !p.sdkIntegrated) {
        score = MIN(score, FLEXingScoutBusinessClamp);
    }

    // ── 类型分类 ──────────────────────────────────────────────────────────
    FLEXingAdType type = FLEXingAdTypeEmbedded;
    if (p.fullScreen && (p.separateWindow || p.highWindowLevel) && p.skipHits > 0) {
        type = FLEXingAdTypeLaunch;
    } else if (launchEvidence && (p.launchClassToken || p.skipHits > 0)) {
        // 主窗口内整屏渲染的开屏同样归到 Launch：动作走「跳过控件」，
        // 与独立窗口开屏一致，探索页会出现在「启动广告」分组里。
        type = FLEXingAdTypeLaunch;
    } else if (p.fullScreen && (p.separateWindow || p.highWindowLevel) && !rootLike) {
        type = FLEXingAdTypeInterstitial;
    } else if (p.inCell || p.reusableCell) {
        type = FLEXingAdTypeFeed;
    } else if (p.bannerShaped) {
        type = FLEXingAdTypeBanner;
    } else if (p.floating && p.tappable) {
        type = FLEXingAdTypeFloating;
    } else if (p.skipHits > 0 && p.fullScreen) {
        type = FLEXingAdTypeLaunch;
    } else {
        type = FLEXingScoutClassAdType(p.className);
    }
    if (type == FLEXingAdTypeNone) type = FLEXingAdTypeEmbedded;

    // ── 分档 ──────────────────────────────────────────────────────────────
    FLEXingScoutTier tier = score >= 80 ? FLEXingScoutTierRecommend
                          : score >= 60 ? FLEXingScoutTierSuspect
                                        : FLEXingScoutTierObserve;

    // ── 动作决策（关键：信息流共用 Cell 类绝不生成类级规则，避免复用误杀）──
    FLEXingScoutAction action;
    if (tier == FLEXingScoutTierObserve || conflicted) {
        action = FLEXingScoutActionTemporary;
    } else if (type == FLEXingAdTypeFeed) {
        BOOL dedicated = [FLEXingAdControlHeuristics classNameLooksLikeAdRelated:p.className];
        NSSet<NSString *> *sigs = classSignatures[p.className];
        BOOL shared = !dedicated || (p.inCell && sigs.count > 1);
        action = shared ? FLEXingScoutActionDataLayerOnly : FLEXingScoutActionCollapseCell;
    } else if (type == FLEXingAdTypeLaunch || type == FLEXingAdTypeInterstitial) {
        action = FLEXingScoutActionSkipControl;
    } else {
        action = FLEXingScoutActionPersistentHide;
    }

    p.score = score;
    p.adType = type;
    p.tier = tier;
    p.action = action;
    p.conflicted = conflicted;
    p.reasons = reasons;
    p.negativeReasons = negatives;
}

#pragma mark - 规则 / 分组模型

/// 判断已有规则是否与新建规则同动作同参数（用于避免重复生成）。
static BOOL FLEXingRuleMatchesSuggestion(FLEXingRule *existing, FLEXingRule *rule) {
    if (!existing || !rule) return NO;
    if (existing.action != rule.action) return NO;
    if (existing.valueType != rule.valueType) return NO;
    if (existing.argumentIndex != rule.argumentIndex) return NO;
    NSString *a = existing.value ?: @"";
    NSString *b = rule.value ?: @"";
    return [a isEqualToString:b];
}

@interface FLEXingGlobalAdGroup : NSObject
@property (nonatomic, copy) NSString *className;
@property (nonatomic, copy, nullable) NSString *sdkName;
/// 强引用：清扫需要立即操作这些视图，页面关闭前不让它们被回收。
@property (nonatomic, strong) NSMutableArray<UIView *> *views;
/// 是否已经存在同类生效规则（规则页联动标识）。
@property (nonatomic) BOOL hasExistingRule;
/// 是否存在同类规则但全部处于停用状态（用于展示「已停用」）。
@property (nonatomic) BOOL hasDisabledRule;
/// 是否已有覆盖本组结构签名的精准规则（只标记本位置，不等于整类已处理）。
@property (nonatomic) BOOL hasPreciseRule;
/// 是否已有作用于该类的 L1 方法规则（启用中）：全局类 / 规则编辑器 / 方法规则都算「已在规则」。
@property (nonatomic) BOOL hasMethodRule;
/// 当前界面未出现的静态类（从运行时类表推断），没有可即时操作的视图。
@property (nonatomic) BOOL isStatic;
/// 运行时协议 / 成员指纹确认的开屏广告宿主容器（如 BS_AppGuideView）。
/// 宿主整页隐藏比拦 SDK 子视图方法更彻底：广告和残留启动图会一起消失。
@property (nonatomic) BOOL isLaunchHost;
/// 同一广告实例里被识别为主干的节点；其子树内的广告视图都作为分支折叠。
@property (nonatomic) BOOL isTrunk;
@property (nonatomic, copy) NSString *trunkClassName;
// ── 新增：打分 / 分类 / 分档 / 动作 ──
@property (nonatomic) FLEXingAdType adType;
@property (nonatomic) NSInteger score;
@property (nonatomic) FLEXingScoutTier tier;
@property (nonatomic) FLEXingScoutAction action;
@property (nonatomic, copy) NSArray<NSString *> *reasons;
@property (nonatomic, copy) NSArray<NSString *> *negativeReasons;
@property (nonatomic) BOOL conflicted;
@property (nonatomic) BOOL isReusableCell;
@property (nonatomic) BOOL versionReview;
@property (nonatomic) CGFloat screenCoverage;
@property (nonatomic, weak, nullable) UIView *skipTarget;
// 精准度：该组是混合内容宿主，还是从混合容器下钻得到的精确广告子视图。
@property (nonatomic) BOOL broadHost;
@property (nonatomic) BOOL preciseTarget;
@property (nonatomic, copy, nullable) NSString *preciseFromClass;
@end

@implementation FLEXingGlobalAdGroup
- (instancetype)init {
    self = [super init];
    if (self) {
        _views = [NSMutableArray array];
        _reasons = @[];
        _negativeReasons = @[];
        _adType = FLEXingAdTypeEmbedded;
        _action = FLEXingScoutActionTemporary;
    }
    return self;
}
@end

/// 全局方法/数据控制点：按类聚合的建议。
@interface FLEXingGlobalAdMethodGroup : NSObject
@property (nonatomic, copy) NSString *className;
@property (nonatomic) FLEXingAdControlRole role;
@property (nonatomic) NSInteger authority;
@property (nonatomic, strong) NSMutableArray<FLEXingAdControlSuggestion *> *suggestions;
@property (nonatomic) NSInteger addedCount;
/// 已存在但处于停用状态的方法规则数（用于展示「已停用」）。
@property (nonatomic) NSInteger disabledAddedCount;
@end

@implementation FLEXingGlobalAdMethodGroup
- (instancetype)init {
    self = [super init];
    if (self) { _suggestions = [NSMutableArray array]; }
    return self;
}
@end

#pragma mark - Controller 私有状态

@interface FLEXingGlobalAdScoutController () <UIDocumentPickerDelegate>
@property (nonatomic, copy) NSArray<FLEXingGlobalAdGroup *> *groups;
@property (nonatomic, copy) NSArray<FLEXingGlobalAdMethodGroup *> *methodGroups;
@property (nonatomic, copy) NSArray<FLEXingGlobalAdGroup *> *staticGroups;
@property (nonatomic, copy) NSString *bundleID;
@property (nonatomic, copy) NSString *appVersion;
@property (nonatomic) NSInteger scannedViewCount;
@property (nonatomic) NSInteger scannedClassCount;
@property (nonatomic) BOOL allSelected;
@property (nonatomic) BOOL didShowEmptyAlert;
// 批量选择走 iOS 13+ 原生多选交互（与 MethodPicker / 管理 App 规则列表一致）：
// 两指拖动或长按行拖动连续选择，编辑态下沿左侧勾选框单指滑选，轻点逐行单选。
// 不挂任何自定义手势——自定义 LongPress / Pan 会抢占原生 MultipleSelectionInteraction。
@property (nonatomic, strong) UIBarButtonItem *cleanItem;
@property (nonatomic, strong) UIBarButtonItem *selectAllItem;
/// 「潜在广告类」分区专用全选：固定在底部工具栏「清扫选中」左侧，只勾本区，
/// 不并入顶部「全选清单」，避免一次性把未出现在界面上的类名全塞进清扫。
@property (nonatomic, strong) UIBarButtonItem *staticSelectAllItem;
@property (nonatomic, strong) UIBarButtonItem *reportItem;
@property (nonatomic, strong) UIBarButtonItem *adSkipFallbackItem;
@property (nonatomic, strong) UILabel *headerLabel;
@property (nonatomic, copy) NSString *headerText;
@property (nonatomic, copy) NSString *baseHeaderText;
@property (nonatomic, copy) NSString *externalIntelLine;
@property (nonatomic, strong, nullable) UIDocumentPickerViewController *externalIntelPicker;
/// header 布局幂等状态：记录上一次真正应用过的宽度 / 文本 / 高度。
/// viewDidLayoutSubviews 与 tableHeaderView 赋值会互相触发布局，缺少这层判断会
/// 形成主线程布局反馈死循环（表现为点开 ads 后整个界面卡死、按钮无响应）。
@property (nonatomic) CGFloat lastHeaderWidth;
@property (nonatomic) CGFloat lastHeaderHeight;
@property (nonatomic, copy) NSString *lastAppliedHeaderText;
/// 进度文案按时间节流，避免每一批扫描都重排 tableView。
@property (nonatomic) NSTimeInterval lastHeaderRefresh;
@property (nonatomic) NSInteger lastHeaderStage;
/// 页面在扫描启动前就被关闭时，排队的那次 _startScan 必须放弃。
@property (nonatomic) BOOL pageDismissed;
/// D7/D8/D9 深度扫描观察窗：用户手动开启、45 秒有界、关闭页面即解除。
@property (nonatomic, strong, nullable) FLEXingNavigationObservationSession *observationSession;
@property (nonatomic, strong, nullable) UIBarButtonItem *deepScanItem;
@property (nonatomic, copy, nullable) NSString *observationSummary;
@property (nonatomic) NSInteger countBehaviorEvidence;
/// 分组详情里的 14 维评分文案缓存（按类名），避免滚动时反复跑整树评分。
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *dimensionScoreCache;
/// 2026-12 审查：视图 / 数据 / 配置三类候选。evidenceRows 是最后一个分区的扁平行：
/// @{ kind(summary/data/config/action), title, detail, tone, path?, disabled?, action? }。
/// 该分区只读展示，不参与多选清扫；配置行可按路径停用 / 恢复改写做 A/B 验证。
@property (nonatomic, copy) NSArray<NSDictionary<NSString *, id> *> *evidenceRows;
- (void)_rebuildEvidenceRows;
- (BOOL)_isEvidenceSection:(NSInteger)section;
- (void)_presentExternalIntelDocumentPicker;
- (void)_generateExternalIntelDrafts;
- (void)_confirmExternalIntelExecutionToggle:(BOOL)enable;

// 扫描状态（分批让出主线程 + 可取消 + 超时自动停止）
@property (nonatomic) BOOL scanning;
@property (nonatomic) BOOL scanCancelled;
@property (nonatomic) FLEXingScoutStage scanStage;
@property (nonatomic) NSInteger scanCursor;
@property (nonatomic) NSTimeInterval scanStart;
@property (nonatomic) NSInteger scanTextBudget;
@property (nonatomic) NSInteger scanTotalCells;
@property (nonatomic) CGFloat screenWidth;
@property (nonatomic) CGFloat screenHeight;
@property (nonatomic, strong) NSMutableArray<UIView *> *scanStack;
@property (nonatomic, strong) NSHashTable<UIView *> *scanSeen;
@property (nonatomic, strong) NSMutableArray<FLEXingScoutProfile *> *scanProfiles;
@property (nonatomic, strong) NSMutableArray<FLEXingScoutProfile *> *scanCandidates;
@property (nonatomic, strong) NSMutableArray<UIView *> *scanListContainers;
@property (nonatomic, strong) NSMutableArray<UIView *> *scanLaunchRoots;
@property (nonatomic, strong) NSMutableOrderedSet<NSString *> *scanListHostClasses;
@property (nonatomic, strong) NSMutableSet<NSString *> *scanLaunchClassNames;
@property (nonatomic, strong) NSMutableSet<NSString *> *scanLiveClassNames;
// 精准度统计：同类名实例数、同一父视图下同类兄弟最大数、被拒的混合容器类名。
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *scanClassInstanceCounts;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *scanClassSiblingMax;
/// D9 弱近似：类名 → 同帧出现过的宿主 VC 类名集合（评估阶段只读，不跨页面）。
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableSet<NSString *> *> *scanClassHostVCs;
/// 祖先链签名 → 是否含广告信号，避免单帧内重复做 4 层类名分词。
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *scanAncestorSignalCache;
@property (nonatomic, strong) NSMutableSet<NSString *> *scanRejectedHostClasses;
@property (nonatomic, strong) NSMutableSet<NSString *> *scanPreciseClasses;
@property (nonatomic) NSInteger scanPreciseCount;
@property (nonatomic, copy) NSArray<NSString *> *staleHostRuleNames;
@property (nonatomic, strong) NSSet<NSString *> *sdkIntegratedClasses;
/// 用户导入的外部情报里，本 App 相关的广告类名（已去掉方法前缀 '+'）。
@property (nonatomic, strong) NSSet<NSString *> *externalIntelClassNames;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *cellSignatureCounts;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableSet<NSString *> *> *cellClassSignatures;
@property (nonatomic, strong) NSMutableDictionary<NSString *, FLEXingGlobalAdGroup *> *scanGroupsByClass;

// 统计
@property (nonatomic) NSInteger countLaunch;
@property (nonatomic) NSInteger countBanner;
@property (nonatomic) NSInteger countFeed;
@property (nonatomic) NSInteger countInterstitial;
@property (nonatomic) NSInteger countFloating;
@property (nonatomic) NSInteger countEmbedded;
@property (nonatomic) NSInteger countRecommend;
@property (nonatomic) NSInteger countSuspect;
@property (nonatomic) NSInteger countObserve;
@property (nonatomic) NSInteger countConflict;
@property (nonatomic) NSInteger countPrecise;
@property (nonatomic) NSInteger countRejectedHost;
/// 启动广告视图项按实例合并掉的数量（同类族子视图不再各占一行）。
@property (nonatomic) NSInteger countMergedLaunchGroups;
/// 本次收敛出的启动链路方法（≤3 条）的 "类名|selector" 键。
/// 用途：a) 清扫阶段据此判定已有「方法级根除」，不再写多余的类级隐藏规则；
///       b) 默认勾选只勾这 3 个关键点；c) 潜在类分区按链路类名折叠。
@property (nonatomic, strong) NSMutableSet<NSString *> *launchMethodKeys;
/// 启动链路涉及的类名家族（含 Imp / Mediator / Adapter 等中转层）。
@property (nonatomic, strong) NSSet<NSString *> *launchChainFamilies;
/// 「潜在广告类」分区里被折叠掉的开屏类数量（只保留 ≤3 条代表）。
@property (nonatomic) NSInteger countStaticLaunchCollapsed;
/// 运行时元数据识别出的开屏宿主（如 BS_AppGuideView），会提升为主清单的关键点。
@property (nonatomic, strong) NSArray<FLEXingGlobalAdGroup *> *launchHostGroups;
/// 开屏宿主类名集合：用于默认勾选、抑制子视图行与 SDK 方法链路默认项。
@property (nonatomic, copy) NSSet<NSString *> *launchHostClassNames;
/// 按「主干-分支」折叠掉的广告视图项数量（信息流 / 横幅 / 插屏通用）。
@property (nonatomic) NSInteger countCollapsedBranchGroups;
/// 多维证据（批次 4a′）实际介入了几次候选判定，用于页头反馈。
@property (nonatomic) NSInteger countMultiEvidence;
@property (nonatomic) NSTimeInterval scanElapsed;

- (void)_refreshAppliedState;
- (void)_updateStaticSelectAllItem;
- (NSArray<NSIndexPath *> *)_staticSelectableIndexPaths;
/// 备用跳过在当前 bundle 的最终生效值（App 覆盖 > 总开关 > NO）。
- (BOOL)_adSkipFallbackEnabled;
- (NSInteger)_existingViewRuleStateForClass:(NSString *)className rules:(NSArray<FLEXingRule *> *)rules;
- (NSInteger)_existingMethodRuleStateForClass:(NSString *)className rules:(NSArray<FLEXingRule *> *)rules;
- (void)_applicationDidBecomeActive:(NSNotification *)notification;
- (BOOL)_isStaticSection:(NSInteger)section;
/// 静态候选是否还能被勾选清扫：已加入（视图 / 精准 / 方法）或已停用的类只展示状态，不再重复建规则。
- (BOOL)_isStaticGroupSelectable:(FLEXingGlobalAdGroup *)group;
- (BOOL)_isSelectableIndexPath:(NSIndexPath *)indexPath;
- (void)_rulesDidChange;
- (void)_applyRulesSnapshot:(NSArray<FLEXingRule *> *)rules;
- (BOOL)_hasExistingPreciseRuleForGroup:(FLEXingGlobalAdGroup *)group
                                  rules:(NSArray<FLEXingRule *> *)rules;
- (void)_addListHostClass:(id)object to:(NSMutableOrderedSet<NSString *> *)set;
@end

@implementation FLEXingGlobalAdScoutController

+ (instancetype)scoutController {
    // 扫描改为 viewDidLoad 后分批异步进行（可显示进度 / 可取消 / 不卡主线程）。
    return [[self alloc] initWithStyle:UITableViewStyleInsetGrouped];
}

- (BOOL)_adSkipFallbackEnabled {
    return FLEXingIsAdSkipFallbackEnabledForBundle(self.bundleID ?: @"");
}

#pragma mark - 分层扫描

- (void)_addListHostClass:(id)object to:(NSMutableOrderedSet<NSString *> *)set {
    if (!object) return;
    NSString *name = NSStringFromClass([object class]);
    if (name.length == 0) return;
    NSArray<NSString *> *badPrefixes = @[@"UI", @"_UI", @"NS", @"FLEX", @"FHS", @"FlexPatch", @"__"];
    for (NSString *prefix in badPrefixes) {
        if ([name hasPrefix:prefix]) return;
    }
    [set addObject:name];
}

- (void)_startScan {
    self.bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    self.appVersion = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"";
    CGRect screen = UIScreen.mainScreen.bounds;
    self.screenWidth = MAX(1.0, CGRectGetWidth(screen));
    self.screenHeight = MAX(1.0, CGRectGetHeight(screen));

    self.scanning = YES;
    self.scanCancelled = NO;
    self.pageDismissed = NO;
    self.scanStage = FLEXingScoutStageTree;
    self.scanStart = [NSDate date].timeIntervalSince1970;
    self.scanCursor = 0;
    self.lastHeaderRefresh = 0;
    self.lastHeaderStage = -1;
    self.scanTextBudget = kScoutTextBudget;
    self.scanTotalCells = 0;
    self.scannedViewCount = 0;
    self.scannedClassCount = 0;
    self.countLaunch = self.countBanner = self.countFeed = 0;
    self.countInterstitial = self.countFloating = self.countEmbedded = 0;
    self.countRecommend = self.countSuspect = self.countObserve = self.countConflict = 0;
    self.countPrecise = 0;
    self.countRejectedHost = 0;
    self.countMergedLaunchGroups = 0;
    self.launchMethodKeys = [NSMutableSet set];
    self.launchChainFamilies = [NSSet set];
    self.countStaticLaunchCollapsed = 0;
    self.launchHostGroups = @[];
    self.launchHostClassNames = [NSSet set];
    self.countCollapsedBranchGroups = 0;
    self.countMultiEvidence = 0;
    self.countBehaviorEvidence = 0;
    self.scanPreciseCount = 0;
    self.staleHostRuleNames = @[];
    // 观察窗会话刻意不清空：深度扫描完成后重扫时要把 D7/D8/D9 带进评分。
    self.dimensionScoreCache = [NSMutableDictionary dictionary];

    self.scanStack = [NSMutableArray array];
    self.scanSeen = [NSHashTable hashTableWithOptions:
                     NSPointerFunctionsOpaqueMemory | NSPointerFunctionsOpaquePersonality];
    self.scanProfiles = [NSMutableArray array];
    self.scanCandidates = [NSMutableArray array];
    self.scanListContainers = [NSMutableArray array];
    self.scanLaunchRoots = [NSMutableArray array];
    self.scanListHostClasses = [NSMutableOrderedSet orderedSet];
    self.scanLaunchClassNames = [NSMutableSet set];
    self.scanLiveClassNames = [NSMutableSet set];
    self.scanClassInstanceCounts = [NSMutableDictionary dictionary];
    self.scanClassSiblingMax = [NSMutableDictionary dictionary];
    self.scanClassHostVCs = [NSMutableDictionary dictionary];
    self.scanAncestorSignalCache = [NSMutableDictionary dictionary];
    self.scanRejectedHostClasses = [NSMutableSet set];
    self.scanPreciseClasses = [NSMutableSet set];
    self.cellSignatureCounts = [NSMutableDictionary dictionary];
    self.cellClassSignatures = [NSMutableDictionary dictionary];
    self.scanGroupsByClass = [NSMutableDictionary dictionary];

    // SDK 集成证据：只认「真实集成 + 至少 Medium」的类，作为最高权重加分项。
    // detectPresencesForBundle: 首次会枚举全部运行时类，结果只与二进制有关，按进程缓存。
    NSString *cacheBundleID = self.bundleID ?: @"";
    NSSet<NSString *> *integrated = nil;
    @synchronized (FLEXingGlobalAdScoutController.class) {
        if (gFLEXingScoutIntegratedClassesCache &&
            [gFLEXingScoutIntegratedClassesBundleID isEqualToString:cacheBundleID]) {
            integrated = gFLEXingScoutIntegratedClassesCache;
        }
    }
    if (!integrated) {
        NSMutableSet<NSString *> *collected = [NSMutableSet set];
        for (FLEXingSDKPresence *presence in
             [FLEXingAdSDKPresets detectPresencesForBundle:cacheBundleID]) {
            if (!presence.isIntegrated) continue;
            if (presence.confidence < FLEXingSDKConfidenceMedium) continue;
            for (NSString *name in presence.matchedClasses) {
                if (name.length > 0) [collected addObject:name];
            }
        }
        integrated = [collected copy];
        @synchronized (FLEXingGlobalAdScoutController.class) {
            gFLEXingScoutIntegratedClassesCache = integrated;
            gFLEXingScoutIntegratedClassesBundleID = cacheBundleID;
        }
    }
    self.sdkIntegratedClasses = integrated;

    NSMutableSet<NSString *> *intelClasses = [NSMutableSet set];
    for (NSString *name in FLEXingExternalLexiconAdClassesForBundle(cacheBundleID)) {
        // 情报库允许以 '+' 前缀标注方法，这里只按裸类名匹配。
        NSString *bare = [name hasPrefix:@"+"] ? [name substringFromIndex:1] : name;
        if (bare.length > 0) [intelClasses addObject:bare];
    }
    self.externalIntelClassNames = [intelClasses copy];

    for (UIWindow *window in UIApplication.sharedApplication.windows) {
        if ([NSStringFromClass(window.class) hasPrefix:@"FLEX"]) continue;
        [self.scanStack addObject:window];
    }

    // 必须把「备用跳过」和「深度扫描」一起放进数组：单独设 rightBarButtonItem
    // 会被这里的 rightBarButtonItems 整体覆盖，导致两个入口永远不显示。
    NSMutableArray<UIBarButtonItem *> *rightItems = [NSMutableArray arrayWithObject:self.adSkipFallbackItem];
    if (self.deepScanItem) [rightItems addObject:self.deepScanItem];
    [rightItems addObject:self.selectAllItem];
    [rightItems addObject:self.reportItem];
    self.navigationItem.rightBarButtonItems = rightItems;
    // _startScan 会整体重建右侧按钮数组，重建后再刷一次统一样式。
    FLEXingStyleNavigationItem(self.navigationItem);
    FLEXingStyleBarButtonItems(self.toolbarItems);
    self.reportItem.title = @"停止";
    self.selectAllItem.enabled = NO;
    self.cleanItem.enabled = NO;
    [self _setHeaderText:@"扫描中… 阶段 1/5 · 已扫描 0 视图"];
    [self _advanceScan];
}

/// header 高度必须按「最终宽度」计算：viewDidLoad 时 tableView 尚未布局（formSheet
/// present 会二次改宽度），用 sizeToFit 的旧宽度算高度会导致刚载入时文字错位。
/// 这里缓存文本，先定宽度再 sizeThatFits 算高度，并在 viewDidLayoutSubviews 里按真实
/// 宽度重排，彻底解决初次载入错位。
/// 外部情报行（方案 P2-2）：本 App 在外部情报库里有多少已知广告类、当前进程里在场多少。
/// 在场判定只用 objc_getClass 按名字查（不触发 +initialize，不枚举全类表）。
static NSString *FLEXingScoutExternalIntelLine(NSInteger *outPresent) {
    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    NSArray<NSString *> *classes = FLEXingExternalLexiconAdClassesForBundle(bundleID);
    NSInteger present = 0;
    for (NSString *c in classes) {
        NSString *bare = [c hasPrefix:@"+"] ? [c substringFromIndex:1] : c;
        if (objc_getClass(bare.UTF8String)) present++;
    }
    if (outPresent) *outPresent = present;
    NSDictionary *diagnostics = FLEXingExternalLexiconDiagnostics(bundleID);
    BOOL imported = [diagnostics[@"overrideLoaded"] boolValue];
    if (!imported) {
        return @"外部情报：尚未导入（默认不内置第三方规则）。点此导入可选 JSON / plist 情报库。";
    }
    NSUInteger sdkCount = [diagnostics[@"sdkClassCount"] unsignedIntegerValue];
    NSUInteger splash = [diagnostics[@"bundleSplashEntries"] unsignedIntegerValue];
    NSUInteger strong = [diagnostics[@"bundleStrongEntries"] unsignedIntegerValue];
    NSUInteger filters = [diagnostics[@"bundleDataFilterTemplates"] unsignedIntegerValue];
    BOOL executionEnabled = [diagnostics[@"executionEnabled"] boolValue];
    return [NSString stringWithFormat:
        @"外部情报：已导入 · 通用 SDK 类 %lu · 本 App 类 %lu（在场 %ld）· 开屏 %lu / 强力 %lu · 数据模板 %lu（仅草稿）· 执行规则 %@。点此管理。",
        (unsigned long)sdkCount, (unsigned long)classes.count, (long)present,
        (unsigned long)splash, (unsigned long)strong, (unsigned long)filters,
        executionEnabled ? @"已开启" : @"默认关闭"];
}

/// 点外部情报行：把本 App 在场类的外部规则生成为「停用状态」的草稿规则，用户在规则页逐条启用。
- (void)_externalIntelTapped {
    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    NSDictionary *diagnostics = FLEXingExternalLexiconDiagnostics(bundleID);
    BOOL imported = [diagnostics[@"overrideLoaded"] boolValue];
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:@"可选外部情报库"
                         message:imported
            ? [NSString stringWithFormat:@"已导入版本 %@。执行型外部规则默认关闭；数据层模板只生成停用草稿，需人工核对。",
               diagnostics[@"overrideVersion"] ?: @"?"]
            : @"插件默认不内置第三方规则。只有你主动导入后，外部情报才会参与候选识别。"
                  preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"从文件导入 JSON / plist…"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        [strongSelf _presentExternalIntelDocumentPicker];
    }]];
    if (imported) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"根据导入情报生成停用草稿规则…"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            [strongSelf _generateExternalIntelDrafts];
        }]];
        NSUInteger configKeyCount = FLEXingAdConfigRewriteKeysForBundle(bundleID).count;
        BOOL rewriteEnabled = FLEXingAdConfigRewriteEnabledForBundle(bundleID);
        NSString *rewriteTitle = configKeyCount > 0
            ? [NSString stringWithFormat:@"广告配置改写：%@（%lu 个已知配置键）",
               rewriteEnabled ? @"开" : @"关", (unsigned long)configKeyCount]
            : @"广告配置改写：当前情报没有配置键";
        [sheet addAction:[UIAlertAction actionWithTitle:rewriteTitle
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            if (configKeyCount == 0) {
                FLEXingShowNotice(@"广告配置改写",
                    @"当前 App 的外部情报里没有 adConfigKeys。请导入包含服务端广告配置键的情报后再试。");
                return;
            }
            BOOL next = !rewriteEnabled;
            FLEXingAdConfigRewriteSetEnabledForBundle(bundleID, next);
            FLEXingShowNotice(next ? @"已开启广告配置改写" : @"已关闭广告配置改写",
                next ? @"下一次 JSON 解析即生效（已缓存的配置需等 App 重新拉取或重启）。只把已知广告开关置 0，不拦截网络。"
                     : @"已关闭；已解析过的数据不会回滚，重启 App 后完全恢复。");
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"查看数据出口观察…"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            NSDictionary *diagnostics = FLEXingDataFlowDiagnosticsForBundle(strongSelf.bundleID);
            NSArray<NSDictionary *> *outlets = diagnostics[@"outlets"];
            NSDictionary *observation = [diagnostics[@"listObservation"] isKindOfClass:NSDictionary.class]
                ? diagnostics[@"listObservation"] : @{};
            NSArray<NSDictionary *> *observedLists = [observation[@"lists"] isKindOfClass:NSArray.class]
                ? observation[@"lists"] : @[];
            NSArray<NSDictionary *> *events = [diagnostics[@"events"] isKindOfClass:NSArray.class]
                ? diagnostics[@"events"] : @[];
            if (outlets.count == 0 && observedLists.count == 0) {
                FLEXingShowNotice(@"数据出口观察",
                    @"还没有记录。先让 App 刷新一次列表，或在 AI 分析页启动「列表运行时观察」后滑动列表，再回来查看。");
                return;
            }
            NSMutableArray<NSString *> *lines = [NSMutableArray array];
            for (NSDictionary *outlet in outlets) {
                if (lines.count >= 8) break;
                [lines addObject:outlet[@"selector"] ?: @"(未知出口)"];
                NSInteger shown = 0;
                for (NSDictionary *item in outlet[@"items"]) {
                    if (shown++ >= 3) break;
                    NSArray<NSString *> *fields = item[@"fields"];
                    NSArray *picked = fields.count > 6
                        ? [fields subarrayWithRange:NSMakeRange(0, 6)] : fields;
                    [lines addObject:[NSString stringWithFormat:@"  %@ ×%@  [%@]",
                        item[@"class"], item[@"seen"],
                        [picked componentsJoinedByString:@","] ?: @""]];
                }
            }
            NSDictionary *lastEvent = events.lastObject;
            if ([lastEvent isKindOfClass:NSDictionary.class]) {
                [lines addObject:[NSString stringWithFormat:@"数据出口事件 %lu 条；最近：%@ -%@ %@→%@（新增 %@，疑似广告 %lu）",
                    (unsigned long)events.count, lastEvent[@"hostClass"] ?: @"", lastEvent[@"selector"] ?: @"",
                    lastEvent[@"beforeCount"] ?: @0, lastEvent[@"afterCount"] ?: @0, lastEvent[@"insertedCount"] ?: @0,
                    (unsigned long)[lastEvent[@"adLikeObjects"] count]]];
            }
            NSInteger listShown = 0;
            for (NSDictionary *list in observedLists) {
                if (listShown++ >= 3) break;
                [lines addObject:[NSString stringWithFormat:@"列表 %@（数据源 %@）：取值 %@ 次 · 覆盖 %@ 行 · 疑似广告行 %lu",
                    list[@"listClass"] ?: @"?", list[@"dataSourceClass"] ?: @"?",
                    list[@"cellForCalls"] ?: @0, list[@"distinctRows"] ?: @0,
                    (unsigned long)[list[@"adLikeRows"] count]]];
            }
            FLEXingShowNotice(@"数据出口观察（只读）", [lines componentsJoinedByString:@"\n"]);
        }]];
        BOOL executionEnabled = [diagnostics[@"executionEnabled"] boolValue];
        NSUInteger executableEntryCount =
            [diagnostics[@"bundleSplashEntries"] unsignedIntegerValue] +
            [diagnostics[@"bundleStrongEntries"] unsignedIntegerValue] +
            [diagnostics[@"bundleAdClassCount"] unsignedIntegerValue];
        if (executableEntryCount > 0) {
            NSString *toggleTitle = executionEnabled
                ? @"停用导入的执行规则（推荐保持关闭）"
                : @"启用导入的执行规则…（需确认）";
            [sheet addAction:[UIAlertAction actionWithTitle:toggleTitle
                                                      style:executionEnabled ? UIAlertActionStyleDestructive : UIAlertActionStyleDefault
                                                    handler:^(UIAlertAction *action) {
                __strong typeof(weakSelf) strongSelf = weakSelf;
                [strongSelf _confirmExternalIntelExecutionToggle:!executionEnabled];
            }]];
        }
        [sheet addAction:[UIAlertAction actionWithTitle:@"查看情报文件路径"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            NSString *path = FLEXingExternalLexiconOverridePath() ?: @"（不可用）";
            UIPasteboard.generalPasteboard.string = path;
            FLEXingShowNotice(@"情报文件路径", [NSString stringWithFormat:@"%@\n已复制到剪贴板。", path]);
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    if (sheet.popoverPresentationController) {
        sheet.popoverPresentationController.sourceView = self.headerLabel ?: self.view;
        sheet.popoverPresentationController.sourceRect = self.headerLabel.bounds;
    }
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)_confirmExternalIntelExecutionToggle:(BOOL)enable {
    NSString *message = enable
        ? @"启用后，当前 App 导入的开屏 / 数据层模板可能参与启动广告处理和运行时过滤。此操作只影响当前 App 容器；建议先检查并确认来源可信。启用后建议重启 App。"
        : @"停用后，当前 App 不再读取外部情报中的执行型规则。已经安装到当前进程的 Hook 可能需要重启 App 才能完全撤销。";
    UIAlertController *confirm = [UIAlertController
        alertControllerWithTitle:enable ? @"确认启用外部执行规则？" : @"确认停用外部执行规则？"
                         message:message
                  preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [confirm addAction:[UIAlertAction actionWithTitle:enable ? @"确认启用" : @"确认停用"
                                                 style:enable ? UIAlertActionStyleDestructive : UIAlertActionStyleDefault
                                               handler:^(UIAlertAction *action) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        FLEXingExternalLexiconSetExecutableRulesEnabled(enable);
        strongSelf.externalIntelLine = FLEXingScoutExternalIntelLine(NULL);
        [strongSelf _setHeaderText:strongSelf.baseHeaderText ?: @"外部情报执行状态已更新。"];
        FLEXingShowNotice(enable ? @"已启用" : @"已停用",
            enable ? @"外部执行规则已启用。启动广告处理建议重启当前 App 后验证。"
                   : @"外部执行规则已停用。若已有 Hook 正在当前进程运行，请重启 App 完成清理。");
    }]];
    [confirm addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (self.presentedViewController == nil) [self presentViewController:confirm animated:YES completion:nil];
    });
}

- (void)_presentExternalIntelDocumentPicker {
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initWithDocumentTypes:@[@"public.json", @"com.apple.property-list"]
        inMode:UIDocumentPickerModeImport];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    self.externalIntelPicker = picker;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
 didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (!url) return;
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSError *readError = nil;
    NSData *data = [NSData dataWithContentsOfURL:url options:0 error:&readError];
    if (scoped) [url stopAccessingSecurityScopedResource];
    if (!data) {
        FLEXingShowNotice(@"导入失败", readError.localizedDescription ?: @"无法读取所选文件。");
        return;
    }

    NSError *parseError = nil;
    id object = [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingFragmentsAllowed error:&parseError];
    if (![object isKindOfClass:NSDictionary.class]) {
        parseError = nil;
        object = [NSPropertyListSerialization propertyListWithData:data
                                                           options:NSPropertyListMutableContainersAndLeaves
                                                            format:nil error:&parseError];
    }
    if (![object isKindOfClass:NSDictionary.class]) {
        FLEXingShowNotice(@"导入失败", parseError.localizedDescription ?: @"文件不是有效的 JSON / plist 字典。");
        return;
    }

    NSDictionary *payload = [object copy];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSError *importError = nil;
        BOOL ok = FLEXingExternalLexiconImportData(payload, &importError);
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            if (ok) {
                strongSelf.externalIntelLine = FLEXingScoutExternalIntelLine(NULL);
                [strongSelf _setHeaderText:strongSelf.baseHeaderText ?: @"外部情报已导入。"];
                FLEXingShowNotice(@"导入成功", [NSString stringWithFormat:
                    @"已导入为候选情报。当前 App：%@\n执行型外部规则已自动关闭；数据层模板只生成停用草稿。若此前曾启用过外部执行规则，请重启 App 完全撤销旧 Hook。",
                    NSBundle.mainBundle.bundleIdentifier ?: @"未知"]);
            } else {
                FLEXingShowNotice(@"导入失败", importError.localizedDescription ?: @"数据校验失败。");
            }
            strongSelf.externalIntelPicker = nil;
        });
    });
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    self.externalIntelPicker = nil;
}

- (void)_generateExternalIntelDrafts {
    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    NSMutableArray *entries = [NSMutableArray arrayWithArray:FLEXingExternalLexiconRawSplashEntriesForBundle(bundleID)];
    for (NSDictionary *e in FLEXingExternalLexiconRawStrongEntriesForBundle(bundleID)) {
        NSMutableDictionary *m = [e mutableCopy]; m[@"strong"] = @YES; [entries addObject:m];
    }
    NSMutableArray<FLEXingRule *> *drafts = [NSMutableArray array];
    NSArray<FLEXingRule *> *existingRules =
        [[FLEXingRuleStore sharedStore] localRulesForBundle:bundleID] ?: @[];
    NSSet *existing = [NSSet setWithArray:
        [existingRules valueForKey:@"deduplicationKey"] ?: @[]];
    for (NSDictionary *e in entries) {
        NSString *cls = e[@"class"], *selName = e[@"selector"];
        BOOL meta = [cls hasPrefix:@"+"];
        NSString *bare = meta ? [cls substringFromIndex:1] : cls;
        Class c = objc_getClass(bare.UTF8String);
        if (!c) continue;
        if (meta) c = object_getClass(c);
        // 具体类、主线程、只用 class_copyMethodList 找方法与类型编码。
        NSString *encoding = nil;
        Class cursor = c; NSInteger guard = 0;
        SEL sel = NSSelectorFromString(selName);
        while (cursor && guard++ < 6 && !encoding) {
            unsigned int n = 0; Method *ms = class_copyMethodList(cursor, &n);
            for (unsigned int i = 0; i < n; i++) if (method_getName(ms[i]) == sel) {
                const char *te = method_getTypeEncoding(ms[i]); if (te) encoding = @(te); break;
            }
            free(ms); cursor = class_getSuperclass(cursor);
        }
        if (!encoding) continue;
        FLEXingRule *rule = [[FLEXingRuleBridge sharedBridge] draftL1RuleFromClass:bare selector:selName
                                                                     isClassMethod:meta typeEncoding:encoding bundleID:bundleID];
        if (!rule || [existing containsObject:rule.deduplicationKey]) continue;
        NSInteger kind = [e[@"kind"] integerValue];
        char rt = encoding.length > 0 ? [encoding characterAtIndex:0] : 'v';
        if ((kind == 1 || kind == 2) && rt != '@' && rt != 'v') {
            rule.action = FLEXingRuleActionReturnValue;
            if (rule.valueType == FLEXingRuleValueTypeBoolean) {
                rule.value = kind == 2 ? @"YES" : @"NO";
            } else {
                rule.value = kind == 2 ? @"1" : @"0";
            }
        } else {
            rule.action = FLEXingRuleActionSkip;
        }
        rule.enabled = NO;
        rule.name = [NSString stringWithFormat:@"外部情报%@ · %@ %@", [e[@"strong"] boolValue] ? @"（强力档）" : @"",
                     cls, selName];
        rule.note = @"外部情报草稿：来自用户主动导入的可选情报库，默认停用，请确认后启用";
        [drafts addObject:rule];
    }
    // 数据层模板（方案 P1-3）：用户导入的「列表数据出口 + 判据」→ FilterAdItems 草稿。
    // 模板没有字段键（只有条目类判定）时留空 adFilterKeys，走学习型默认。
    for (NSDictionary *t in FLEXingExternalLexiconRawDataFilterTemplatesForBundle(bundleID)) {
        NSString *cls = t[@"class"], *selName = t[@"selector"];
        Class c = objc_getClass(cls.UTF8String);
        if (!c) continue;
        SEL sel = NSSelectorFromString(selName);
        NSString *encoding = nil;
        Class cursor = c; NSInteger guard = 0;
        while (cursor && guard++ < 6 && !encoding) {
            unsigned int n = 0; Method *ms = class_copyMethodList(cursor, &n);
            for (unsigned int i = 0; i < n; i++) if (method_getName(ms[i]) == sel) {
                const char *te = method_getTypeEncoding(ms[i]); if (te) encoding = @(te); break;
            }
            free(ms); cursor = class_getSuperclass(cursor);
        }
        if (!encoding || ![encoding hasPrefix:@"@"]) continue;
        FLEXingRule *rule = [[FLEXingRuleBridge sharedBridge] draftL1RuleFromClass:cls selector:selName
                                                                     isClassMethod:NO typeEncoding:encoding bundleID:bundleID];
        if (!rule) continue;
        rule.action = FLEXingRuleActionFilterAdItems;
        rule.valueType = FLEXingRuleValueTypeVoid;
        rule.value = nil;
        NSString *keys = t[@"keys"];
        rule.adFilterKeys = keys.length > 0 ? keys : nil;
        if ([existing containsObject:rule.deduplicationKey]) continue;
        rule.enabled = NO;
        rule.name = [NSString stringWithFormat:@"外部情报 · 数据层 %@ %@", cls, selName];
        rule.note = [NSString stringWithFormat:@"外部情报草稿：条目类 %@；来自用户导入情报，默认停用，请确认后启用", t[@"itemClasses"] ?: @""];
        [drafts addObject:rule];
    }
    if (drafts.count == 0) {
        FLEXingShowNotice(@"外部情报", @"本 App 在场的外部情报条目都已有规则，或当前版本里这些类已不存在。");
        return;
    }
    FLEXingShowConfirm(@"生成外部情报草稿规则",
        [NSString stringWithFormat:@"将新增 %lu 条停用状态的草稿规则（含开屏预防 / 强力档），可在规则页逐条启用。", (unsigned long)drafts.count],
        @"生成", @"取消", NO, ^{
        NSError *error = nil;
        BOOL ok = [[FLEXingRuleStore sharedStore] saveLocalRulesMerged:drafts error:&error];
        FLEXingShowNotice(ok ? @"已生成" : @"生成失败",
            ok ? [NSString stringWithFormat:@"已新增 %lu 条停用状态的草稿规则。", (unsigned long)drafts.count]
               : (error.localizedDescription ?: @"写入失败"));
    });
}

- (void)_setHeaderText:(NSString *)text {
    // 页头只保留精简的扫描状态 / 数量汇总（外部情报等长说明不再拼进来）。
    self.baseHeaderText = text ?: @"";
    NSString *next = self.baseHeaderText;
    // 文本没变就不碰布局：扫描状态机每批都会生成进度文案，绝大多数内容相同。
    if ([next isEqualToString:self.headerText ?: @""]) return;
    self.headerText = next;
    [self _layoutHeaderForWidth:CGRectGetWidth(self.tableView.bounds)];
}

- (void)_layoutHeaderForWidth:(CGFloat)width {
    UILabel *label = self.headerLabel;
    UIView *container = label.superview;
    if (!label || !container) return;
    CGFloat safeWidth = width > 0 ? width : CGRectGetWidth(self.tableView.bounds);
    if (safeWidth <= 0) return;
    CGFloat textWidth = MAX(1.0, safeWidth - 32.0);
    NSString *text = self.headerText ?: @"";

    // 必须先在固定宽度下把文本设好，再 sizeThatFits 算高度（顺序不能反）。
    if (![label.text isEqualToString:text]) label.text = text;
    CGSize fit = [label sizeThatFits:CGSizeMake(textWidth, CGFLOAT_MAX)];
    CGFloat labelHeight = MAX(24.0, ceil(fit.height));

    // 幂等闸门：宽度 / 文本 / 高度都没变时绝不再次赋值 tableHeaderView。
    // tableView 的 setTableHeaderView: 会触发一次完整布局 → viewDidLayoutSubviews
    // → 本方法 → 再次 setTableHeaderView:，无条件赋值就是主线程无限布局循环。
    BOOL widthChanged  = fabs(safeWidth - self.lastHeaderWidth) > 0.5;
    BOOL textChanged   = ![text isEqualToString:self.lastAppliedHeaderText ?: @""];
    BOOL heightChanged = fabs(labelHeight - self.lastHeaderHeight) > 0.5;
    if (!widthChanged && !textChanged && !heightChanged) return;

    // 状态必须先落地：个别 UIKit 版本在 setTableHeaderView: 内部会同步跑一次
    // layout → viewDidLayoutSubviews → 本方法。写在赋值之后会形成递归重入。
    self.lastHeaderWidth = safeWidth;
    self.lastHeaderHeight = labelHeight;
    self.lastAppliedHeaderText = text;

    label.frame = CGRectMake(16, 10, textWidth, labelHeight);
    container.frame = CGRectMake(0, 0, safeWidth, labelHeight + 20.0);
    // 只有确实变化时才重新赋值，触发 tableView 重算 header 高度。
    self.tableView.tableHeaderView = container;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    // 用布局完成后的真实宽度重排 header，修正首屏错位。
    [self _layoutHeaderForWidth:CGRectGetWidth(self.tableView.bounds)];
}

- (NSInteger)_staticSectionIndex {
    return self.methodGroups.count > 0 ? 2 : 1;
}

- (BOOL)_isStaticGroupSelectable:(FLEXingGlobalAdGroup *)group {
    if (!group) return NO;
    return !(group.hasExistingRule || group.hasPreciseRule || group.hasMethodRule || group.hasDisabledRule);
}

- (BOOL)_isSelectableIndexPath:(NSIndexPath *)indexPath {
    if (![self _isStaticSection:indexPath.section]) return YES;
    if (indexPath.row < 0 || indexPath.row >= (NSInteger)self.staticGroups.count) return NO;
    return [self _isStaticGroupSelectable:self.staticGroups[(NSUInteger)indexPath.row]];
}

- (NSArray<NSIndexPath *> *)_staticSelectableIndexPaths {
    NSMutableArray<NSIndexPath *> *paths = [NSMutableArray array];
    NSInteger section = [self _staticSectionIndex];
    for (NSInteger row = 0; row < (NSInteger)self.staticGroups.count; row++) {
        FLEXingGlobalAdGroup *group = self.staticGroups[(NSUInteger)row];
        // 已有规则的类（含已停用）不该再被扫一遍，局部全选只覆盖尚未添加的类。
        if (![self _isStaticGroupSelectable:group]) continue;
        [paths addObject:[NSIndexPath indexPathForRow:row inSection:section]];
    }
    return paths;
}

/// 底部「全选潜在类」按钮：只统计尚未添加规则的静态类，与顶部「全选清单」互不影响。
- (void)_updateStaticSelectAllItem {
    if (!self.staticSelectAllItem) return;
    NSArray<NSIndexPath *> *paths = [self _staticSelectableIndexPaths];
    NSSet<NSIndexPath *> *selected =
        [NSSet setWithArray:self.tableView.indexPathsForSelectedRows ?: @[]];
    NSUInteger selectedCount = 0;
    for (NSIndexPath *path in paths) if ([selected containsObject:path]) selectedCount++;
    BOOL allSelected = (paths.count > 0 && selectedCount >= paths.count);
    self.staticSelectAllItem.enabled = (paths.count > 0 && !self.scanning);
    if (paths.count == 0) {
        self.staticSelectAllItem.title = @"全选潜在类";
    } else if (allSelected) {
        self.staticSelectAllItem.title = @"取消全选潜在类";
    } else {
        self.staticSelectAllItem.title =
            [NSString stringWithFormat:@"全选潜在类（%lu）", (unsigned long)paths.count];
    }
}

- (void)_staticSelectAllTapped {
    NSArray<NSIndexPath *> *paths = [self _staticSelectableIndexPaths];
    if (paths.count == 0) return;
    NSSet<NSIndexPath *> *selected =
        [NSSet setWithArray:self.tableView.indexPathsForSelectedRows ?: @[]];
    NSUInteger selectedCount = 0;
    for (NSIndexPath *path in paths) if ([selected containsObject:path]) selectedCount++;
    BOOL shouldSelect = (selectedCount < paths.count);
    for (NSIndexPath *path in paths) {
        if (shouldSelect) {
            [self.tableView selectRowAtIndexPath:path
                                        animated:NO
                                  scrollPosition:UITableViewScrollPositionNone];
        } else {
            [self.tableView deselectRowAtIndexPath:path animated:NO];
        }
    }
    [self _updateCleanButton];
}

- (void)_advanceScan {
    if (!self.scanning || self.pageDismissed) return;
    if (self.scanCancelled) { [self _finishScanWithReason:@"已取消扫描"]; return; }
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    NSTimeInterval elapsed = now - self.scanStart;
    if (elapsed > kScoutTimeout) { [self _finishScanWithReason:@"扫描超时，已自动停止（保留已得到的结果）"]; return; }

    switch (self.scanStage) {
        case FLEXingScoutStageTree:          [self _scanStageTreeBatch]; break;
        case FLEXingScoutStageCells:         [self _scanStageVisibleCells]; break;
        case FLEXingScoutStageMethodPoints:  [self _scanStageMethodPoints]; break;
        case FLEXingScoutStageStaticClasses: [self _scanStageStaticClasses]; break;
        case FLEXingScoutStageEvaluate:      [self _scanStageEvaluateBatch]; break;
        case FLEXingScoutStageDone:          [self _finishScanWithReason:nil]; return;
    }

    // 进度文案按 0.2s 节流（阶段切换时立即刷新）。文案里带耗时，每批都不同，
    // 若每批都 _setHeaderText 会让 tableView 每批重排一次 header + 全部 cell。
    if (self.scanStage != self.lastHeaderStage || now - self.lastHeaderRefresh >= 0.2) {
        [self _setHeaderText:[self _stageProgressText]];
        self.lastHeaderRefresh = now;
        self.lastHeaderStage = self.scanStage;
    }

    __weak typeof(self) weakSelf = self;
    // 一帧一批：原 1ms 自旋几乎不留时间给主线程处理触摸事件，扫描期间
    // 「停止 / 关闭」按钮点了没反应，观感就是整个页面卡死。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.016 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [weakSelf _advanceScan];
    });
}

- (NSString *)_stageProgressText {
    NSTimeInterval elapsed = [NSDate date].timeIntervalSince1970 - self.scanStart;
    NSInteger stage = (NSInteger)self.scanStage + 1;
    return [NSString stringWithFormat:
            @"扫描中… 阶段 %ld/5 · 已扫描 %ld 视图 · %.2fs",
            (long)MIN(stage, 5), (long)self.scannedViewCount, elapsed];
}

/// 阶段 1：视图树分批遍历。每个视图只做轻量几何 / 类名 / 层级采集，不做子树文本扫描。
- (void)_scanStageTreeBatch {
    NSInteger processed = 0;
    while (self.scanStack.count > 0 && processed < kScoutTreeBatch &&
           self.scannedViewCount < kScoutMaxViews) {
        UIView *view = self.scanStack.lastObject;
        [self.scanStack removeLastObject];
        if ([self.scanSeen containsObject:view]) continue;
        [self.scanSeen addObject:view];
        self.scannedViewCount++;
        processed++;

        NSString *className = NSStringFromClass(view.class);
        [self.scanLiveClassNames addObject:className];
        self.scanClassInstanceCounts[className] =
            @([self.scanClassInstanceCounts[className] integerValue] + 1);
        // 「前后上下都是同一个名称」：同一父视图下出现多个同类子视图，是通用
        // 布局容器 / 复用模板最直接的证据，不能按类名一刀切隐藏。
        if (view.subviews.count >= 2) {
            NSCountedSet *siblingNames = [NSCountedSet set];
            for (UIView *sub in view.subviews) {
                [siblingNames addObject:NSStringFromClass(sub.class)];
            }
            for (NSString *name in siblingNames) {
                NSInteger count = [siblingNames countForObject:name];
                if (count >= 2 && count > [self.scanClassSiblingMax[name] integerValue]) {
                    self.scanClassSiblingMax[name] = @(count);
                }
            }
        }

        // 信息流根节点：列表的 dataSource / delegate（类名通常不含广告词）。
        if ([view isKindOfClass:UITableView.class]) {
            UITableView *tv = (UITableView *)view;
            [self _addListHostClass:tv.dataSource to:self.scanListHostClasses];
            [self _addListHostClass:tv.delegate to:self.scanListHostClasses];
            if (self.scanListContainers.count < 8) [self.scanListContainers addObject:view];
        } else if ([view isKindOfClass:UICollectionView.class]) {
            UICollectionView *cv = (UICollectionView *)view;
            [self _addListHostClass:cv.dataSource to:self.scanListHostClasses];
            [self _addListHostClass:cv.delegate to:self.scanListHostClasses];
            if (self.scanListContainers.count < 8) [self.scanListContainers addObject:view];
        }

        if (!FLEXingScoutClassExcluded(className)) {
            FLEXingScoutProfile *p = [self _lightProfileForView:view className:className];
            if (p) {
                [self.scanProfiles addObject:p];

                // 启动广告：除类名含 splash/launch 的容器外，也纳入「独立窗口 +
                // 全屏遮罩」的宿主自定义开屏容器（这类类名常完全不含启动词，
                // 旧逻辑只认类名，会整类漏掉）。
                if (self.scanLaunchRoots.count < 12 &&
                    (p.launchClassToken ||
                     (p.fullScreen && (p.separateWindow || p.highWindowLevel))) &&
                    ![self.scanLaunchClassNames containsObject:className]) {
                    [self.scanLaunchClassNames addObject:className];
                    [self.scanLaunchRoots addObject:view];
                }
            }
        }

        for (UIView *subview in view.subviews) [self.scanStack addObject:subview];
    }

    if (self.scanStack.count == 0 || self.scannedViewCount >= kScoutMaxViews) {
        self.scanStage = FLEXingScoutStageCells;
    }
}

/// 轻量画像：几何 / windowLevel / Cell 归属 / SDK / 保护名单，不读子树文本。
- (FLEXingScoutProfile *)_lightProfileForView:(UIView *)view className:(NSString *)className {
    FLEXingScoutProfile *p = [FLEXingScoutProfile new];
    p.view = view;
    p.className = className;
    p.sdkName = [FLEXingAdSDKPresets sdkNameForClassName:className];
    p.sdkIntegrated = [self.sdkIntegratedClasses containsObject:className];
    p.suspiciousClass = [FLEXingElementPriors isSuspiciousClassName:className];
    p.externalIntelClass = [self.externalIntelClassNames containsObject:className];
    // 类名不含开屏词但协议 / 成员暴露了开屏宿主身份（BS_AppGuideView）时，
    // 同样按开屏类处理，后续类型判定与实例合并才有机会选它做代表点。
    p.launchClassToken = FLEXingScoutClassLooksLaunchRelated(className) ||
                         FLEXingScoutClassNameHasLaunchAdMetadata(className);
    p.protectedView = [FLEXingElementPriors isProtectedView:view];
    // D14：类名命中业务正向词（导航 / 输入 / 播放控制 / 评论 / 支付…）。
    p.businessPositive = FLEXingScoutClassNameIsBusinessPositive(className);

    UIWindow *window = [view isKindOfClass:UIWindow.class] ? (UIWindow *)view : view.window;
    p.highWindowLevel = (window.windowLevel > UIWindowLevelNormal + 0.5);
    // 不用已废弃的 UIApplication.keyWindow；广告遮罩常挂在独立的非 key window 上。
    p.separateWindow = (window && !window.isKeyWindow);
    // D4：单独记下窗口层级信号，评分时必须联合其它证据才允许补分。
    p.independentWindowEvidence = (p.separateWindow || p.highWindowLevel);

    CGFloat w = CGRectGetWidth(view.bounds);
    CGFloat h = CGRectGetHeight(view.bounds);
    // D3：标准广告位 / 系统控件高度。两者互斥取高在评分处处理。
    p.standardAdSlot = FLEXingScoutIsStandardAdSlot(CGSizeMake(w, h));
    p.systemUIHeight = FLEXingScoutIsSystemUIHeight(h);
    p.wRatio = w / self.screenWidth;
    p.hRatio = h / self.screenHeight;
    p.areaRatio = p.wRatio * p.hRatio;
    p.heightPt = h;
    p.fullScreen = (p.wRatio >= 0.9 && p.hRatio >= 0.85);
    p.bannerShaped = (!p.fullScreen && p.wRatio >= 0.8 && h >= 40 && h <= 150);
    p.floating = (!p.fullScreen && p.areaRatio < 0.18 && w > 40 && h > 40);

    if (window) {
        CGRect inWindow = [view convertRect:view.bounds toView:window];
        CGFloat windowH = CGRectGetHeight(window.bounds);
        p.edgeAligned = (CGRectGetMinY(inWindow) < 140 ||
                         CGRectGetMaxY(inWindow) > windowH - 140);
    }

    UIView *cell = FLEXingScoutEnclosingCell(view);
    p.inCell = (cell != nil);
    p.reusableCell = (cell == view);
    if (cell) p.cellSignature = FLEXingScoutStructureSignature(cell, 2);

    p.subviewCount = (NSInteger)view.subviews.count;
    p.depth = 0;
    UIView *cursor = view.superview;
    while (cursor && p.depth < 6) { p.depth++; cursor = cursor.superview; }
    p.tappable = view.userInteractionEnabled &&
                 ([view isKindOfClass:UIControl.class] || view.gestureRecognizers.count > 0);
    p.sameClassInstances = [self.scanClassInstanceCounts[className] integerValue];
    p.sameClassMaxSiblings = [self.scanClassSiblingMax[className] integerValue];
    return p;
}

/// 阶段 2：可见 Cell 的结构签名频次，用于「异构模板」判定。
- (void)_scanStageVisibleCells {
    for (UIView *container in self.scanListContainers) {
        NSArray<UIView *> *cells = nil;
        if ([container isKindOfClass:UITableView.class]) {
            cells = [(UITableView *)container visibleCells];
        } else if ([container isKindOfClass:UICollectionView.class]) {
            cells = [(UICollectionView *)container visibleCells];
        }
        for (UIView *cell in cells) {
            if (!cell) continue;
            NSString *sig = FLEXingScoutStructureSignature(cell, 2);
            self.cellSignatureCounts[sig] = @([self.cellSignatureCounts[sig] integerValue] + 1);
            self.scanTotalCells++;
            NSString *cn = NSStringFromClass(cell.class);
            NSMutableSet<NSString *> *set = self.cellClassSignatures[cn];
            if (!set) { set = [NSMutableSet set]; self.cellClassSignatures[cn] = set; }
            [set addObject:sig];
        }
    }
    self.scanStage = FLEXingScoutStageMethodPoints;
}

/// 阶段 3：全局方法 / 数据控制点（沿用原有能力，加上信息流插入点与启动结束点）。
- (void)_scanStageMethodPoints {
    // 全类扫描（objc_copyClassList + 逐类枚举方法）是阶段 3 的主要耗时，且结果
    // 只取决于已加载的类表。进程内按 bundleID 缓存，重复打开不再长时间占主线程。
    NSString *suggestionBundleID = self.bundleID ?: @"";
    NSArray<FLEXingAdControlSuggestion *> *globalSuggestions = nil;
    @synchronized (FLEXingGlobalAdScoutController.class) {
        if (gFLEXingScoutGlobalSuggestionsCache &&
            [gFLEXingScoutGlobalSuggestionsBundleID isEqualToString:suggestionBundleID]) {
            globalSuggestions = gFLEXingScoutGlobalSuggestionsCache;
        }
    }
    if (!globalSuggestions) {
        globalSuggestions = [FLEXingAdControlHeuristics scanGlobalControlSuggestionsWithLimit:120];
        @synchronized (FLEXingGlobalAdScoutController.class) {
            gFLEXingScoutGlobalSuggestionsCache = globalSuggestions;
            gFLEXingScoutGlobalSuggestionsBundleID = suggestionBundleID;
        }
    }
    NSMutableArray<FLEXingAdControlSuggestion *> *suggestions = [globalSuggestions mutableCopy];
    NSMutableSet<NSString *> *suggestionKeys = [NSMutableSet set];
    for (FLEXingAdControlSuggestion *s in globalSuggestions) {
        [suggestionKeys addObject:[NSString stringWithFormat:@"%d|%@|%@",
                                   s.isClassMethod ? 1 : 0, s.className, s.selector]];
    }

    for (NSString *className in self.scanListHostClasses) {
        Class cls = NSClassFromString(className);
        if (!cls) continue;
        NSArray<FLEXingAdControlSuggestion *> *filters =
            [FLEXingAdControlHeuristics dataFilterSuggestionsForClass:cls maxCount:3];
        for (FLEXingAdControlSuggestion *s in filters) {
            NSString *key = [NSString stringWithFormat:@"%d|%@|%@",
                             s.isClassMethod ? 1 : 0, s.className, s.selector];
            if ([suggestionKeys containsObject:key]) continue;
            [suggestionKeys addObject:key];
            [suggestions addObject:s];
        }
    }

    for (UIView *container in self.scanListContainers) {
        NSArray<FLEXingAdControlSuggestion *> *insertions =
            [FLEXingFeedStructureAnalyzer insertionCandidatesForView:container maxCount:4];
        for (FLEXingAdControlSuggestion *s in insertions) {
            NSString *key = [NSString stringWithFormat:@"%d|%@|%@",
                             s.isClassMethod ? 1 : 0, s.className, s.selector];
            if ([suggestionKeys containsObject:key]) continue;
            [suggestionKeys addObject:key];
            [suggestions addObject:s];
        }
    }

    for (UIView *launchView in self.scanLaunchRoots) {
        id control = [FLEXingLaunchLifecycleAnalyzer controlObjectCandidateForView:launchView];
        if (!control) continue;
        NSArray<FLEXingMethodCandidate *> *finishes =
            [FLEXingLaunchLifecycleAnalyzer finishCandidatesForControlObject:control maxCount:4];
        for (FLEXingMethodCandidate *candidate in finishes) {
            // 生命周期分析只提供待人工核对的结束 selector 候选，并不知道应该挂在哪个
            // 宿主方法上。缺少另一个有效 value 时不能自动生成 S2，否则规则必然 Hook 失败。
            if (candidate.suggestedAction == FLEXingRuleActionInvokeAdFinish &&
                (candidate.suggestedValue.length == 0 ||
                 [candidate.suggestedValue containsString:@":"] ||
                 [candidate.suggestedValue isEqualToString:candidate.selector])) {
                continue;
            }
            if (candidate.className.length == 0 || candidate.selector.length == 0) continue;
            NSString *key = [NSString stringWithFormat:@"%d|%@|%@",
                             candidate.isClassMethod ? 1 : 0,
                             candidate.className, candidate.selector];
            if ([suggestionKeys containsObject:key]) continue;
            [suggestionKeys addObject:key];

            FLEXingAdControlSuggestion *s = [FLEXingAdControlSuggestion new];
            s.className = candidate.className;
            s.selector = candidate.selector;
            s.typeEncoding = candidate.typeEncoding;
            s.isClassMethod = candidate.isClassMethod;
            s.action = candidate.suggestedAction;
            s.valueType = candidate.suggestedValueType;
            s.value = candidate.suggestedValue;
            s.argumentIndex = candidate.suggestedArgumentIndex;
            FLEXingAdControlRole role =
                [FLEXingAdControlHeuristics roleForClassName:candidate.className];
            s.role = (role == FLEXingAdControlRoleUnknown) ? FLEXingAdControlRolePage : role;
            s.authority = MAX(96, [FLEXingAdControlHeuristics authorityForRole:s.role]);
            s.explanation = [NSString stringWithFormat:
                @"启动广告结束/跳过点：%@ 的 %@%@ 命中结束/生命周期词；跳过调用可让启动广告立即结束。",
                candidate.className, candidate.isClassMethod ? @"+" : @"-", candidate.selector];
            s.riskText = @"结束/跳过入口是静态推断，未做运行时验证；若调用后主页未出现或流程异常请停用，建议一次只启用 1 条。";
            [suggestions addObject:s];
        }
    }

    // ── 启动广告链路收敛 ──
    // 一个开屏只有 1 个视觉实例，但类表里可能同时存在 XHLaunchAd / Button / Cache /
    // Download / Config / Controller 等一族类。旧逻辑把它们逐条列出，结果「启动广告」
    // 几十上百条，用户找不到真正起作用的 1~3 个开关。
    // 这里只保留链路根点：以当前屏上开屏视图的类 / 宿主 VC 为种子，按家族去重 +
    // 根点语义排序，最多 3 条；其余启动类建议全部折叠。
    NSMutableArray<NSString *> *launchSeeds = [NSMutableArray array];
    for (UIView *launchView in self.scanLaunchRoots) {
        NSString *viewClass = NSStringFromClass(launchView.class);
        if (viewClass.length > 0) [launchSeeds addObject:viewClass];
        NSString *controlClass =
            [FLEXingLaunchLifecycleAnalyzer controlObjectClassNameForView:launchView];
        if (controlClass.length > 0) [launchSeeds addObject:controlClass];
    }
    // 链路家族 = 屏上开屏类 / 宿主 VC 的家族 + 任何开屏命名建议类的家族。
    // 这一步把 Imp / Mediator / Adapter / ViewModel 这些中转层并回同一开屏：
    // 真正让开屏「不启动」的方法经常就落在中转层上，旧逻辑只认类名带
    // splash/launch 的类，于是永远选不中，别的 App 依旧一堆冗余条目。
    NSMutableSet<NSString *> *launchFamilies = [NSMutableSet set];
    for (NSString *seed in launchSeeds) {
        NSString *family = FLEXingScoutLaunchFamilyKey(seed);
        if (family.length > 0) [launchFamilies addObject:family];
    }
    for (FLEXingAdControlSuggestion *s in suggestions) {
        if (!FLEXingScoutClassLooksLaunchRelated(s.className)) continue;
        NSString *family = FLEXingScoutLaunchFamilyKey(s.className);
        if (family.length > 0) [launchFamilies addObject:family];
    }
    self.launchChainFamilies = [launchFamilies copy];

    NSArray<FLEXingAdControlSuggestion *> *launchChain =
        [FLEXingAdControlHeuristics launchChainFromSuggestions:suggestions
                                                   seedClasses:launchSeeds
                                                         limit:3];
    // 启动类最多保留 3 条：链路根点优先，其次当前屏宿主 VC 的结束点。
    // 其余启动类建议（同族子视图 / 缓存 / 下载 / 配置…）全部折叠。
    NSMutableArray<FLEXingAdControlSuggestion *> *converged = [NSMutableArray array];
    NSMutableSet<NSString *> *convergedKeys = [NSMutableSet set];
    NSMutableArray<FLEXingAdControlSuggestion *> *launchKept = [NSMutableArray array];
    NSMutableSet<NSString *> *usedLaunchFamilies = [NSMutableSet set];
    [self.launchMethodKeys removeAllObjects];
    for (FLEXingAdControlSuggestion *s in launchChain) {
        if (!FLEXingScoutClassInLaunchChain(s.className, launchFamilies)) continue;
        NSString *family = FLEXingScoutLaunchFamilyKey(s.className);
        if (family.length > 0 && [usedLaunchFamilies containsObject:family]) continue;
        NSString *key = [NSString stringWithFormat:@"%d|%@|%@",
                         s.isClassMethod ? 1 : 0, s.className, s.selector];
        if ([convergedKeys containsObject:key]) continue;
        [convergedKeys addObject:key];
        [self.launchMethodKeys addObject:key];
        if (family.length > 0) [usedLaunchFamilies addObject:family];
        [launchKept addObject:s];
        if (launchKept.count >= 3) break;
    }
    // 兜底：链路排序因根点阈值把候选全部滤掉时，从种子家族里按根点语义补 1~3 条。
    if (launchKept.count < 3) {
        NSMutableArray<FLEXingAdControlSuggestion *> *rest = [NSMutableArray array];
        NSMutableSet<NSString *> *restFamilies = [NSMutableSet set];
        for (FLEXingAdControlSuggestion *suggestion in suggestions) {
            if (launchKept.count + rest.count >= 3) break;
            if (!FLEXingScoutClassInLaunchChain(suggestion.className, launchFamilies)) continue;
            NSString *family = FLEXingScoutLaunchFamilyKey(suggestion.className);
            if (family.length > 0 &&
                ([usedLaunchFamilies containsObject:family] ||
                 [restFamilies containsObject:family])) continue;
            NSString *key = [NSString stringWithFormat:@"%d|%@|%@",
                             suggestion.isClassMethod ? 1 : 0,
                             suggestion.className, suggestion.selector];
            if ([convergedKeys containsObject:key]) continue;
            if (family.length > 0) [restFamilies addObject:family];
            [rest addObject:suggestion];
        }
        [rest sortUsingComparator:^NSComparisonResult(FLEXingAdControlSuggestion *a,
                                                      FLEXingAdControlSuggestion *b) {
            NSInteger sa = [FLEXingAdControlHeuristics launchRootScoreForSelector:a.selector
                                                                          action:a.action];
            NSInteger sb = [FLEXingAdControlHeuristics launchRootScoreForSelector:b.selector
                                                                          action:b.action];
            if (sa != sb) return sa > sb ? NSOrderedAscending : NSOrderedDescending;
            if (a.authority != b.authority) {
                return a.authority > b.authority ? NSOrderedAscending : NSOrderedDescending;
            }
            return [a.className compare:b.className];
        }];
        for (FLEXingAdControlSuggestion *suggestion in rest) {
            if (launchKept.count >= 3) break;
            NSString *key = [NSString stringWithFormat:@"%d|%@|%@",
                             suggestion.isClassMethod ? 1 : 0,
                             suggestion.className, suggestion.selector];
            if ([convergedKeys containsObject:key]) continue;
            [convergedKeys addObject:key];
            [self.launchMethodKeys addObject:key];
            [launchKept addObject:suggestion];
        }
    }
    [converged addObjectsFromArray:launchKept];
    // 非启动链路建议维持原样（信息流数据层 / 展示层等）。链路家族的成员即使
    // 类名不含 splash/launch，也已经在上面收敛过，这里不再重复露出。
    for (FLEXingAdControlSuggestion *suggestion in suggestions) {
        if (FLEXingScoutClassInLaunchChain(suggestion.className, launchFamilies)) continue;
        NSString *key = [NSString stringWithFormat:@"%d|%@|%@",
                         suggestion.isClassMethod ? 1 : 0,
                         suggestion.className, suggestion.selector];
        if ([convergedKeys containsObject:key]) continue;
        [convergedKeys addObject:key];
        [converged addObject:suggestion];
    }
    suggestions = converged;

    NSMutableDictionary<NSString *, FLEXingGlobalAdMethodGroup *> *groupByClass =
        [NSMutableDictionary dictionary];
    for (FLEXingAdControlSuggestion *suggestion in suggestions) {
        FLEXingGlobalAdMethodGroup *group = groupByClass[suggestion.className];
        if (!group) {
            group = [FLEXingGlobalAdMethodGroup new];
            group.className = suggestion.className;
            group.role = suggestion.role;
            group.authority = suggestion.authority;
            // 开屏类的方法控制点固定排最前：启动广告是最需要「倒计时失效 / 不启动」
            // 的一类，混在几十个信息流数据层建议里用户根本找不到关键点。
            if (FLEXingScoutClassInLaunchChain(suggestion.className, launchFamilies)) {
                group.authority = MAX(group.authority, 96);
            }
            groupByClass[suggestion.className] = group;
        }
        [group.suggestions addObject:suggestion];
    }
    self.scannedClassCount = (NSInteger)groupByClass.count;
    self.methodGroups = [groupByClass.allValues sortedArrayUsingComparator:
        ^NSComparisonResult(FLEXingGlobalAdMethodGroup *a, FLEXingGlobalAdMethodGroup *b) {
            if (a.authority != b.authority) {
                return a.authority > b.authority ? NSOrderedAscending : NSOrderedDescending;
            }
            return [a.className compare:b.className];
        }];
    self.scanStage = FLEXingScoutStageStaticClasses;
}

/// 阶段 4：运行时类表里的潜在广告类只作为人工可选候选，最高 65 分，永不默认勾选；
/// 不单凭类名进入「建议屏蔽」档，也不参与全选。随后为阶段 5 准备视图打分候选。
- (void)_scanStageStaticClasses {
    NSMutableArray<FLEXingGlobalAdGroup *> *staticGroups = [NSMutableArray array];
    NSMutableSet<NSString *> *liveNames = [self.scanLiveClassNames mutableCopy] ?: [NSMutableSet set];
    // 同一个开屏族的静态类只保留一个代表（XHLaunchAd 优于 XHLaunchAdCache / Download…），
    // 否则「潜在广告类」分区仍会被同一实例的十几个层类占满。
    NSMutableSet<NSString *> *staticLaunchFamilies = [NSMutableSet set];
    NSMutableArray<FLEXingGlobalAdGroup *> *launchHostGroups = [NSMutableArray array];
    NSArray<NSString *> *staticClassNames = FLEXingScoutStaticClassNamesForBundle(self.bundleID ?: @"");
    for (NSString *className in staticClassNames) {
        if ([liveNames containsObject:className]) continue;
        // CocoaPods 的链接占位类，没有任何广告行为，只是名字里带了 Pod 名。
        if ([className hasPrefix:@"PodsDummy_"]) continue;
        BOOL launchMeta = FLEXingScoutClassNameHasLaunchAdMetadata(className);
        BOOL launchToken = FLEXingScoutClassLooksLaunchRelated(className) || launchMeta;
        BOOL adClassToken = FLEXingScoutClassNameHasExplicitAdMarker(className);
        // 启动流程类（SNBLaunchModule / SNBStartupTool / LaunchRulesEngine…）不是广告，
        // 只凭 "Launch / Startup / Boot" 命名进清单会把「启动广告」撑成几十条。
        // 只有 Splash / 开屏广告词，或类名本身带广告标记，才允许作为静态候选。
        NSString *staticLower = className.lowercaseString;
        BOOL splashToken = [staticLower containsString:@"splash"] ||
                           [staticLower containsString:@"openscreen"] ||
                           [staticLower containsString:@"flashscreen"] ||
                           [staticLower containsString:@"kaiping"];
        if (!launchToken && !adClassToken) continue;
        if (!adClassToken && !splashToken && !launchMeta) continue;
        if (launchToken) {
            NSString *family = [FLEXingAdControlHeuristics classNameFamilyKey:className];
            if (family.length > 0) {
                if ([staticLaunchFamilies containsObject:family]) continue;
                [staticLaunchFamilies addObject:family];
            }
        }
        FLEXingGlobalAdGroup *group = [FLEXingGlobalAdGroup new];
        group.className = className;
        group.sdkName = [FLEXingAdSDKPresets sdkNameForClassName:className];
        group.isStatic = YES;
        group.isLaunchHost = launchMeta;
        group.adType = launchMeta ? FLEXingAdTypeLaunch : FLEXingScoutClassAdType(className);
        // 宿主来自运行时协议 / 成员指纹，比纯类名候选强得多：给推荐档，
        // 让它成为「只改 1 个元素」的那个关键点，而不是埋在潜在类里。
        group.score = launchMeta ? 88
                    : ((launchToken && adClassToken) ? 65 : (launchToken ? 62 : 60));
        group.tier = launchMeta ? FLEXingScoutTierRecommend
                   : (group.score >= 60 ? FLEXingScoutTierSuspect : FLEXingScoutTierObserve);
        group.action = launchMeta ? FLEXingScoutActionSkipControl
                                  : FLEXingScoutActionPersistentHide;
        NSMutableArray<NSString *> *reasons = [NSMutableArray array];
        if (launchMeta) {
            [reasons addObject:[NSString stringWithFormat:
                @"运行时协议 / 成员报文命中开屏广告宿主：%@", FLEXingScoutLaunchAdMetadataEvidence(className)]];
            [reasons addObject:@"该容器同时承载 SDK 广告视图与非广告启动兜底图；只拦 SDK 子视图方法会残留启动图，宿主级隐藏才能一次性清掉"];
            [reasons addObject:@"类名不含 splash/launch，纯类名探测会漏掉；本条由运行时元数据识别"];
        }
        if (launchToken) [reasons addObject:@"运行时类表命中开屏 / 启动类名线索"];
        if (adClassToken) [reasons addObject:@"运行时类表命中广告容器 / 广告控件类名线索"];
        if (group.sdkName.length > 0) [reasons addObject:[NSString stringWithFormat:@"SDK 类指纹：%@（仅弱旁证，不单独触发 Hook）", group.sdkName]];
        if (!launchMeta) [reasons addObject:@"当前页面没有该类实例，尚未取得尺寸 / 层级 / 子树 / 交互证据"];
        group.reasons = reasons;
        group.negativeReasons = @[];
        group.conflicted = NO;
        group.broadHost = NO;
        group.preciseTarget = NO;
        if (launchMeta) {
            // 开屏宿主单独进主清单（默认勾选），不混在「潜在类」里被折叠掉。
            if (launchHostGroups.count < 3) [launchHostGroups addObject:group];
            continue;
        }
        [staticGroups addObject:group];
        if (staticGroups.count >= 120) break;
    }
    // 启动广告潜在类再收一层：多 SDK 聚合 App 会同时带 GDT / CSJ / 百度 / 聚合 SDK
    // 的十几个开屏类，按家族去重后仍有十几条。一个开屏真正只需要 1~3 个关键点，
    // 这里优先保留与方法链路同族 / Splash 命名 / 更短的 SDK 基类，最多 3 条；
    // 其余折叠进代表项说明，不再各占一行、也不再被「全选潜在类」一起勾上。
    NSMutableArray<FLEXingGlobalAdGroup *> *launchStatics = [NSMutableArray array];
    NSMutableArray<FLEXingGlobalAdGroup *> *otherStatics = [NSMutableArray array];
    for (FLEXingGlobalAdGroup *group in staticGroups) {
        if (FLEXingScoutClassLooksLaunchRelated(group.className)) {
            [launchStatics addObject:group];
        } else {
            [otherStatics addObject:group];
        }
    }
    if (launchStatics.count > 3) {
        NSSet<NSString *> *chainFamilies = self.launchChainFamilies ?: [NSSet set];
        [launchStatics sortUsingComparator:^NSComparisonResult(FLEXingGlobalAdGroup *a,
                                                               FLEXingGlobalAdGroup *b) {
            // 这里只看「家族是否落在方法链路里」：静态候选本身都带开屏命名，
            // 用 FLEXingScoutClassInLaunchChain 会全部返回 YES，失去区分度。
            NSString *fa = FLEXingScoutLaunchFamilyKey(a.className);
            NSString *fb = FLEXingScoutLaunchFamilyKey(b.className);
            BOOL ca = fa.length > 0 && [chainFamilies containsObject:fa];
            BOOL cb = fb.length > 0 && [chainFamilies containsObject:fb];
            if (ca != cb) return ca ? NSOrderedAscending : NSOrderedDescending;
            NSString *la = a.className.lowercaseString ?: @"";
            NSString *lb = b.className.lowercaseString ?: @"";
            BOOL sa = [la containsString:@"splash"] || [la containsString:@"openscreen"];
            BOOL sb = [lb containsString:@"splash"] || [lb containsString:@"openscreen"];
            if (sa != sb) return sa ? NSOrderedAscending : NSOrderedDescending;
            // 更短的通常是 SDK 基类（GDTSplashAd 优于 GDTSplashAdImp / Mediator）。
            if (a.className.length != b.className.length) {
                return a.className.length < b.className.length ? NSOrderedAscending
                                                              : NSOrderedDescending;
            }
            if (a.score != b.score) return a.score > b.score ? NSOrderedAscending : NSOrderedDescending;
            return [a.className compare:b.className];
        }];
        NSMutableArray<NSString *> *folded = [NSMutableArray array];
        for (NSUInteger i = 3; i < launchStatics.count; i++) {
            [folded addObject:launchStatics[i].className];
        }
        self.countStaticLaunchCollapsed = (NSInteger)folded.count;
        NSInteger kept = MIN((NSInteger)launchStatics.count, 3);
        NSArray<NSString *> *preview = [folded subarrayWithRange:
            NSMakeRange(0, MIN((NSUInteger)4, folded.count))];
        NSString *note = [NSString stringWithFormat:
            @"同链路另有 %lu 个开屏类已折叠（%@%@），隐藏代表类即可覆盖同族实例",
            (unsigned long)folded.count,
            [preview componentsJoinedByString:@"、"],
            folded.count > preview.count ? @"…" : @""];
        FLEXingGlobalAdGroup *keeper = launchStatics.firstObject;
        keeper.reasons = [@[note] arrayByAddingObjectsFromArray:keeper.reasons ?: @[]];
        [launchStatics removeObjectsInRange:NSMakeRange((NSUInteger)kept,
                                                        launchStatics.count - (NSUInteger)kept)];
    }
    [launchStatics addObjectsFromArray:otherStatics];
    staticGroups = launchStatics;

    self.staticGroups = [staticGroups sortedArrayUsingComparator:
        ^NSComparisonResult(FLEXingGlobalAdGroup *a, FLEXingGlobalAdGroup *b) {
            if (a.score != b.score) return a.score > b.score ? NSOrderedAscending : NSOrderedDescending;
            return [a.className compare:b.className];
        }];
    // 开屏宿主可能不止一个（App 自有 GuideView + SDK SplashCardView）。
    // 优先 App 自有实现（sdkName 为空）且带 delegate 协议、成员证据多的那个：
    // 实测自有宿主才是「一个规则同时清掉广告和启动图」的根点。自有宿主只留 1 条，
    // 纯 SDK 宿主最多留 2 条，保证「启动广告」仍然只有 1~3 个关键点。
    if (launchHostGroups.count > 1) {
        [launchHostGroups sortUsingComparator:^NSComparisonResult(FLEXingGlobalAdGroup *a,
                                                                  FLEXingGlobalAdGroup *b) {
            NSInteger pa = a.sdkName.length == 0 ? 100 : 0;
            NSInteger pb = b.sdkName.length == 0 ? 100 : 0;
            NSString *ea = FLEXingScoutLaunchAdMetadataEvidence(a.className).lowercaseString;
            NSString *eb = FLEXingScoutLaunchAdMetadataEvidence(b.className).lowercaseString;
            if ([ea containsString:@"delegate"]) pa += 30;
            if ([eb containsString:@"delegate"]) pb += 30;
            pa += (NSInteger)MIN((NSUInteger)4,
                                 [ea componentsSeparatedByString:@" / "].count) * 5;
            pb += (NSInteger)MIN((NSUInteger)4,
                                 [eb componentsSeparatedByString:@" / "].count) * 5;
            if ([ea containsString:@"card"]) pa -= 15;
            if ([eb containsString:@"card"]) pb -= 15;
            if (pa != pb) return pa > pb ? NSOrderedAscending : NSOrderedDescending;
            return [a.className compare:b.className];
        }];
        FLEXingGlobalAdGroup *topHost = launchHostGroups.firstObject;
        BOOL appOwnedTop = topHost.sdkName.length == 0;
        BOOL delegateTop = [FLEXingScoutLaunchAdMetadataEvidence(topHost.className).lowercaseString
                            containsString:@"delegate"];
        // App 自有宿主、或带开屏 delegate 协议的宿主已经足够确定，只留 1 条；
        // 只有纯 SDK 弱证据宿主才允许留 2 条兜底。
        NSUInteger keep = (appOwnedTop || delegateTop)
            ? 1 : MIN((NSUInteger)2, launchHostGroups.count);
        if (launchHostGroups.count > keep) {
            [launchHostGroups removeObjectsInRange:
                NSMakeRange(keep, launchHostGroups.count - keep)];
        }
    }
    self.launchHostGroups = [launchHostGroups copy];
    NSMutableSet<NSString *> *hostNames = [NSMutableSet set];
    for (FLEXingGlobalAdGroup *group in launchHostGroups) {
        if (group.className.length > 0) [hostNames addObject:group.className];
    }
    self.launchHostClassNames = [hostNames copy];

    // 准备打分候选：先全量收集有信号的视图，再粗排并截断到硬上限。
    // 必须先排序后截断，否则高分候选可能因为排在视图树后面被丢掉。
    for (FLEXingScoutProfile *p in self.scanProfiles) {
        // 阶段 1 是分批的，轻量画像生成时同类名统计还没跑完整棵树；
        // 这里在全树扫完后统一回填，重复度判据才准确。
        p.sameClassInstances = [self.scanClassInstanceCounts[p.className] integerValue];
        p.sameClassMaxSiblings = [self.scanClassSiblingMax[p.className] integerValue];
        if (FLEXingScoutProfileWorthDeepScan(p)) {
            [self.scanCandidates addObject:p];
        } else {
            // D1：自身类名干净、但父容器是广告 SDK 容器时才有的证据。若不在
            // 候选筛选阶段就纳入，评估阶段根本走不到这些视图，祖先证据会永远采不到。
            // 按祖先链签名缓存，单帧内同一父容器下的子视图只做一次类名分词。
            NSString *chainKey = FLEXingScoutAncestorChainKey(p.view);
            NSNumber *cached = self.scanAncestorSignalCache[chainKey];
            BOOL hasAncestor = cached ? cached.boolValue :
                               FLEXingScoutAncestorHasAdSignal(p.view);
            self.scanAncestorSignalCache[chainKey] = @(hasAncestor);
            if (hasAncestor) {
                p.ancestorAdSignal = YES;
                [self.scanCandidates addObject:p];
            }
        }
    }
    // 高分优先深挖：按轻量信号粗排，保证有限预算花在最可能是广告的视图上。
    [self.scanCandidates sortUsingComparator:^NSComparisonResult(FLEXingScoutProfile *a, FLEXingScoutProfile *b) {
        // 开屏类名 / 整屏形态参与粗排：预算有限时优先深挖启动广告，避免被前面
        // 大量浅层无信号视图挤掉（开屏是探索的重点目标）。
        NSInteger sa = (a.sdkIntegrated ? 40 : 0) + (a.sdkName.length ? 22 : 0) +
                       (a.suspiciousClass ? 18 : 0) + (a.fullScreen ? 20 : 0) +
                       (a.launchClassToken ? 24 : 0) +
                       (a.areaRatio >= kScoutLaunchCoverage ? 12 : 0) +
                       (a.bannerShaped ? 16 : 0) + (a.inCell ? 12 : 0) +
                       (a.ancestorAdSignal ? 8 : 0);
        NSInteger sb = (b.sdkIntegrated ? 40 : 0) + (b.sdkName.length ? 22 : 0) +
                       (b.suspiciousClass ? 18 : 0) + (b.fullScreen ? 20 : 0) +
                       (b.launchClassToken ? 24 : 0) +
                       (b.areaRatio >= kScoutLaunchCoverage ? 12 : 0) +
                       (b.bannerShaped ? 16 : 0) + (b.inCell ? 12 : 0) +
                       (b.ancestorAdSignal ? 8 : 0);
        if (sa != sb) return sa > sb ? NSOrderedAscending : NSOrderedDescending;
        return [a.className compare:b.className];
    }];
    // 硬预算生效点：必须「先排序、后截断」。若先按视图树顺序截断，挂在独立
    // window 上的开屏遮罩等高分候选会被前面大量无信号的浅层视图挤掉（漏网）；
    // 排序后再截断，保证有限预算始终花在最可能是广告的视图上。
    if (self.scanCandidates.count > (NSUInteger)kScoutMaxCandidates) {
        NSUInteger keep = (NSUInteger)kScoutMaxCandidates;
        [self.scanCandidates removeObjectsInRange:
            NSMakeRange(keep, self.scanCandidates.count - keep)];
    }
    // D9 弱近似：评估前一次性登记「同帧内同一类名出现在几个不同宿主 VC 分支」。
    // 只遍历候选（<= kScoutMaxCandidates），评估阶段只读，不重扫整棵视图树。
    for (FLEXingScoutProfile *p in self.scanCandidates) {
        NSString *host = FLEXingScoutHostVCClassName(p.view);
        p.hostVCClassName = host;
        if (host.length == 0) continue;
        NSMutableSet<NSString *> *hosts = self.scanClassHostVCs[p.className];
        if (!hosts) {
            hosts = [NSMutableSet set];
            self.scanClassHostVCs[p.className] = hosts;
        }
        [hosts addObject:host];
    }

    self.scanCursor = 0;
    self.scanStage = FLEXingScoutStageEvaluate;
}

/// 阶段 5：分批做子树文本采集 + 多维打分 + 按类聚合。
- (void)_scanStageEvaluateBatch {
    NSInteger processed = 0;
    NSInteger budget = self.scanTextBudget;
    while (self.scanCursor < (NSInteger)self.scanCandidates.count &&
           processed < kScoutEvaluateBatch && budget > 0) {
        FLEXingScoutProfile *p = self.scanCandidates[self.scanCursor++];
        processed++;
        // 每候选一次的多维采集放在评估批次里：祖先链类名分词与兄弟关系分析
        // 都不便宜，不能让 12000 个视图节点在树扫描阶段被逐个分词拖慢主线程。
        if (!p.ancestorAdSignal) {
            NSString *chainKey = FLEXingScoutAncestorChainKey(p.view);
            NSNumber *cached = self.scanAncestorSignalCache[chainKey];
            BOOL hit = cached ? cached.boolValue : FLEXingScoutAncestorHasAdSignal(p.view);
            self.scanAncestorSignalCache[chainKey] = @(hit);
            p.ancestorAdSignal = hit;
        }
        p.crossHostRecurrence = ([self.scanClassHostVCs[p.className] count] >= 2);
        FLEXingSiblingRelation *relation =
            [[FLEXingOcclusionAnalyzer sharedAnalyzer] analyzeSiblingsForView:p.view];
        p.sameClassSiblings = relation.sameClassSiblingCount;
        FLEXingScoutInspectSubtree(p.view, p, &budget);
        FLEXingScoutEvaluateProfile(p, self.scanTotalCells,
                                    self.cellSignatureCounts, self.cellClassSignatures);
        [self _applyDynamicEvidenceToProfile:p];
        if (FLEXingScoutProfileUsedMultiEvidence(p)) self.countMultiEvidence++;

        // 只保留「大概率就是广告」的高置信项进入清单：观察档 / 可疑档 / 证据冲突
        // 一律不列入，避免低分误伤；进入清单的项默认勾选，可直接清扫落盘为规则。
        if (FLEXingScoutProfileAdmits(p)) {
            [self _mergeProfileIntoGroups:p];
            continue;
        }

        // 命中精准度门禁：容器里确实有广告，但整类隐藏会带走正常内容。
        // 不列入清单，改为把目标下钻到子树里最小充分的广告子视图，
        // 这样「精准」体现在只屏蔽广告本身，而不是屏蔽整个内容容器。
        BOOL rejectedHost = (p.mixedContent || p.genericContainer || p.broadContentHost);
        if (!rejectedHost) continue;
        [self.scanRejectedHostClasses addObject:p.className];

        UIView *anchor = p.preciseAdAnchor;
        if (!anchor || self.scanPreciseCount >= kScoutMaxPreciseAnchors) continue;
        NSString *anchorClass = NSStringFromClass(anchor.class);
        if (!FLEXingScoutAnchorClassUsable(anchorClass, p.className)) continue;
        if ([self.scanPreciseClasses containsObject:anchorClass]) continue;
        [self.scanPreciseClasses addObject:anchorClass];
        self.scanPreciseCount++;

        FLEXingScoutProfile *ap = [self _lightProfileForView:anchor className:anchorClass];
        if (!ap) continue;
        ap.preciseTarget = YES;
        ap.preciseFromClass = p.className;
        // 下钻锚点同样走多维证据采集，避免「宿主被多维闸门拦下、锚点却缺证据」。
        ap.ancestorAdSignal = FLEXingScoutAncestorHasAdSignal(anchor);
        ap.crossHostRecurrence = ([self.scanClassHostVCs[anchorClass] count] >= 2);
        FLEXingSiblingRelation *anchorRelation =
            [[FLEXingOcclusionAnalyzer sharedAnalyzer] analyzeSiblingsForView:anchor];
        ap.sameClassSiblings = anchorRelation.sameClassSiblingCount;
        FLEXingScoutInspectSubtree(anchor, ap, &budget);
        FLEXingScoutEvaluateProfile(ap, self.scanTotalCells,
                                    self.cellSignatureCounts, self.cellClassSignatures);
        // 锚点是从「已确认含广告信号的分支」里选出来的，给它一次精确定位补分：
        // 只带一个「广告」标识、没有跳过控件和 CTA 的小广告位原本只有 40 分，
        // 会落在观察档而永远下钻不出来。冲突钳制仍然保留，不放宽误杀防线。
        if (!ap.conflicted && (ap.strongTextHits + ap.skipHits + ap.ctaHits) > 0) {
            ap.score = MIN(100, ap.score + 22);
            if (ap.score >= 80) {
                ap.tier = FLEXingScoutTierRecommend;
                if (ap.action == FLEXingScoutActionTemporary) {
                    ap.action = FLEXingScoutActionPersistentHide;
                }
            }
        }
        // 锚点落在可复用 Cell 内时必须走 F5 折叠 contentView，不能整类 hidden：
        // 类级 hidden 会随 Cell 复用把隐藏状态带到正常行。
        if (ap.inCell || ap.reusableCell) {
            ap.adType = FLEXingAdTypeFeed;
            ap.action = FLEXingScoutActionCollapseCell;
        }
        [self _applyDynamicEvidenceToProfile:ap];
        if (!FLEXingScoutProfileAdmits(ap)) continue;
        ap.reasons = [@[[NSString stringWithFormat:
                        @"已从混合容器 %@ 精确定位到广告子视图（未屏蔽容器本身）", p.className],
                        @"广告信号集中在该子分支，故按锚点类而非宿主容器落盘"]
                      arrayByAddingObjectsFromArray:ap.reasons];
        [self _mergeProfileIntoGroups:ap];
        self.countPrecise++;
    }
    self.scanTextBudget = budget;
    if (self.scanCursor >= (NSInteger)self.scanCandidates.count || budget <= 0) {
        self.countRejectedHost = (NSInteger)self.scanRejectedHostClasses.count;
        self.groups = [self.scanGroupsByClass.allValues sortedArrayUsingComparator:
            ^NSComparisonResult(FLEXingGlobalAdGroup *a, FLEXingGlobalAdGroup *b) {
                if (a.score != b.score) return a.score > b.score ? NSOrderedAscending : NSOrderedDescending;
                if (a.views.count != b.views.count) {
                    return a.views.count > b.views.count ? NSOrderedAscending : NSOrderedDescending;
                }
                return [a.className compare:b.className];
            }];
        self.scanStage = FLEXingScoutStageDone;
    }
}

/// 按类聚合：取最高分画像作为代表，合并命中理由（去重、限量）。
- (void)_mergeProfileIntoGroups:(FLEXingScoutProfile *)p {
    FLEXingGlobalAdGroup *group = self.scanGroupsByClass[p.className];
    if (!group) {
        group = [FLEXingGlobalAdGroup new];
        group.className = p.className;
        group.sdkName = p.sdkName;
        group.score = -1;
        self.scanGroupsByClass[p.className] = group;
    }
    if (FLEXingScoutClassNameHasLaunchAdMetadata(p.className)) {
        group.isLaunchHost = YES;
    }
    [group.views addObject:p.view];
    for (NSString *reason in p.reasons) {
        if (group.reasons.count >= 6) break;
        if (![group.reasons containsObject:reason]) {
            group.reasons = [group.reasons arrayByAddingObject:reason];
        }
    }
    for (NSString *reason in p.negativeReasons) {
        if (group.negativeReasons.count >= 3) break;
        if (![group.negativeReasons containsObject:reason]) {
            group.negativeReasons = [group.negativeReasons arrayByAddingObject:reason];
        }
    }
    if (p.score > group.score) {
        group.score = p.score;
        group.adType = p.adType;
        group.tier = p.tier;
        group.action = p.action;
        group.conflicted = p.conflicted;
        group.isReusableCell = p.reusableCell;
        group.screenCoverage = p.areaRatio;
        group.broadHost = p.broadContentHost;
        group.preciseTarget = p.preciseTarget;
        group.preciseFromClass = p.preciseFromClass;
        // 只在更高分画像确实找到跳过控件时覆盖：否则会用 nil 抹掉低分画像
        // 已经找到的有效目标，导致清扫时的备用跳过静默失效。
        if (p.skipTarget) group.skipTarget = p.skipTarget;
    }
}

/// 通用「主干-分支」裁决：同一广告实例里，最外层广告视图是主干，它子树内
/// 其它被判成广告的视图都是分支。主干只保留 1 行 / 1 条规则，分支折叠进主干
/// 说明。信息流、横幅、插屏、浮层都走同一套逻辑——先把树干立起来，再看枝叶。
- (NSInteger)_collapseAdBranchGroups {
    if (self.groups.count < 2) return 0;
    NSArray<FLEXingGlobalAdGroup *> *groups = self.groups;
    NSUInteger count = groups.count;
    if (count < 2) return 0;

    NSMutableArray<NSArray<UIView *> *> *samples = [NSMutableArray arrayWithCapacity:count];
    for (FLEXingGlobalAdGroup *group in groups) {
        NSMutableArray<UIView *> *views = [NSMutableArray array];
        for (UIView *view in group.views) {
            if (view) [views addObject:view];
            if (views.count >= 8) break;   // 每组最多抽样 8 个，控制 O(n²) 成本
        }
        [samples addObject:views];
    }

    // ancestorOf[i][j]：i 的某个视图是 j 的某个视图的祖先。
    BOOL *ancestor = calloc(count * count, sizeof(BOOL));
    if (!ancestor) return 0;
    for (NSUInteger i = 0; i < count; i++) {
        for (NSUInteger j = 0; j < count; j++) {
            if (i == j) continue;
            BOOL hit = NO;
            for (UIView *ancestorView in samples[i]) {
                for (UIView *descendantView in samples[j]) {
                    if (ancestorView == descendantView) continue;
                    if ([descendantView isDescendantOfView:ancestorView]) { hit = YES; break; }
                }
                if (hit) break;
            }
            ancestor[i * count + j] = hit;
        }
    }

    NSMutableIndexSet *branchIndexes = [NSMutableIndexSet indexSet];
    NSMutableDictionary<NSNumber *, NSMutableArray<NSString *> *> *branchNames = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSNumber *, NSMutableArray<NSNumber *> *> *branchGroupIndexes = [NSMutableDictionary dictionary];
    for (NSUInteger j = 0; j < count; j++) {
        FLEXingGlobalAdGroup *branch = groups[j];
        // 开屏宿主永远不被当作分支折叠，它就是启动实例的主干。
        if (branch.isLaunchHost) continue;
        NSInteger trunkIndex = -1;
        for (NSUInteger i = 0; i < count; i++) {
            if (i == j || !ancestor[i * count + j]) continue;
            // 取覆盖面积最大的祖先作为主干：越过中间层，直接挂到树干上。
            if (trunkIndex < 0 ||
                groups[i].screenCoverage > groups[(NSUInteger)trunkIndex].screenCoverage) {
                trunkIndex = (NSInteger)i;
            }
        }
        if (trunkIndex < 0) continue;
        [branchIndexes addIndex:j];
        NSNumber *key = @(trunkIndex);
        NSMutableArray<NSString *> *names = branchNames[key];
        if (!names) { names = [NSMutableArray array]; branchNames[key] = names; }
        if (branch.className.length > 0 && ![names containsObject:branch.className]) {
            [names addObject:branch.className];
        }
        NSMutableArray<NSNumber *> *indexes = branchGroupIndexes[key];
        if (!indexes) { indexes = [NSMutableArray array]; branchGroupIndexes[key] = indexes; }
        [indexes addObject:@(j)];
    }
    free(ancestor);
    if (branchIndexes.count == 0) return 0;

    NSMutableArray<FLEXingGlobalAdGroup *> *kept = [NSMutableArray array];
    for (NSUInteger i = 0; i < count; i++) {
        FLEXingGlobalAdGroup *group = groups[i];
        if ([branchIndexes containsIndex:i]) continue;
        NSArray<NSString *> *names = branchNames[@(i)];
        NSArray<NSNumber *> *foldedIndexes = branchGroupIndexes[@(i)];
        if (names.count > 0) {
            group.isTrunk = YES;
            NSArray<NSString *> *preview = [names subarrayWithRange:
                NSMakeRange(0, MIN((NSUInteger)4, names.count))];
            NSString *note = [NSString stringWithFormat:
                @"主干点：已折叠 %lu 个分支视图项（%@%@），只需处理本行",
                (unsigned long)foldedIndexes.count,
                [preview componentsJoinedByString:@"、"],
                names.count > preview.count ? @"…" : @""];
            NSMutableArray<NSString *> *reasons = [group.reasons mutableCopy]
                ?: [NSMutableArray array];
            if (![reasons containsObject:note]) [reasons insertObject:note atIndex:0];
            group.reasons = reasons;
            // 分支视图并入主干，立即隐藏仍然覆盖整棵子树。
            for (NSNumber *index in branchGroupIndexes[@(i)]) {
                [group.views addObjectsFromArray:groups[index.unsignedIntegerValue].views];
            }
        }
        [kept addObject:group];
    }
    self.countCollapsedBranchGroups = (NSInteger)branchIndexes.count;
    self.groups = kept;
    return (NSInteger)branchIndexes.count;
}

- (void)_finishScanWithReason:(nullable NSString *)reason {
    self.scanning = NO;
    self.scanElapsed = [NSDate date].timeIntervalSince1970 - self.scanStart;
    self.reportItem.title = @"清单";
    self.selectAllItem.enabled = YES;

    // 取消 / 超时 / 文本预算耗尽时，把已经聚合出的结果保留下来（不丢已有成果）。
    if (self.groups.count == 0 && self.scanGroupsByClass.count > 0) {
        self.groups = [self.scanGroupsByClass.allValues sortedArrayUsingComparator:
            ^NSComparisonResult(FLEXingGlobalAdGroup *a, FLEXingGlobalAdGroup *b) {
                if (a.score != b.score) return a.score > b.score ? NSOrderedAscending : NSOrderedDescending;
                if (a.views.count != b.views.count) {
                    return a.views.count > b.views.count ? NSOrderedAscending : NSOrderedDescending;
                }
                return [a.className compare:b.className];
            }];
    }
    self.groups = self.groups ?: @[];
    self.methodGroups = self.methodGroups ?: @[];
    self.staticGroups = self.staticGroups ?: @[];

    // 启动广告视图项按实例合并：一个开屏在屏上只有一个视觉实例，但它的视图树里
    // 有十几个自定义类。旧版逐类列出时会同时出现 SplashAdView / ContentView /
    // SkipButton / LogoView…，看起来「识别了几十个启动广告」，实际只需处理 1 个。
    // 这里只保留代表项（优先整屏覆盖、其次分数），其余视图合并进代表项的即时处理
    // 列表，但不再各占一行、不再各生成一条规则。
    if (self.groups.count > 1) {
        // 判定口径从「adType == 启动」放宽到「属于启动链路家族」：开屏 SDK 的
        // 各层子视图几何不同，常被分别判成横幅 / 内嵌，旧逻辑只合并 adType 正好
        // 是启动的那部分，其它层仍各占一行。家族判定把它们都收进同一实例。
        NSSet<NSString *> *chainFamilies = self.launchChainFamilies ?: [NSSet set];
        NSMutableArray<FLEXingGlobalAdGroup *> *collapsed = [NSMutableArray array];
        FLEXingGlobalAdGroup *launchRepresentative = nil;
        NSInteger mergedLaunch = 0;
        for (FLEXingGlobalAdGroup *group in self.groups) {
            BOOL launchChain = (group.adType == FLEXingAdTypeLaunch) ||
                FLEXingScoutClassInLaunchChain(group.className, chainFamilies);
            if (!launchChain) {
                [collapsed addObject:group];
                continue;
            }
            if (!launchRepresentative) {
                launchRepresentative = group;
                [collapsed addObject:group];
                continue;
            }
            // 开屏宿主优先于广告子视图：宿主通常整屏覆盖，且隐藏它能同时清掉
            // 非广告启动兜底图（实测 CSJ 子视图方法被拦后会残留启动图）。
            BOOL better = (group.isLaunchHost && !launchRepresentative.isLaunchHost);
            if (group.isLaunchHost == launchRepresentative.isLaunchHost) {
                better = group.screenCoverage > launchRepresentative.screenCoverage;
                if (!better && group.screenCoverage == launchRepresentative.screenCoverage) {
                    better = group.score > launchRepresentative.score;
                }
            }
            if (better) {
                FLEXingGlobalAdGroup *previous = launchRepresentative;
                NSUInteger index = [collapsed indexOfObjectIdenticalTo:previous];
                if (index != NSNotFound) [collapsed replaceObjectAtIndex:index withObject:group];
                launchRepresentative = group;
                // 新代表接手旧代表已收集的视图，保证即时隐藏仍然覆盖原组。
                [launchRepresentative.views addObjectsFromArray:previous.views];
            } else {
                // 立即隐藏仍然覆盖原组的所有视图；只是清单/规则只保留代表项。
                [launchRepresentative.views addObjectsFromArray:group.views];
            }
            mergedLaunch++;
        }
        if (launchRepresentative) {
            // 合并后的唯一一行必须回到「启动广告」分组：否则会出现
            // 「横幅广告 · SplashXXX」这种自相矛盾的标题。
            if (!launchRepresentative.isReusableCell) {
                launchRepresentative.adType = FLEXingAdTypeLaunch;
                if (launchRepresentative.action != FLEXingScoutActionTemporary &&
                    launchRepresentative.action != FLEXingScoutActionDataLayerOnly) {
                    launchRepresentative.action = FLEXingScoutActionSkipControl;
                }
            }
            NSMutableArray<NSString *> *reasons = [launchRepresentative.reasons mutableCopy]
                ?: [NSMutableArray array];
            NSString *note = mergedLaunch > 0
                ? [NSString stringWithFormat:
                    @"同一启动实例的其它 %ld 个视图 / 类已合并到本行，只需处理这一个代表点",
                    (long)mergedLaunch]
                : @"同一启动实例的多个层已合并为这一个代表点";
            if (![reasons containsObject:note]) [reasons insertObject:note atIndex:0];
            launchRepresentative.reasons = reasons;
        }
        self.countMergedLaunchGroups = mergedLaunch;
        if (mergedLaunch > 0) self.groups = collapsed;
    }

    // ── 开屏宿主提升 ─────────────────────────────────────────────────────
    // 运行时协议 / 成员识别出的宿主容器（如 BS_AppGuideView）比 SDK 广告子视图
    // 更接近根点：它同时装着广告视图和非广告启动兜底图。实测只拦
    // CSJNativeExpressAdView -nativeAd 时广告没了但会残留启动图；宿主整页隐藏
    // 才能一次清掉。这里把宿主提升为主清单唯一的启动行，并折叠其它启动子视图行。
    NSArray<FLEXingGlobalAdGroup *> *hostGroups = self.launchHostGroups ?: @[];
    // 扫到开屏正在显示时，宿主类会被 liveNames 排除、进不了静态宿主列表；
    // 这里把视图阶段识别出的 isLaunchHost 也并进来，保证两种时机口径一致。
    NSMutableSet<NSString *> *mergedHostNames =
        [NSMutableSet setWithSet:self.launchHostClassNames ?: [NSSet set]];
    for (FLEXingGlobalAdGroup *group in self.groups) {
        if (group.isLaunchHost && group.className.length > 0) {
            [mergedHostNames addObject:group.className];
        }
    }
    self.launchHostClassNames = [mergedHostNames copy];
    if (self.launchHostClassNames.count > 0) {
        NSSet<NSString *> *hostNames = self.launchHostClassNames;
        NSMutableArray<FLEXingGlobalAdGroup *> *kept = [NSMutableArray array];
        NSMutableSet<NSString *> *usedHosts = [NSMutableSet set];
        for (FLEXingGlobalAdGroup *group in self.groups) {
            BOOL launchChain = (group.adType == FLEXingAdTypeLaunch) ||
                FLEXingScoutClassInLaunchChain(group.className, self.launchChainFamilies);
            if ([hostNames containsObject:group.className]) {
                group.isLaunchHost = YES;
                group.adType = FLEXingAdTypeLaunch;
                group.tier = FLEXingScoutTierRecommend;
                group.action = FLEXingScoutActionSkipControl;
                NSMutableArray<NSString *> *reasons = [group.reasons mutableCopy] ?: [NSMutableArray array];
                NSString *note = @"开屏宿主容器：整页隐藏可同时清掉 SDK 广告与非广告启动兜底图";
                if (![reasons containsObject:note]) [reasons insertObject:note atIndex:0];
                group.reasons = reasons;
                [kept addObject:group];
                [usedHosts addObject:group.className];
                continue;
            }
            // 宿主已覆盖整个启动实例，其它启动子视图行不再重复出现。
            if (launchChain) continue;
            [kept addObject:group];
        }
        for (FLEXingGlobalAdGroup *host in hostGroups) {
            if (host.className.length == 0 ||
                [usedHosts containsObject:host.className]) continue;
            [kept addObject:host];
        }
        self.groups = [kept sortedArrayUsingComparator:
            ^NSComparisonResult(FLEXingGlobalAdGroup *a, FLEXingGlobalAdGroup *b) {
                if (a.isLaunchHost != b.isLaunchHost) {
                    return a.isLaunchHost ? NSOrderedAscending : NSOrderedDescending;
                }
                if (a.score != b.score) return a.score > b.score ? NSOrderedAscending : NSOrderedDescending;
                if (a.views.count != b.views.count) {
                    return a.views.count > b.views.count ? NSOrderedAscending : NSOrderedDescending;
                }
                return [a.className compare:b.className];
            }];
    }

    // 主干-分支折叠：对信息流 / 横幅 / 插屏 / 浮层同样生效。先立主干，
    // 再把子树里其它广告视图作为分支降权折叠，避免一棵广告树冒出十几行。
    [self _collapseAdBranchGroups];

    // 旧规则复核：此前版本可能已经为混合容器生成了整类隐藏规则。新版不再生成，
    // 但旧规则仍在生效，必须明确提示用户在管理 App 里删除，否则内容依旧被抹掉。
    if (self.scanRejectedHostClasses.count > 0) {
        // 取消 / 超时 / 预算耗尽时评估批次可能没有走到收尾分支，这里补齐统计。
        if (self.countRejectedHost == 0) {
            self.countRejectedHost = (NSInteger)self.scanRejectedHostClasses.count;
        }
        NSArray<FLEXingRule *> *rules =
            [[FLEXingRuleStore sharedStore] localRulesForBundle:self.bundleID ?: @""];
        NSMutableArray<NSString *> *stale = [NSMutableArray array];
        for (FLEXingRule *rule in rules) {
            if (!rule.enabled || rule.layer != FLEXingRuleLayerL2) continue;
            if (![self.scanRejectedHostClasses containsObject:rule.className]) continue;
            BOOL fromScout = [rule.note hasPrefix:kScoutRuleNotePrefix] ||
                             [rule.name hasPrefix:@"全局广告清扫 ·"];
            if (!fromScout) continue;
            if (rule.action != FLEXingRuleActionPersistentHidden &&
                rule.action != FLEXingRuleActionHidden) continue;
            [stale addObject:rule.className];
            if (stale.count >= 4) break;
        }
        self.staleHostRuleNames = stale;
    }

    // 释放扫描中间态：避免强引用整个视图树。
    self.scanClassInstanceCounts = nil;
    self.scanClassSiblingMax = nil;
    self.scanRejectedHostClasses = nil;
    self.scanPreciseClasses = nil;
    self.scanStack = nil;
    self.scanSeen = nil;
    self.scanProfiles = nil;
    self.scanCandidates = nil;
    self.scanGroupsByClass = nil;
    self.cellClassSignatures = nil;
    self.scanLaunchRoots = nil;
    self.scanListContainers = nil;
    self.scanListHostClasses = nil;
    self.scanLaunchClassNames = nil;
    self.scanLiveClassNames = nil;

    for (FLEXingGlobalAdGroup *group in self.groups) {
        switch (group.adType) {
            case FLEXingAdTypeLaunch:       self.countLaunch++; break;
            case FLEXingAdTypeBanner:       self.countBanner++; break;
            case FLEXingAdTypeFeed:         self.countFeed++; break;
            case FLEXingAdTypeInterstitial: self.countInterstitial++; break;
            case FLEXingAdTypeFloating:     self.countFloating++; break;
            default:                        self.countEmbedded++; break;
        }
        switch (group.tier) {
            case FLEXingScoutTierRecommend: self.countRecommend++; break;
            case FLEXingScoutTierSuspect:   self.countSuspect++; break;
            default:                        self.countObserve++; break;
        }
        if (group.conflicted) self.countConflict++;
    }

    [self _refreshAppliedState];
    @try { [self _rebuildEvidenceRows]; } @catch (__unused NSException *exception) { self.evidenceRows = @[]; }
    [self _applyDefaultSelection];
    [self.tableView reloadData];
    [self _updateCleanButton];

    NSString *summary = [self _scanSummaryText];
    [self _setHeaderText:reason.length > 0
        ? [NSString stringWithFormat:@"%@\n%@", reason, summary] : summary];

    if (self.groups.count == 0 && self.methodGroups.count == 0 &&
        self.staticGroups.count == 0 && !self.didShowEmptyAlert) {
        self.didShowEmptyAlert = YES;
        NSString *prefix = reason.length > 0
            ? [NSString stringWithFormat:@"%@\n\n", reason] : @"";
        [self _showAlertWithTitle:@"未发现广告特征"
                          message:[NSString stringWithFormat:
                              @"%@已扫描 %ld 个视图和 %ld 个广告类，均未命中。\n"
                              @"可先让广告出现在屏幕上，关闭本页后重新打开扫描。",
                              prefix, (long)self.scannedViewCount, (long)self.scannedClassCount]
                           onClose:NO];
    }
}

- (NSString *)_scanSummaryText {
    NSInteger total = (NSInteger)self.groups.count;
    NSInteger staticTotal = (NSInteger)self.staticGroups.count;
    NSInteger staticAdded = 0, staticDisabled = 0;
    for (FLEXingGlobalAdGroup *group in self.staticGroups) {
        if (group.hasExistingRule || group.hasPreciseRule || group.hasMethodRule) staticAdded++;
        else if (group.hasDisabledRule) staticDisabled++;
    }
    NSString *status = self.scanCancelled ? @"已取消" : (self.scanElapsed > kScoutTimeout ? @"超时" : @"完成");
    NSString *staticState = staticDisabled > 0
        ? [NSString stringWithFormat:@"已加入 %ld · 已停用 %ld", (long)staticAdded, (long)staticDisabled]
        : [NSString stringWithFormat:@"已加入 %ld", (long)staticAdded];
    return [NSString stringWithFormat:
        @"扫描%@ · 耗时 %.2fs · 已扫描 %ld 视图\n"
        @"广告类 %ld 个（视图 %ld · 方法 %ld）· 潜在广告类 %ld 个（%@）",
        status, self.scanElapsed, (long)self.scannedViewCount,
        (long)(total + (NSInteger)self.methodGroups.count),
        (long)total, (long)self.methodGroups.count,
        (long)staticTotal, staticState];
}

#pragma mark - 规则联动 / 默认勾选

- (void)_applicationDidBecomeActive:(NSNotification *)notification {
    [[FLEXingRuleStore sharedStore] reloadFromDisk];
    [self _rulesDidChange];
}

- (void)_refreshAppliedState {
    // 用包含停用项的完整本地规则列表：停用的规则也要在清单里标成「已停用」，
    // 不能因为 mergedSnapshot 只保留启用规则就当作「未加入」。
    NSArray<FLEXingRule *> *rules =
        [[FLEXingRuleStore sharedStore] localRulesForBundle:self.bundleID ?: @""] ?: @[];
    [self _applyRulesSnapshot:rules];
}

/// 规则变更通知：规则页 / 方法选择器 / 独立管理 App 的增删启停都会走到这里。
/// 只刷新联动标识与已添加数，不重建扫描结果、不重置用户勾选。
- (void)_rulesDidChange {
    __weak typeof(self) weakSelf = self;
    void (^apply)(void) = ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || strongSelf.pageDismissed || strongSelf.scanning) return;

        // 保留当前勾选：reloadData 后显式恢复，避免规则变化把用户挑好的清单清空。
        NSArray<NSIndexPath *> *selected = [strongSelf.tableView indexPathsForSelectedRows];
        // 14 维评分含 D13 历史采纳率，规则变了缓存必须失效。
        [strongSelf.dimensionScoreCache removeAllObjects];
        [strongSelf _refreshAppliedState];
        [strongSelf.tableView reloadData];
        for (NSIndexPath *path in selected) {
            NSInteger sections = [strongSelf.tableView numberOfSections];
            if (path.section < 0 || path.section >= sections) continue;
            if (path.row < 0 ||
                path.row >= [strongSelf.tableView numberOfRowsInSection:path.section]) continue;
            // 刚变成「已加入 / 已停用」的静态候选不可再选，避免停在勾选态被再次清扫。
            if (![strongSelf _isSelectableIndexPath:path]) continue;
            [strongSelf.tableView selectRowAtIndexPath:path
                                              animated:NO
                                        scrollPosition:UITableViewScrollPositionNone];
        }
        [strongSelf _updateCleanButton];
    };
    if ([NSThread isMainThread]) apply();
    else dispatch_async(dispatch_get_main_queue(), apply);
}

- (void)_applyRulesSnapshot:(NSArray<FLEXingRule *> *)rules {
    for (FLEXingGlobalAdGroup *group in self.groups) {
        NSInteger state = [self _existingViewRuleStateForClass:group.className rules:rules];
        group.hasExistingRule = (state == 1);
        group.hasDisabledRule = (state == 2);
        group.hasPreciseRule = [self _hasExistingPreciseRuleForGroup:group rules:rules];
        NSInteger methodState = [self _existingMethodRuleStateForClass:group.className rules:rules];
        group.hasMethodRule = (methodState == 1);
        if (methodState == 2 && state == 0 && !group.hasPreciseRule) group.hasDisabledRule = YES;
        group.versionReview = [self _needsVersionReviewForClass:group.className rules:rules];
    }
    for (FLEXingGlobalAdGroup *group in self.staticGroups) {
        NSInteger state = [self _existingViewRuleStateForClass:group.className rules:rules];
        group.hasExistingRule = (state == 1);
        group.hasDisabledRule = (state == 2);
        group.hasPreciseRule = [self _hasExistingPreciseRuleForGroup:group rules:rules];
        // 静态类没有当前实例：用户常通过「全局类 / 规则编辑器」给这些类加 L1 方法规则，
        // 只查 L2 视图规则会把「已在规则」的类误标成未加入。
        NSInteger methodState = [self _existingMethodRuleStateForClass:group.className rules:rules];
        group.hasMethodRule = (methodState == 1);
        if (methodState == 2 && state == 0 && !group.hasPreciseRule) group.hasDisabledRule = YES;
        group.versionReview = [self _needsVersionReviewForClass:group.className rules:rules];
    }

    for (FLEXingGlobalAdMethodGroup *group in self.methodGroups) {
        NSInteger added = 0;
        NSInteger disabled = 0;
        for (FLEXingAdControlSuggestion *suggestion in group.suggestions) {
            FLEXingRule *draft = [FLEXingAdControlHeuristics draftRuleFromSuggestion:suggestion
                                                                           bundleID:self.bundleID ?: @""];
            if (!draft) continue;
            for (FLEXingRule *existing in rules) {
                if (existing.layer != FLEXingRuleLayerL1) continue;
                if (![existing.className isEqualToString:draft.className]) continue;
                if (![existing.selector isEqualToString:draft.selector]) continue;
                if (existing.isClassMethod != draft.isClassMethod) continue;
                if (FLEXingRuleMatchesSuggestion(existing, draft)) {
                    added++;
                    if (!existing.enabled) disabled++;
                    break;
                }
            }
        }
        group.addedCount = added;
        group.disabledAddedCount = disabled;
    }
}

/// 返回该类已有的同类隐藏规则状态：0 = 无，1 = 启用中，2 = 存在但全部已停用。
- (NSInteger)_existingViewRuleStateForClass:(NSString *)className
                                      rules:(NSArray<FLEXingRule *> *)rules {
    if (className.length == 0) return 0;
    BOOL foundDisabled = NO;
    for (FLEXingRule *rule in rules) {
        if (![rule.className isEqualToString:className]) continue;
        if (rule.preciseTargeting) continue;
        BOOL viewHideAction = (rule.action == FLEXingRuleActionPersistentHidden ||
                               rule.action == FLEXingRuleActionHidden ||
                               rule.action == FLEXingRuleActionAlphaZero ||
                               rule.action == FLEXingRuleActionRemoveFromSuperview ||
                               rule.action == FLEXingRuleActionDisableInteraction ||
                               rule.action == FLEXingRuleActionCollapseAdCell);
        // 视图层动作即视为类级视图规则（兼容旧版把持久隐藏误标成 L1 的规则）。
        if (rule.layer != FLEXingRuleLayerL2 && !viewHideAction) continue;
        if (viewHideAction) {
            if (rule.enabled) return 1;
            foundDisabled = YES;
        }
    }
    return foundDisabled ? 2 : 0;
}

/// 返回该类已有的 L1 方法规则状态：0 = 无，1 = 启用中，2 = 存在但全部已停用。
- (NSInteger)_existingMethodRuleStateForClass:(NSString *)className
                                        rules:(NSArray<FLEXingRule *> *)rules {
    if (className.length == 0) return 0;
    BOOL foundDisabled = NO;
    for (FLEXingRule *rule in rules) {
        if (rule.layer != FLEXingRuleLayerL1) continue;
        if (![rule.className isEqualToString:className]) continue;
        if (rule.enabled) return 1;
        foundDisabled = YES;
    }
    return foundDisabled ? 2 : 0;
}

/// 精准规则只覆盖某一处结构，不代表整类已处理；这里单独标记用于展示「已添加（仅此位置）」，
/// 不参与默认勾选判断，避免一条精准规则挡住其它同类广告位的清扫。
- (BOOL)_hasExistingPreciseRuleForGroup:(FLEXingGlobalAdGroup *)group
                                  rules:(NSArray<FLEXingRule *> *)rules {
    if (group.className.length == 0) return NO;
    UIView *anchor = group.views.firstObject;
    // 静态候选没有当前实例，无法比对结构签名：同类精准规则存在即视为已覆盖（仅展示用途）。
    if (!anchor) {
        for (FLEXingRule *rule in rules) {
            if (rule.layer != FLEXingRuleLayerL2 || !rule.preciseTargeting) continue;
            if ([rule.className isEqualToString:group.className]) return YES;
        }
        return NO;
    }

    NSMutableArray<NSString *> *ancestorNames = [NSMutableArray array];
    UIView *ancestor = anchor.superview;
    NSInteger depth = 0;
    while (ancestor && depth++ < 4) {
        [ancestorNames addObject:NSStringFromClass(ancestor.class) ?: @""];
        ancestor = ancestor.superview;
    }
    NSString *signature = [ancestorNames componentsJoinedByString:@">"];
    NSString *windowClass = anchor.window ? NSStringFromClass(anchor.window.class) : nil;
    NSInteger sameClassIndex = 0;
    if (anchor.superview) {
        for (UIView *sibling in anchor.superview.subviews) {
            if (sibling == anchor) break;
            if ([NSStringFromClass(sibling.class) isEqualToString:group.className]) sameClassIndex++;
        }
    }

    for (FLEXingRule *rule in rules) {
        if (rule.layer != FLEXingRuleLayerL2 || !rule.preciseTargeting) continue;
        if (![rule.className isEqualToString:group.className]) continue;
        if (rule.ancestorSignature.length > 0 &&
            ![rule.ancestorSignature isEqualToString:signature]) continue;
        BOOL sameWindow = (rule.windowClass.length == 0 && windowClass.length == 0) ||
                          [rule.windowClass isEqualToString:windowClass];
        if (!sameWindow) continue;
        if (rule.sameClassIndex != sameClassIndex) continue;
        if (rule.action == FLEXingRuleActionPersistentHidden ||
            rule.action == FLEXingRuleActionHidden ||
            rule.action == FLEXingRuleActionCollapseAdCell) {
            return YES;
        }
    }
    return NO;
}

/// 规则记录的 App 版本与当前不一致时提示复核（防 App 大版本更新后旧路径错位）。
- (BOOL)_needsVersionReviewForClass:(NSString *)className
                             rules:(NSArray<FLEXingRule *> *)rules {
    if (self.appVersion.length == 0) return NO;
    for (FLEXingRule *rule in rules) {
        if (![rule.className isEqualToString:className]) continue;
        // 只对「全局探索」自己生成的规则做版本复核，避免误标用户手工规则。
        BOOL fromScout = [rule.note hasPrefix:kScoutRuleNotePrefix] ||
                         [rule.name hasPrefix:@"全局广告清扫 ·"];
        if (!fromScout) continue;
        if (rule.appVersionCreated.length == 0) continue;
        if (![rule.appVersionCreated isEqualToString:self.appVersion]) return YES;
    }
    return NO;
}

/// 默认只勾选「建议屏蔽」且无证据冲突、非共用 Cell、非版本待复核的项。
- (void)_applyDefaultSelection {
    for (NSIndexPath *indexPath in [self _allIndexPaths]) {
        BOOL select = NO;
        if ([self _isMethodSection:indexPath.section]) {
            FLEXingGlobalAdMethodGroup *group = self.methodGroups[indexPath.row];
            // 启动链路（已收敛到 ≤3 个根点）无论角色一律默认勾选：
            // 这正是「只需改 3 个以内的关键元素即可控制启动广告」的落点。
            BOOL launchChain = NO;
            for (FLEXingAdControlSuggestion *suggestion in group.suggestions) {
                NSString *key = [NSString stringWithFormat:@"%d|%@|%@",
                                 suggestion.isClassMethod ? 1 : 0,
                                 suggestion.className, suggestion.selector];
                if ([self.launchMethodKeys containsObject:key]) { launchChain = YES; break; }
            }
            // 已识别出开屏宿主时，不再默认勾选 SDK 子视图的方法链路：
            // 实测只拦 CSJNativeExpressAdView -nativeAd 会残留启动图，宿主整页
            // 隐藏才是那个真正「1 个就够」的关键点。非启动类方法建议保持原规则。
            select = launchChain ? (self.launchHostClassNames.count == 0)
                                 : (group.role == FLEXingAdControlRoleDataModel ||
                                    group.role == FLEXingAdControlRolePage);
        } else if (![self _isStaticSection:indexPath.section]) {
            FLEXingGlobalAdGroup *group = self.groups[indexPath.row];
            // 启动广告已有方法级根除点时，视图隐藏只是兜底，不再默认勾选，
            // 避免用户以为「又要多改一个元素」。宿主行本身就是关键点，必须保留勾选。
            BOOL coveredByLaunchMethod = !group.isLaunchHost &&
                self.launchHostClassNames.count == 0 &&
                self.launchMethodKeys.count > 0 &&
                FLEXingScoutClassInLaunchChain(group.className, self.launchChainFamilies);
            select = (group.tier == FLEXingScoutTierRecommend &&
                      !group.conflicted && !group.versionReview &&
                      group.action != FLEXingScoutActionDataLayerOnly &&
                      !group.hasExistingRule && !group.hasMethodRule && !coveredByLaunchMethod);
        }
        if (select) {
            [self.tableView selectRowAtIndexPath:indexPath
                                        animated:NO
                                  scrollPosition:UITableViewScrollPositionNone];
        } else {
            [self.tableView deselectRowAtIndexPath:indexPath animated:NO];
        }
    }
    self.allSelected = NO;
}

#pragma mark - 生命周期

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"全局广告探索";
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 88;
    self.tableView.allowsMultipleSelectionDuringEditing = YES;
    [self.tableView setEditing:YES animated:NO];
    // 批量选择用 iOS 13+ 原生多选交互（见 shouldBeginMultipleSelectionInteraction
    // 三个代理方法），与 MethodPicker / 管理 App 规则列表 / FLEX 探查器行为一致：
    // 两指拖动、长按行拖动、编辑态沿左侧勾选框单指滑选，都是系统自带能力。

    // 规则页 / 方法选择器 / 独立管理 App 添加、删除、启停规则后都会触发规则热重载。
    // 本页缓存了「已添加」标记与已添加方法数，必须跟随热重载同步刷新。
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(_rulesDidChange)
                                                 name:FLEXingRuleStoreDidReloadNotification
                                               object:nil];
    // 从管理 App / 其它进程改完规则切回本 App 时补一次同步（后台期间 Darwin 通知可能未送达）。
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(_applicationDidBecomeActive:)
                                                 name:UIApplicationDidBecomeActiveNotification
                                               object:nil];

    UIView *headerContainer = [[UIView alloc] initWithFrame:
        CGRectMake(0, 0, CGRectGetWidth(self.tableView.bounds), 88)];
    UILabel *label = [[UILabel alloc] initWithFrame:
        CGRectMake(16, 10, CGRectGetWidth(self.tableView.bounds) - 32, 68)];
    label.numberOfLines = 0;
    label.font = [UIFont systemFontOfSize:12];
    label.textColor = [UIColor secondaryLabelColor];
    label.text = @"准备扫描…";
    [headerContainer addSubview:label];
    self.headerLabel = label;
    self.externalIntelLine = FLEXingScoutExternalIntelLine(NULL);
    self.tableView.tableHeaderView = headerContainer;
    label.userInteractionEnabled = YES;
    [label addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self
                                                                       action:@selector(_externalIntelTapped)]];

    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemClose
                             target:self action:@selector(_closeTapped)];

    // 启动/插屏「备用跳过」：默认关闭（直接隐藏更快），可在这里或管理 App 里开启。
    self.adSkipFallbackItem = [[UIBarButtonItem alloc]
        initWithTitle:@"备用跳过:关" style:UIBarButtonItemStylePlain
               target:self action:@selector(_adSkipFallbackTapped)];
    // 深度扫描：45 秒有界观察窗，采集跨页面复现 / 页面切换重载 / 倒计时递减。
    self.deepScanItem = [[UIBarButtonItem alloc]
        initWithTitle:@"深度扫描" style:UIBarButtonItemStylePlain
               target:self action:@selector(_deepScanTapped)];
    self.navigationItem.rightBarButtonItems = @[self.adSkipFallbackItem, self.deepScanItem];

    self.selectAllItem = [[UIBarButtonItem alloc]
        initWithTitle:@"全选清单" style:UIBarButtonItemStylePlain
               target:self action:@selector(_toggleSelectAll)];
    self.reportItem = [[UIBarButtonItem alloc]
        initWithTitle:@"停止" style:UIBarButtonItemStylePlain
               target:self action:@selector(_reportTapped)];

    self.cleanItem = [[UIBarButtonItem alloc]
        initWithTitle:@"清扫选中" style:UIBarButtonItemStyleDone
               target:self action:@selector(_cleanSelected)];
    // 「潜在广告类」局部全选：固定在「清扫选中」左侧，只勾本区，不影响顶部全选清单。
    self.staticSelectAllItem = [[UIBarButtonItem alloc]
        initWithTitle:@"全选潜在类" style:UIBarButtonItemStyleDone
               target:self action:@selector(_staticSelectAllTapped)];
    UIBarButtonItem *space = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil];
    self.toolbarItems = @[space, self.staticSelectAllItem, self.cleanItem, space];
    [self.navigationController setToolbarHidden:NO animated:NO];

    // 「备用跳过 / 深度扫描 / 全选 / 停止 / 清扫选中」统一字体与颜色。
    FLEXingApplyUniformAppearance(self);

    // 不要在 viewDidLoad 里同步开扫：SDK 检测 + 第一批视图树采集是同步重活，
    // 会把 present 动画和首个触摸事件一起堵死，观感就是「点 ads 之后卡住」。
    // 让页面先完成呈现（进度文案、停止 / 关闭按钮立即可用），下一 runloop 再开扫。
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || strongSelf.pageDismissed) return;
        [strongSelf _startScan];
    });
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    // 空结果提示已移到扫描完成时（_finishScanWithReason:），这里不再重复判断。
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    // 手势下滑关闭 formSheet 时不经过 _closeTapped，这里同样要掐掉排队中的扫描，
    // 否则状态机会在页面已经不可见后继续跑满超时。
    if (self.isBeingDismissed || self.navigationController.isBeingDismissed) {
        self.pageDismissed = YES;
        self.scanning = NO;
        self.scanCancelled = YES;
        // 观察窗用 dispatch_after 链驱动，页面关闭必须立刻掐断，不留常驻采样。
        [self.observationSession stop];
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.navigationController setToolbarHidden:NO animated:animated];
    [self _refreshAdSkipFallbackItem];
    // 从规则编辑器 / 独立管理 App 返回时兜底同步一次，避免通知因页面重建或跨进程丢失。
    if (self.groups.count > 0 || self.methodGroups.count > 0 || self.staticGroups.count > 0) {
        [[FLEXingRuleStore sharedStore] reloadFromDisk];
        [self _rulesDidChange];
    }
    FLEXingApplyUniformAppearance(self);
}

/// 导航栏按钮标题反映当前 App 的有效状态；同时提供「跟随全局默认 / 开启 / 关闭」三选。
- (void)_refreshAdSkipFallbackItem {
    BOOL enabled = [self _adSkipFallbackEnabled];
    NSNumber *override = FLEXingGetAdSkipFallbackOverride(self.bundleID ?: @"");
    NSString *suffix = override
        ? (enabled ? @"开(本App)" : @"关(本App)")
        : (enabled ? @"开(默认)" : @"关");
    self.adSkipFallbackItem.title = [NSString stringWithFormat:@"备用跳过:%@", suffix];
    // 语义色保留（开=橙 / 关=蓝），但字体与前景色仍走统一外观，不受宿主 App 影响。
    FLEXingStyleBarButtonItem(self.adSkipFallbackItem,
                              enabled ? FLEXingUIWarningColor() : FLEXingUIAccentColor());
}

- (void)_adSkipFallbackTapped {
    NSString *bundleID = self.bundleID ?: NSBundle.mainBundle.bundleIdentifier ?: @"";
    NSNumber *override = FLEXingGetAdSkipFallbackOverride(bundleID);
    NSString *current = override
        ? [NSString stringWithFormat:@"当前：%@（仅本 App）", override.boolValue ? @"开启" : @"关闭"]
        : [NSString stringWithFormat:@"当前：%@（默认）",
           FLEXingIsAdSkipFallbackEnabledForBundle(bundleID) ? @"开启" : @"关闭"];

    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"启动广告备用跳过"
        message:[NSString stringWithFormat:
            @"%@\n\n我们识别到广告会直接隐藏（更快、无副作用）。开启备用跳过后："
            @"冷启动后 10 秒内跳过文字出现即拦截，另有每 0.3 秒一次兜底扫描（最多 33 次），"
            @"10 秒后开屏仍在则低频延长观察至 20 秒，命中一次即停止；"
            @"探索页清扫启动/插屏广告时也会先试跳过，失败再隐藏。"
            @"这一步慢一层，依赖广告真的放了可点控件，且不会落盘为常驻规则。\n\n"
            @"开启期间会自动学习跳过按钮位置：位置稳定就记忆与识别交替，周期性移动就按周期预测，"
            @"找不到规律只用识别；关闭时自动清除已学习的位置。",
            current]
        preferredStyle:UIAlertControllerStyleActionSheet];

    [sheet addAction:[UIAlertAction actionWithTitle:@"开启（仅本 App，自动学习）"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        FLEXingSaveAdSkipFallbackOverride(bundleID, YES);
        [self _refreshAdSkipFallbackItem];
        [self.tableView reloadData];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"关闭（仅本 App，清除已学习位置）"
        style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        FLEXingSaveAdSkipFallbackOverride(bundleID, NO);
        [self _refreshAdSkipFallbackItem];
        [self.tableView reloadData];
    }]];
    if (override) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"恢复默认（清除本 App 覆盖）"
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            FLEXingClearAdSkipFallbackOverride(bundleID);
            [self _refreshAdSkipFallbackItem];
            [self.tableView reloadData];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];

    sheet.popoverPresentationController.barButtonItem = self.adSkipFallbackItem;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (BOOL)_isMethodSection:(NSInteger)section {
    return section == 1 && self.methodGroups.count > 0;
}

- (BOOL)_isStaticSection:(NSInteger)section {
    if (self.staticGroups.count == 0) return NO;
    NSInteger expected = self.methodGroups.count > 0 ? 2 : 1;
    return section == expected;
}

- (NSArray<NSIndexPath *> *)_allIndexPaths {
    NSMutableArray<NSIndexPath *> *paths = [NSMutableArray array];
    for (NSInteger row = 0; row < (NSInteger)self.groups.count; row++) {
        [paths addObject:[NSIndexPath indexPathForRow:row inSection:0]];
    }
    if (self.methodGroups.count > 0) {
        for (NSInteger row = 0; row < (NSInteger)self.methodGroups.count; row++) {
            [paths addObject:[NSIndexPath indexPathForRow:row inSection:1]];
        }
    }
    return paths;
}

#pragma mark - Table

- (NSInteger)_evidenceSectionIndex {
    return 1 + (self.methodGroups.count > 0 ? 1 : 0) + (self.staticGroups.count > 0 ? 1 : 0);
}

- (BOOL)_isEvidenceSection:(NSInteger)section {
    return section == [self _evidenceSectionIndex];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    // 最后一个分区固定为「视图 / 数据 / 配置」三类候选（扫描结束后才有行）。
    return [self _evidenceSectionIndex] + 1;
}

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    // 证据分区只读：不出现多选勾选框，也不会被「全选 / 清扫」带上。
    if ([self _isEvidenceSection:indexPath.section]) return NO;
    // 潜在广告类里已加入 / 已停用的行只展示状态，不显示可勾选框。
    if ([self _isStaticSection:indexPath.section]) {
        if (indexPath.row < 0 || indexPath.row >= (NSInteger)self.staticGroups.count) return NO;
        return [self _isStaticGroupSelectable:self.staticGroups[(NSUInteger)indexPath.row]];
    }
    return YES;
}

- (BOOL)tableView:(UITableView *)tableView shouldIndentWhileEditingRowAtIndexPath:(NSIndexPath *)indexPath {
    return ![self _isEvidenceSection:indexPath.section];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if ([self _isEvidenceSection:section]) return (NSInteger)self.evidenceRows.count;
    if ([self _isMethodSection:section]) return (NSInteger)self.methodGroups.count;
    if ([self _isStaticSection:section]) return (NSInteger)self.staticGroups.count;
    return (NSInteger)self.groups.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if ([self _isEvidenceSection:section]) {
        return self.evidenceRows.count > 0 ? @"三类候选：视图 / 数据 / 配置（只读，各自置信度，不参与清扫）" : nil;
    }
    if ([self _isMethodSection:section]) {
        return [NSString stringWithFormat:
            @"全局方法 / 数据控制点（含启动·信息流关键点，权限更高）· %lu 类 · 扫描 %ld 个广告类",
            (unsigned long)self.methodGroups.count, (long)self.scannedClassCount];
    }
    if ([self _isStaticSection:section]) {
        NSInteger added = 0, disabled = 0;
        for (FLEXingGlobalAdGroup *group in self.staticGroups) {
            if (group.hasExistingRule || group.hasPreciseRule || group.hasMethodRule) added++;
            else if (group.hasDisabledRule) disabled++;
        }
        NSMutableString *header = [NSMutableString stringWithFormat:
            @"潜在广告类（当前界面未出现，添加后新实例生效）· %lu 类 · 已加入 %ld",
            (unsigned long)self.staticGroups.count, (long)added];
        if (disabled > 0) [header appendFormat:@" · 已停用 %ld", (long)disabled];
        return header;
    }
    NSInteger total = 0;
    for (FLEXingGlobalAdGroup *group in self.groups) total += group.views.count;
    return [NSString stringWithFormat:
            @"视图控制点 · %lu 类高置信广告 / %ld 个视图（默认全勾选）",
            (unsigned long)self.groups.count, (long)total];
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *reuse = @"FLEXingGlobalAdScoutCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:reuse];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:reuse];
        cell.detailTextLabel.numberOfLines = 8;
        cell.detailTextLabel.font = [UIFont systemFontOfSize:12];
    }
    cell.textLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];

    if ([self _isEvidenceSection:indexPath.section]) {
        NSDictionary *entry = indexPath.row < (NSInteger)self.evidenceRows.count ? self.evidenceRows[(NSUInteger)indexPath.row] : @{};
        cell.textLabel.text = entry[@"title"] ?: @"";
        cell.detailTextLabel.text = entry[@"detail"] ?: @"";
        cell.detailTextLabel.numberOfLines = 0;
        NSString *tone = entry[@"tone"];
        cell.textLabel.textColor = [tone isEqualToString:@"strong"] ? [UIColor systemGreenColor]
            : ([tone isEqualToString:@"warn"] ? [UIColor systemOrangeColor]
            : ([tone isEqualToString:@"muted"] ? [UIColor secondaryLabelColor]
            : ([tone isEqualToString:@"action"] ? [UIColor systemBlueColor] : [UIColor labelColor])));
        cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
        BOOL actionable = [entry[@"kind"] isEqualToString:@"config"] ||
                          [entry[@"kind"] isEqualToString:@"configCandidate"] ||
                          [entry[@"action"] length] > 0;
        cell.accessoryType = actionable ? UITableViewCellAccessoryDisclosureIndicator : UITableViewCellAccessoryNone;
        return cell;
    }

    if ([self _isMethodSection:indexPath.section]) {
        FLEXingGlobalAdMethodGroup *group = self.methodGroups[indexPath.row];
        cell.textLabel.text = group.className;
        cell.textLabel.textColor = group.addedCount > 0
            ? [UIColor secondaryLabelColor] : [UIColor labelColor];
        cell.accessoryType = group.addedCount >= (NSInteger)group.suggestions.count
            && group.suggestions.count > 0
            ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
        // 本页常驻编辑态（多选），accessoryType 在编辑态会被忽略，必须同步 editingAccessoryType。
        cell.editingAccessoryType = cell.accessoryType;
        NSMutableArray<NSString *> *selectors = [NSMutableArray array];
        NSMutableArray<NSString *> *explanations = [NSMutableArray array];
        for (FLEXingAdControlSuggestion *suggestion in group.suggestions) {
            [selectors addObject:[NSString stringWithFormat:@"%@%@",
                                  suggestion.isClassMethod ? @"+" : @"-", suggestion.selector]];
        }
        for (FLEXingAdControlSuggestion *suggestion in group.suggestions) {
            if (explanations.count >= 2) break;
            NSString *why = suggestion.explanation.length > 0 ? suggestion.explanation : @"";
            NSString *method = [NSString stringWithFormat:@"%@%@",
                                suggestion.isClassMethod ? @"+" : @"-", suggestion.selector];
            [explanations addObject:why.length > 0
                ? [NSString stringWithFormat:@"• %@：%@", method, why]
                : [NSString stringWithFormat:@"• %@", method]];
        }
        if (group.suggestions.count > explanations.count) {
            [explanations addObject:[NSString stringWithFormat:@"…另有 %lu 个方法",
                                     (unsigned long)(group.suggestions.count - explanations.count)]];
        }
        NSString *risk = group.suggestions.firstObject.riskText;
        if (risk.length > 0) [explanations addObject:[@"⚠️ " stringByAppendingString:risk]];
        NSString *scope = [FLEXingAdControlHeuristics scopeTextForRole:group.role];
        NSString *added = group.addedCount > 0
            ? [NSString stringWithFormat:@"已添加 %ld/%lu%@ · ",
               (long)group.addedCount, (unsigned long)group.suggestions.count,
               group.disabledAddedCount > 0
                   ? [NSString stringWithFormat:@"（停用 %ld）", (long)group.disabledAddedCount]
                   : @""]
            : @"";
        NSString *header = [NSString stringWithFormat:@"%@%@ · 权威 %ld · %@ · %@",
                            added,
                            [FLEXingAdControlHeuristics roleDisplayName:group.role],
                            (long)group.authority, scope,
                            [selectors componentsJoinedByString:@" / "]];
        cell.detailTextLabel.text = [[@[header] arrayByAddingObjectsFromArray:explanations]
                                     componentsJoinedByString:@"\n"];
        cell.detailTextLabel.textColor = group.role == FLEXingAdControlRoleManager
            ? [UIColor systemRedColor] : [UIColor secondaryLabelColor];
        return cell;
    }

    BOOL isStatic = [self _isStaticSection:indexPath.section];
    FLEXingGlobalAdGroup *group = isStatic
        ? self.staticGroups[indexPath.row] : self.groups[indexPath.row];
    NSString *roleTag = group.isLaunchHost ? @"宿主"
                      : (group.isTrunk ? @"主干" : nil);
    NSString *baseTitle = roleTag
        ? [NSString stringWithFormat:@"【%@】%@ · %@", roleTag,
           FLEXingScoutTypeName(group.adType), group.className]
        : [NSString stringWithFormat:@"%@ · %@",
           FLEXingScoutTypeName(group.adType), group.className];
    BOOL applied = group.hasExistingRule || group.hasPreciseRule || group.hasMethodRule;
    BOOL disabledOnly = group.hasDisabledRule && !applied;
    NSString *ruleTag = group.hasExistingRule ? @"已加入"
        : (group.hasPreciseRule ? @"已加入·仅此位置"
        : (group.hasMethodRule ? @"已加入·方法"
        : (group.hasDisabledRule ? @"已停用" : nil)));
    cell.textLabel.text = ruleTag.length > 0
        ? [NSString stringWithFormat:@"【%@】%@", ruleTag, baseTitle]
        : baseTitle;
    cell.textLabel.textColor = (applied || disabledOnly)
        ? [UIColor secondaryLabelColor] : [UIColor labelColor];
    cell.accessoryType = applied
        ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    // 本页常驻编辑态（多选），accessoryType 在编辑态会被忽略，必须同步 editingAccessoryType。
    cell.editingAccessoryType = cell.accessoryType;

    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    NSString *added = group.hasExistingRule ? @"已加入规则（启用中） · "
        : (group.hasPreciseRule ? @"已加入规则（仅此位置） · "
        : (group.hasMethodRule ? @"已加入规则（方法级 · 启用中） · "
        : (group.hasDisabledRule ? @"已加入规则（已停用） · " : @"")));
    [lines addObject:[NSString stringWithFormat:@"%@%@ · %ld 分 · %@ · %lu 个视图",
                      added, FLEXingScoutTierName(group.tier), (long)group.score,
                      FLEXingScoutActionName(group.action, [self _adSkipFallbackEnabled]),
                      (unsigned long)group.views.count]];
    if (!isStatic && group.screenCoverage > 0) {
        [lines addObject:[NSString stringWithFormat:@"屏幕占比约 %.0f%%",
                          group.screenCoverage * 100]];
    }
    if (group.preciseFromClass.length > 0) {
        [lines addObject:[NSString stringWithFormat:
                          @"◎ 由混合容器 %@ 精确定位到广告子视图，未屏蔽容器本身",
                          group.preciseFromClass]];
    }
    NSInteger shown = 0;
    for (NSString *reason in group.reasons) {
        if (shown >= 3) break;
        [lines addObject:[NSString stringWithFormat:@"• %@", reason]];
        shown++;
    }
    if (group.reasons.count > shown) {
        [lines addObject:[NSString stringWithFormat:@"…另有 %lu 条命中特征",
                          (unsigned long)(group.reasons.count - shown)]];
    }
    for (NSString *reason in group.negativeReasons) {
        [lines addObject:[NSString stringWithFormat:@"⚠️ 负面证据：%@", reason]];
    }
    if (group.conflicted) {
        [lines addObject:@"⚠️ 强证据与负面证据冲突，已钳制为观察档，需人工确认"];
    }
    NSString *source = group.sdkName.length > 0
        ? [NSString stringWithFormat:@"广告 SDK：%@", group.sdkName]
        : (isStatic ? @"运行时类表推断" : @"视图特征命中");
    [lines addObject:source];
    // 14 维组权重评分：按类名缓存，滚动时不会对每个 cell 重复跑整树 DFS。
    if (!self.dimensionScoreCache) self.dimensionScoreCache = [NSMutableDictionary dictionary];
    NSString *dimensionLine = self.dimensionScoreCache[group.className];
    if (!dimensionLine) {
        UIView *probe = group.views.firstObject;
        FLEXingElementScore *multiScore = probe
            ? [[FLEXingElementScorer sharedScorer] scoreView:probe
                                           behaviorSession:self.observationSession]
            : nil;
        dimensionLine = multiScore
            ? [NSString stringWithFormat:@"14 维组权重评分：%.0f / 100%@",
                multiScore.totalScore,
                multiScore.behaviorEvidenceCollected ? @"（含深度扫描行为证据）" : @"（行为证据未采集）"]
            : @"14 维组权重评分：当前界面未出现，无法取样";
        self.dimensionScoreCache[group.className] = dimensionLine;
    }
    [lines addObject:dimensionLine];
    if (group.versionReview) {
        [lines addObject:@"⚠️ 规则创建时的 App 版本与当前不一致，建议重新探索后复核"];
    }
    if (!isStatic && group.isReusableCell) {
        [lines addObject:@"复用 Cell：只坍陷 contentView，不整条隐藏（抗复用污染）"];
        [lines addObject:@"类别：视图广告 · 列表 Cell —— 与正常内容同列表时，优先看下方「数据候选」用 FilterAdItems 从数据层剔除"];
    } else {
        [lines addObject:isStatic ? @"类别：视图广告（类表推断，未在界面出现）" : @"类别：视图广告"];
    }
    if (isStatic) {
        if (applied) {
            [lines addObject:@"当前界面未出现；已加入的规则对新实例生效"];
        } else if (disabledOnly) {
            [lines addObject:@"当前界面未出现；已有规则处于停用状态，可在管理 App 重新启用"];
        } else {
            [lines addObject:@"当前界面未出现，添加后新实例生效（默认不勾选）"];
        }
    }

    cell.detailTextLabel.text = [lines componentsJoinedByString:@"\n"];
    cell.detailTextLabel.numberOfLines = (NSInteger)lines.count;
    cell.detailTextLabel.textColor = (group.conflicted || group.negativeReasons.count > 0)
        ? [UIColor systemOrangeColor] : [UIColor secondaryLabelColor];
    return cell;
}

#pragma mark - 原生多选交互（与 MethodPicker / 管理 App 规则列表一致）

// iOS 13+ 原生多选交互：两指拖动、长按行拖动连续选择；编辑态下按住左侧勾选框
// 单指滑选也是系统自带行为。不挂任何自定义手势，避免抢占 MultipleSelectionInteraction。
- (BOOL)tableView:(UITableView *)tableView
shouldBeginMultipleSelectionInteractionAtIndexPath:(NSIndexPath *)indexPath {
    return !self.scanning && ![self _isEvidenceSection:indexPath.section] &&
           [self _isSelectableIndexPath:indexPath];
}

- (NSIndexPath *)tableView:(UITableView *)tableView
willSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    // 已加入 / 已停用的静态候选只作状态展示：不能勾选，免得重复清扫或绕过停用状态。
    if (![self _isSelectableIndexPath:indexPath]) return nil;
    return indexPath;
}

- (void)tableView:(UITableView *)tableView
didBeginMultipleSelectionInteractionAtIndexPath:(NSIndexPath *)indexPath {
    // 本页常驻编辑多选态，无需切换模式，只同步一次按钮文案。
    [self _updateCleanButton];
}

- (void)tableViewDidEndMultipleSelectionInteraction:(UITableView *)tableView {
    [self _updateCleanButton];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if ([self _isEvidenceSection:indexPath.section]) {
        [tableView deselectRowAtIndexPath:indexPath animated:YES];
        [self _handleEvidenceRowAtIndex:indexPath.row];
        [self _updateCleanButton];
        return;
    }
    [self _updateCleanButton];
}

#pragma mark - 三类候选（视图 / 数据 / 配置）

static BOOL FLEXingScoutFieldsTruthyAd(NSArray *fields) {
    for (NSDictionary *field in [fields isKindOfClass:NSArray.class] ? fields : @[]) {
        if (![field isKindOfClass:NSDictionary.class]) continue;
        NSString *name = [field[@"name"] isKindOfClass:NSString.class] ? [field[@"name"] lowercaseString] : @"";
        BOOL strongName = NO;
        for (NSString *word in @[@"isad", @"advert", @"sponsor", @"promot", @"commercial"]) {
            if ([name containsString:word]) { strongName = YES; break; }
        }
        if (!strongName) continue;
        id value = field[@"value"];
        if ([value isKindOfClass:NSNumber.class] && [value doubleValue] != 0) return YES;
        if ([value isKindOfClass:NSString.class]) {
            NSString *lower = [(NSString *)value lowercaseString];
            if (lower.length > 0 && ![lower isEqualToString:@"0"] && ![lower isEqualToString:@"false"] &&
                ![lower isEqualToString:@"no"]) return YES;
        }
    }
    return NO;
}

/// 当前可见列表里，绑定了「像广告」模型的 Cell（只读：可见 Cell + strong 属性绑定）。
- (NSArray<NSDictionary *> *)_visibleListDataCandidates {
    NSMutableArray<UIView *> *lists = [NSMutableArray array];
    NSMutableArray<UIView *> *queue = [NSMutableArray array];
    for (UIWindow *window in UIApplication.sharedApplication.windows) {
        if (window.hidden || window.alpha <= 0.01) continue;
        if ([NSStringFromClass(window.class) hasPrefix:@"FLEX"]) continue;
        [queue addObject:window];
    }
    NSUInteger head = 0;
    while (head < queue.count && head < 5000 && lists.count < 8) {
        UIView *view = queue[head++];
        NSString *name = NSStringFromClass(view.class) ?: @"";
        if ([name hasPrefix:@"FLEX"] || [name hasPrefix:@"FlexPatch"] || view.hidden) continue;
        if ([view isKindOfClass:UITableView.class] || [view isKindOfClass:UICollectionView.class]) [lists addObject:view];
        if (queue.count < 8000) [queue addObjectsFromArray:view.subviews ?: @[]];
    }
    NSMutableDictionary<NSString *, NSMutableDictionary *> *byModel = [NSMutableDictionary dictionary];
    NSUInteger scanned = 0;
    for (UIView *list in lists) {
        NSArray *cells = [list isKindOfClass:UITableView.class] ? ((UITableView *)list).visibleCells
                                                                : ((UICollectionView *)list).visibleCells;
        id dataSource = [list isKindOfClass:UITableView.class] ? ((UITableView *)list).dataSource : ((UICollectionView *)list).dataSource;
        NSString *dataSourceClass = dataSource ? (NSStringFromClass([dataSource class]) ?: @"") : @"";
        NSUInteger total = cells.count;
        for (UIView *cell in cells) {
            if (scanned++ >= 120) break;
            NSArray *bindings = FLEXingDataFlowModelBindingsForCell(cell) ?: @[];
            for (NSDictionary *binding in bindings) {
                BOOL truthy = FLEXingScoutFieldsTruthyAd(binding[@"fields"]);
                BOOL adClass = [binding[@"classLooksLikeAd"] boolValue];
                if (!truthy && !adClass) continue;
                NSString *modelClass = binding[@"runtimeClass"] ?: @"";
                NSString *key = [NSString stringWithFormat:@"%@|%@", dataSourceClass, modelClass];
                NSMutableDictionary *row = byModel[key];
                if (!row) {
                    row = [@{@"modelClass": modelClass, @"dataSourceClass": dataSourceClass,
                             @"listClass": NSStringFromClass(list.class) ?: @"", @"cellClasses": [NSMutableOrderedSet orderedSet],
                             @"count": @0, @"visibleInList": @(total), @"truthy": @NO, @"adClass": @(adClass),
                             @"matched": @NO, @"fields": binding[@"fields"] ?: @[], @"property": binding[@"property"] ?: @""} mutableCopy];
                    byModel[key] = row;
                }
                [(NSMutableOrderedSet *)row[@"cellClasses"] addObject:NSStringFromClass(cell.class) ?: @""];
                row[@"count"] = @([row[@"count"] unsignedIntegerValue] + 1);
                if (truthy) row[@"truthy"] = @YES;
                if ([binding[@"evidence"] isEqualToString:@"dataflow_pointer_match"]) row[@"matched"] = @YES;
                break;
            }
        }
    }
    NSMutableArray *result = [NSMutableArray array];
    for (NSString *key in byModel) {
        NSMutableDictionary *row = byModel[key];
        row[@"cellClasses"] = [(NSMutableOrderedSet *)row[@"cellClasses"] array];
        [result addObject:[row copy]];
    }
    return result;
}

- (void)_rebuildEvidenceRows {
    NSMutableArray<NSDictionary *> *rows = [NSMutableArray array];
    NSString *bundleID = self.bundleID ?: @"";

    // ── 视图类 ──
    NSInteger viewRecommend = 0, viewSuspect = 0, listCellGroups = 0;
    for (FLEXingGlobalAdGroup *group in self.groups) {
        if (group.tier == FLEXingScoutTierRecommend) viewRecommend++;
        else if (group.tier == FLEXingScoutTierSuspect) viewSuspect++;
        if (group.isReusableCell) listCellGroups++;
    }
    NSString *viewConfidence = viewRecommend > 0 ? @"高" : (viewSuspect > 0 || self.groups.count > 0 ? @"中" : @"无");

    // ── 数据类：数据出口事件 / 快照 + 列表观察 + 可见 Cell 绑定 ──
    NSDictionary *diagnostics = FLEXingDataFlowDiagnosticsForBundle(bundleID) ?: @{};
    NSMutableArray<NSDictionary *> *dataRows = [NSMutableArray array];
    NSInteger dataHigh = 0, dataMedium = 0;
    NSMutableSet<NSString *> *outletKeys = [NSMutableSet set];
    NSArray *events = [diagnostics[@"events"] isKindOfClass:NSArray.class] ? diagnostics[@"events"] : @[];
    for (NSDictionary *event in events.reverseObjectEnumerator) {
        NSArray *adLike = [event[@"adLikeObjects"] isKindOfClass:NSArray.class] ? event[@"adLikeObjects"] : @[];
        if (adLike.count == 0) continue;
        NSString *key = [NSString stringWithFormat:@"%@|%@", event[@"hostClass"] ?: @"", event[@"selector"] ?: @""];
        if ([outletKeys containsObject:key] || dataRows.count >= 12) continue;
        [outletKeys addObject:key];
        dataHigh++;
        NSDictionary *first = adLike.firstObject;
        [dataRows addObject:@{@"kind": @"data", @"tone": @"strong",
            @"title": [NSString stringWithFormat:@"数据入口 · 高 · -[%@ %@]", event[@"hostClass"] ?: @"?", event[@"selector"] ?: @""],
            @"detail": [NSString stringWithFormat:@"观察到广告对象 %@ 进入该出口（第 %@ 位，数组 %@ → %@ 条，%lu 个疑似广告）。可直接在此出口建 FilterAdItems(13)。",
                        first[@"className"] ?: @"", first[@"index"] ?: @0, event[@"beforeCount"] ?: @0,
                        event[@"afterCount"] ?: @0, (unsigned long)adLike.count]}];
    }
    NSArray *snapshots = [diagnostics[@"arraySnapshots"] isKindOfClass:NSArray.class] ? diagnostics[@"arraySnapshots"] : @[];
    for (NSDictionary *snapshot in snapshots) {
        if ([snapshot[@"firstAdIndex"] integerValue] < 0 || dataRows.count >= 12) continue;
        NSString *key = [NSString stringWithFormat:@"%@|%@", snapshot[@"hostClass"] ?: @"", snapshot[@"selector"] ?: @""];
        if ([outletKeys containsObject:key]) continue;
        [outletKeys addObject:key];
        dataHigh++;
        [dataRows addObject:@{@"kind": @"data", @"tone": @"strong",
            @"title": [NSString stringWithFormat:@"数据出口 · 高 · -[%@ %@]", snapshot[@"hostClass"] ?: @"?", snapshot[@"selector"] ?: @""],
            @"detail": [NSString stringWithFormat:@"最近一次返回 %@ 条，第 %@ 位起出现广告类；已被调用 %@ 次。",
                        snapshot[@"lastCount"] ?: @0, snapshot[@"firstAdIndex"] ?: @0, snapshot[@"calls"] ?: @0]}];
    }
    NSDictionary *observation = [diagnostics[@"listObservation"] isKindOfClass:NSDictionary.class] ? diagnostics[@"listObservation"] : @{};
    for (NSDictionary *list in [observation[@"lists"] isKindOfClass:NSArray.class] ? observation[@"lists"] : @[]) {
        NSArray *adRows = [list[@"adLikeRows"] isKindOfClass:NSArray.class] ? list[@"adLikeRows"] : @[];
        if (adRows.count == 0 || dataRows.count >= 12) continue;
        dataMedium++;
        NSDictionary *first = adRows.firstObject;
        NSUInteger normalNeighbors = 0;
        for (NSDictionary *adRow in adRows) {
            for (NSDictionary *neighbor in [adRow[@"neighbors"] isKindOfClass:NSArray.class] ? adRow[@"neighbors"] : @[]) {
                if (![neighbor[@"looksLikeAd"] boolValue]) normalNeighbors++;
            }
        }
        [dataRows addObject:@{@"kind": @"data", @"tone": @"normal",
            @"title": [NSString stringWithFormat:@"列表观察 · 中 · %@（数据源 %@）", list[@"listClass"] ?: @"?", list[@"dataSourceClass"] ?: @"?"],
            @"detail": [NSString stringWithFormat:@"观察到 %lu 个疑似广告行，例如第 %@ 组第 %@ 行 %@%@；相邻正常行 %lu 个必须保留。数据源是展示侧，上游入口仍需数据流确认。",
                        (unsigned long)adRows.count, first[@"section"] ?: @0, first[@"row"] ?: @0, first[@"cellClass"] ?: @"",
                        [first[@"modelClass"] length] > 0 ? [NSString stringWithFormat:@"（模型 %@）", first[@"modelClass"]] : @"",
                        (unsigned long)normalNeighbors]}];
    }
    for (NSDictionary *candidate in [self _visibleListDataCandidates]) {
        if (dataRows.count >= 12) break;
        BOOL matched = [candidate[@"matched"] boolValue];
        BOOL truthy = [candidate[@"truthy"] boolValue];
        BOOL adClass = [candidate[@"adClass"] boolValue];
        NSString *level = matched ? @"高" : ((truthy && adClass) ? @"高" : @"中");
        if ([level isEqualToString:@"高"]) dataHigh++; else dataMedium++;
        NSMutableArray<NSString *> *fieldParts = [NSMutableArray array];
        for (NSDictionary *field in [candidate[@"fields"] isKindOfClass:NSArray.class] ? candidate[@"fields"] : @[]) {
            if (fieldParts.count >= 4) break;
            [fieldParts addObject:[NSString stringWithFormat:@"%@=%@", field[@"name"] ?: @"?", field[@"value"] ?: @""]];
        }
        NSArray *cellClasses = candidate[@"cellClasses"] ?: @[];
        [dataRows addObject:@{@"kind": @"data", @"tone": [level isEqualToString:@"高"] ? @"strong" : @"normal",
            @"title": [NSString stringWithFormat:@"广告数据模型 · %@ · %@", level, candidate[@"modelClass"] ?: @""],
            @"detail": [NSString stringWithFormat:@"可见 %@ 个 Cell（%@）通过 .%@ 绑定该模型%@；列表 %@，数据源 %@。%@",
                        candidate[@"count"] ?: @0, [cellClasses componentsJoinedByString:@" / "], candidate[@"property"] ?: @"",
                        fieldParts.count > 0 ? [NSString stringWithFormat:@"（%@）", [fieldParts componentsJoinedByString:@", "]] : @"",
                        candidate[@"listClass"] ?: @"", candidate[@"dataSourceClass"] ?: @"",
                        matched ? @"同一对象也出现在数据出口里（最强证据）。"
                                : @"尚未在数据出口里见过它：可在 AI 分析页启动「列表运行时观察」，或对数据源返回数组的方法建 FilterAdItems 草稿后刷新。"]}];
    }
    NSString *dataConfidence = dataHigh > 0 ? @"高" : (dataMedium > 0 ? @"中" : @"无");

    // ── 配置类：广告配置改写逐路径审计 + JSON 观察候选 ──
    NSDictionary *config = FLEXingAdConfigRewriteDiagnosticsForBundle(bundleID) ?: @{};
    NSUInteger configKeys = [config[@"configKeyCount"] unsignedIntegerValue];
    NSArray *paths = [config[@"paths"] isKindOfClass:NSArray.class] ? config[@"paths"] : @[];
    // 复用上面已经取到的 diagnostics，避免同一分区重建时重复生成整份数据流快照。
    NSArray *flowCandidates = [diagnostics[@"configCandidates"] isKindOfClass:NSArray.class] ? diagnostics[@"configCandidates"] : @[];
    NSArray<NSDictionary *> *confirmedCandidates = FLEXingAdConfigConfirmedCandidatesForBundle(bundleID) ?: @[];
    NSString *configConfidence = paths.count > 0 ? @"中"
        : ((configKeys > 0 || confirmedCandidates.count > 0 || flowCandidates.count > 0) ? @"低" : @"无");

    [rows addObject:@{@"kind": @"summary", @"tone": @"normal",
        @"title": [NSString stringWithFormat:@"视图 %lu（%@）· 数据 %lu（%@）· 配置 %lu（%@）",
                   (unsigned long)self.groups.count, viewConfidence, (unsigned long)dataRows.count, dataConfidence,
                   (unsigned long)paths.count, configConfidence],
        @"detail": [NSString stringWithFormat:@"三类分别计算置信度，14 维评分只用于视图类。%@"
                    @"证据可靠度：广告数据进入数组 > 模型与 Cell 绑定 > 广告标记字段 > SDK > 外部情报 > 类名 / 视觉。",
                    listCellGroups > 0 ? [NSString stringWithFormat:@"视图类里有 %ld 组是列表 Cell，与正常内容同列表时请优先用数据类候选。", (long)listCellGroups] : @""]}];

    if (dataRows.count == 0) {
        [rows addObject:@{@"kind": @"data", @"tone": @"muted", @"title": @"数据候选：暂无",
            @"detail": @"数据出口只在已接管的方法上记录；当前可见 Cell 也没有绑定像广告的模型。可点下方「列表运行时观察」，滑动列表后再「刷新」。"}];
    } else {
        [rows addObjectsFromArray:dataRows];
    }

    if (paths.count == 0) {
        [rows addObject:@{@"kind": @"summary", @"tone": @"muted",
            @"title": configKeys > 0 ? [NSString stringWithFormat:@"配置改写：已导入 %lu 个配置键，尚未命中", (unsigned long)configKeys]
                                     : @"配置改写：当前情报没有配置键",
            @"detail": configKeys > 0 ? (([config[@"enabled"] boolValue]) ? @"改写已开启，但 App 还没解析到含这些键的 JSON（可能需要重新拉取配置或重启 App）。"
                                                                        : @"广告配置改写当前关闭（点页头打开「外部情报」可开启）。")
                                      : @"服务端配置驱动的广告需要先导入含 adConfigKeys 的外部情报。"}];
    } else {
        NSUInteger shown = 0;
        for (NSDictionary *path in paths) {
            if (shown++ >= 12) break;
            BOOL disabled = [path[@"disabled"] boolValue];
            [rows addObject:@{@"kind": @"config", @"tone": disabled ? @"muted" : @"warn",
                @"path": path[@"path"] ?: @"", @"disabled": @(disabled),
                @"title": [NSString stringWithFormat:@"配置改写%@ · %@", disabled ? @"（已停用）" : @"", path[@"path"] ?: @""],
                @"detail": [NSString stringWithFormat:@"%@ → %@ · 命中 %@ 次 · 匹配方式 %@。点此%@该路径的改写，用于 A/B 验证它是否真的控制广告。",
                            path[@"originalValue"] ?: @"", path[@"replacementValue"] ?: @"", path[@"hits"] ?: @0,
                            [path[@"matchedBy"] isEqualToString:@"path"] ? @"情报路径"
                                : ([path[@"matchedBy"] isEqualToString:@"candidate"] ? @"候选路径" : @"字段名全局匹配"),
                            disabled ? @"恢复" : @"停用"]}];
        }
        NSArray *shared = [config[@"sameKeyMultiplePaths"] isKindOfClass:NSArray.class] ? config[@"sameKeyMultiplePaths"] : @[];
        if (shared.count > 0) {
            NSDictionary *first = shared.firstObject;
            [rows addObject:@{@"kind": @"summary", @"tone": @"warn",
                @"title": [NSString stringWithFormat:@"⚠️ %lu 个配置字段出现在多个路径", (unsigned long)shared.count],
                @"detail": [NSString stringWithFormat:@"例如 %@ 出现在 %@。同名字段不一定同义，请逐条停用验证，不要一刀切。",
                            first[@"key"] ?: @"", [first[@"paths"] componentsJoinedByString:@"、"] ?: @""]}];
        }
    }

    // ── 配置候选（dataFlow 观察 → 用户确认 → 按路径改写）──
    NSMutableSet<NSString *> *confirmedPaths = [NSMutableSet set];
    for (NSDictionary *confirmed in confirmedCandidates) {
        if ([confirmed[@"path"] isKindOfClass:NSString.class]) [confirmedPaths addObject:confirmed[@"path"]];
        // 兼容按声明路径（不带 []）确认过的记录：比较时两种写法都认。
        if ([confirmed[@"declaredPath"] isKindOfClass:NSString.class]) [confirmedPaths addObject:confirmed[@"declaredPath"]];
    }
    NSUInteger shownCandidates = 0;
    NSMutableSet<NSString *> *observedCandidatePaths = [NSMutableSet set];
    for (NSDictionary *candidate in flowCandidates) {
        NSString *candidatePath = [candidate[@"path"] isKindOfClass:NSString.class] ? candidate[@"path"] : @"";
        if (candidatePath.length == 0) continue;
        // 先记录「本轮观察到了该路径」，再受显示条数限制：否则超出显示上限的已确认候选
        // 会被误判成「当前未观察到」而重复出现。
        [observedCandidatePaths addObject:candidatePath];
        if (shownCandidates >= 6) continue;
        BOOL confirmed = [confirmedPaths containsObject:candidatePath] ||
            [confirmedPaths containsObject:[candidatePath stringByReplacingOccurrencesOfString:@"[]" withString:@""]];
        [rows addObject:@{@"kind": @"configCandidate", @"tone": confirmed ? @"normal" : @"warn",
            @"path": candidatePath, @"confirmed": @(confirmed),
            @"expectedType": candidate[@"expectedType"] ?: @"",
            @"replacement": candidate[@"replacement"] ?: @0,
            @"title": [NSString stringWithFormat:@"配置候选%@ · %@", confirmed ? @"（已确认）" : @"（待确认）", candidatePath],
            @"detail": [NSString stringWithFormat:@"当前值 %@ · 证据 %@ · 命中 %@ 次。%@",
                        candidate[@"currentValue"] ?: @"?", candidate[@"why"] ?: @"", candidate[@"hits"] ?: @0,
                        confirmed ? @"点此取消确认（撤回该路径改写）。"
                                  : @"点此确认后，下一次 JSON 解析起按该路径置 0，其它字段不动。"]}];
        shownCandidates++;
    }
    // 已确认但本轮没有再观察到的路径也要能取消，否则重启 App / 配置变更后无处撤回。
    for (NSDictionary *confirmed in confirmedCandidates) {
        NSString *confirmedPath = [confirmed[@"path"] isKindOfClass:NSString.class] ? confirmed[@"path"] : @"";
        if (confirmedPath.length == 0 || [observedCandidatePaths containsObject:confirmedPath]) continue;
        [rows addObject:@{@"kind": @"configCandidate", @"tone": @"normal",
            @"path": confirmedPath, @"confirmed": @YES,
            @"expectedType": confirmed[@"expectedType"] ?: @"",
            @"replacement": confirmed[@"replacement"] ?: @0,
            @"title": [NSString stringWithFormat:@"配置候选（已确认·当前未观察到）· %@", confirmedPath],
            @"detail": @"该路径已确认按 0 改写，但本轮 JSON 观察没有再看到它（可能尚未重新拉取配置，或字段类型已变）。点此取消确认。"}];
    }
    if (shownCandidates == 0 && confirmedCandidates.count == 0) {
        [rows addObject:@{@"kind": @"summary", @"tone": @"muted",
            @"title": @"配置候选：暂无（来自 JSON 解析观察）",
            @"detail": @"App 解析含「广告语义开关字段」的配置 JSON 时会出现候选路径，列出当前值与证据；确认前不会改动任何数据。"}];
    } else if (flowCandidates.count > shownCandidates) {
        [rows addObject:@{@"kind": @"summary", @"tone": @"muted",
            @"title": [NSString stringWithFormat:@"配置候选：另有 %lu 条未显示", (unsigned long)(flowCandidates.count - shownCandidates)],
            @"detail": @"候选有硬上限（最多 24 条），按命中次数排序；完整列表见 AI 分析包的 dataFlow.configCandidates。"}];
    }

    NSString *observeDetail = FLEXingDataFlowListObservationActive()
        ? [NSString stringWithFormat:@"观察进行中，剩余约 %.0f 秒；关闭本页滑动列表后再回来「刷新」。", FLEXingDataFlowListObservationRemaining()]
        : @"对当前 App 可见列表的数据源 / 代理做 30 秒只读观察，到期自动摘除钩子。";
    [rows addObject:@{@"kind": @"action", @"action": @"observe", @"tone": @"action",
                      @"title": @"启动列表运行时观察（30 秒）", @"detail": observeDetail}];
    [rows addObject:@{@"kind": @"action", @"action": @"refresh", @"tone": @"action",
                      @"title": @"刷新数据 / 配置候选", @"detail": @"不重新扫描视图，只重新读取数据出口、列表观察与配置改写审计。"}];
    self.evidenceRows = rows;
}

- (void)_handleEvidenceRowAtIndex:(NSInteger)index {
    if (index < 0 || index >= (NSInteger)self.evidenceRows.count) return;
    NSDictionary *entry = self.evidenceRows[(NSUInteger)index];
    NSString *action = entry[@"action"];
    NSInteger section = [self _evidenceSectionIndex];
    if ([action isEqualToString:@"refresh"]) {
        [self _rebuildEvidenceRows];
        [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:(NSUInteger)section] withRowAnimation:UITableViewRowAnimationNone];
        return;
    }
    if ([action isEqualToString:@"observe"]) {
        NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
        for (UIWindow *window in UIApplication.sharedApplication.windows) {
            if (window.hidden || window.alpha <= 0.01) continue;
            if ([NSStringFromClass(window.class) hasPrefix:@"FLEX"]) continue;
            [windows addObject:window];
        }
        NSDictionary *result = FLEXingDataFlowStartListObservation(windows, 30.0);
        NSString *error = result[@"error"];
        FLEXingShowNotice(@"列表运行时观察", error.length > 0 ? error
            : [NSString stringWithFormat:@"已对 %@ 个列表启动 %.0f 秒只读观察（%@ 个钩子）。关闭本页滑动列表，再回来点「刷新数据 / 配置候选」。",
               result[@"listCount"] ?: @0, [result[@"durationSeconds"] doubleValue], result[@"activeHooks"] ?: @0]);
        [self _rebuildEvidenceRows];
        [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:(NSUInteger)section] withRowAnimation:UITableViewRowAnimationNone];
        return;
    }
    if ([entry[@"kind"] isEqualToString:@"config"]) {
        NSString *path = entry[@"path"];
        if (path.length == 0) return;
        BOOL disabled = [entry[@"disabled"] boolValue];
        FLEXingAdConfigRewriteSetPathDisabled(self.bundleID, path, !disabled);
        FLEXingShowNotice(disabled ? @"已恢复该路径改写" : @"已停用该路径改写",
            [NSString stringWithFormat:@"%@\n下一次 JSON 解析生效（已解析的数据不会回滚，必要时重启 App）。对比广告是否%@，即可判断这条路径是否真的控制广告。",
             path, disabled ? @"再次消失" : @"重新出现"]);
        [self _rebuildEvidenceRows];
        [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:(NSUInteger)section] withRowAnimation:UITableViewRowAnimationNone];
        return;
    }
    if ([entry[@"kind"] isEqualToString:@"configCandidate"]) {
        NSString *path = entry[@"path"];
        if (path.length == 0) return;
        BOOL confirmed = [entry[@"confirmed"] boolValue];
        if (confirmed) {
            FLEXingAdConfigRemoveCandidateForBundle(self.bundleID, path);
            FLEXingShowNotice(@"已取消配置候选", [NSString stringWithFormat:@"%@\n取消后该路径不再改写；已解析的数据不回滚，重启 App 或重新拉取配置后完全还原。", path]);
        } else {
            // 类型与替换值在生成行时就已记录，不再二次生成整份数据流快照（避免点击卡顿）。
            NSString *expectedType = [entry[@"expectedType"] isKindOfClass:NSString.class] ? entry[@"expectedType"] : nil;
            if (expectedType.length == 0) expectedType = nil;
            BOOL ok = FLEXingAdConfigConfirmCandidateForBundle(self.bundleID, path, expectedType, entry[@"replacement"]);
            if (!ok) {
                FLEXingShowNotice(@"确认失败",
                    @"路径为空或已确认数量达到上限（32 条），未写入。");
            } else if (!FLEXingAdConfigRewriteEnabledForBundle(self.bundleID)) {
                // 用户显式关闭过改写总开关时，确认候选不会生效，必须明确提示，避免误以为已修复。
                FLEXingShowNotice(@"已确认配置候选，但改写总开关是关闭的",
                    [NSString stringWithFormat:@"%@\n「外部情报」里的「广告配置改写」当前被显式关闭；先在菜单里开启，下一次 JSON 解析才会按该路径置 0。", path]);
            } else {
                FLEXingShowNotice(@"已确认配置候选",
                    [NSString stringWithFormat:@"%@\n下一次 JSON 解析生效（已解析的数据不会回滚，必要时重启 App）。确认只按该路径置 0，不改其它字段；上方「配置改写」列表可逐条停用做 A/B 验证。", path]);
            }
        }
        [self _rebuildEvidenceRows];
        [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:(NSUInteger)section] withRowAnimation:UITableViewRowAnimationNone];
        return;
    }
    FLEXingShowNotice(entry[@"title"] ?: @"", entry[@"detail"] ?: @"");
}

- (void)tableView:(UITableView *)tableView didDeselectRowAtIndexPath:(NSIndexPath *)indexPath {
    [self _updateCleanButton];
}

#pragma mark - Actions

- (void)_closeTapped {
    // 直接停止扫描状态机，避免页面已关闭后还有排队的 dispatch_after 回来刷新 tableView。
    self.pageDismissed = YES;
    self.scanning = NO;
    self.scanCancelled = YES;
    [self.observationSession stop];
    [self dismissViewControllerAnimated:YES completion:nil];
}

#pragma mark - 深度扫描观察窗（D7 / D8 / D9）

/// 用户手动触发的 45 秒有界观察窗。不做全局 swizzle、不挂 NSTimer，
/// 采样链随 stop / 超时立即断开；完成后自动重扫一次，把行为证据带进评分。
- (void)_deepScanTapped {
    if (self.observationSession.active) {
        [self.observationSession stop];
        self.deepScanItem.title = @"深度扫描";
        return;
    }
    if (self.scanning) {
        [self _showAlertWithTitle:@"请稍候"
                          message:@"基础扫描结束后再开启深度观察窗，避免两个采样链叠加拖慢主线程。"
                           onClose:NO];
        return;
    }

    FLEXingNavigationObservationSession *session =
        [[FLEXingNavigationObservationSession alloc] initWithDuration:45.0];
    self.observationSession = session;
    self.observationSummary = nil;
    self.deepScanItem.title = @"停止观察";

    __weak typeof(self) weakSelf = self;
    [session startWithSampleInterval:0.5
        tick:^(FLEXingNavigationObservationSession *running) {
            __strong typeof(weakSelf) self = weakSelf;
            if (!self || self.pageDismissed) { [running stop]; return; }
            [self _setHeaderText:[NSString stringWithFormat:
                @"深度观察中 · 第 %ld 轮 · 覆盖 %ld 页 · 45 秒后自动结束",
                (long)running.sampleCount, (long)[running observedHostPageCount]]];
        }
        completion:^(FLEXingNavigationObservationSession *finished) {
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            self.deepScanItem.title = @"深度扫描";
            self.observationSummary = [finished summaryText];
            if (self.pageDismissed) return;
            [self _setHeaderText:@"观察完成 · 正在重新扫描…"];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (self.pageDismissed) return;
                [self _startScan];
            });
        }];
}

/// D7/D8/D9 + D13：在 FLEXingScoutEvaluateProfile 之后叠加动态证据。
/// 只改分数 / 分档 / 理由，不改动作决策与既有准入闸门；硬闸门在最后重新钳制。
- (void)_applyDynamicEvidenceToProfile:(FLEXingScoutProfile *)p {
    if (!p) return;
    NSMutableArray<NSString *> *extra = [NSMutableArray array];
    NSInteger delta = 0;

    // D13 采纳率：样本 ≥2 才生效，单次操作不放大；±8 分封顶。
    FLEXingRuleStore *store = [FLEXingRuleStore sharedStore];
    FLEXingElementScorer *scorer = [FLEXingElementScorer sharedScorer];
    if (p.view) {
        NSString *dedupKey = [scorer deduplicationKeyForView:p.view bundleID:self.bundleID ?: @""];
        FLEXingRuleOutcomeSummary *outcome =
            [store outcomeSummaryForDeduplicationKey:dedupKey bundleID:self.bundleID ?: @""];
        if (!outcome || !outcome.hasEnoughSamples) {
            NSString *classKey = [NSString stringWithFormat:@"%@|L2:%@",
                                  self.bundleID ?: @"", p.className ?: @""];
            FLEXingRuleOutcomeSummary *classOutcome =
                [store outcomeSummaryForDeduplicationKey:classKey bundleID:self.bundleID ?: @""];
            if (classOutcome && classOutcome.hasEnoughSamples) outcome = classOutcome;
        }
        if (outcome && outcome.hasEnoughSamples) {
            delta += (NSInteger)((outcome.acceptanceRate - 0.5) * 16.0);
            [extra addObject:[NSString stringWithFormat:@"D13 %@", outcome.summaryText]];
        }
    }

    // D7/D8/D9：观察窗未覆盖 ≥2 个宿主页面时整组记「未采集」，不做任何加减分。
    FLEXingNavigationObservationSession *session = self.observationSession;
    if (session && session.completed && [session observedHostPageCount] >= 2 && p.view) {
        NSString *fingerprint = FLEXingAdFingerprintForView(p.view, p.view.window);
        NSInteger hosts = [session hostPageCountForFingerprint:fingerprint];
        BOOL reappear = [session didDisappearAndReappearForFingerprint:fingerprint];
        BOOL timing = [session didCountdownDecreaseForFingerprint:fingerprint] ||
                      [session didAutoDisappearForFingerprint:fingerprint];
        BOOL independentPages = [session hasIndependentHostPagesForFingerprint:fingerprint];
        if (independentPages) {
            delta += 6;
            [extra addObject:[NSString stringWithFormat:
                @"D9 跨页面复现：该指纹出现于 %ld 个不同宿主页面", (long)hosts]];
        }
        if (reappear) {
            delta += 5;
            [extra addObject:@"D7 页面切换后重新加载（广告位重载模式）"];
        }
        if (timing) {
            delta += 4;
            [extra addObject:@"D8 倒计时递减 / 短时自动消失"];
        }
        // 【优化点】hosts==0 是“没有观察到该指纹”，不是“只在一个页面出现”。
        // 只有实际观察到且仅出现在一个宿主页面，才允许作为弱负面证据。
        if (hosts == 1 && [session observedHostPageCount] >= 3) {
            delta -= 6;
            [extra addObject:@"D7 已观察到该指纹，但只在一个页面稳定出现（弱业务常驻证据）"];
        }
        // 【优化点】仅在真实行为事件/跨页面复现存在时计入行为证据数量。
        if (independentPages || reappear || timing) self.countBehaviorEvidence++;
    }

    if (extra.count == 0) return;
    NSInteger score = p.score + delta;
    // D14 硬闸门重新钳制：任何动态补分都不许绕过保护名单与业务正向词。
    if (p.protectedView) score = MIN(score, 15);
    if (p.businessPositive && p.sdkName.length == 0 && !p.sdkIntegrated) score = MIN(score, 40);
    p.score = MAX(0, MIN(100, score));
    p.tier = p.score >= 80 ? FLEXingScoutTierRecommend
           : p.score >= 60 ? FLEXingScoutTierSuspect : FLEXingScoutTierObserve;
    p.reasons = [p.reasons arrayByAddingObjectsFromArray:extra];
}

- (void)_reportTapped {
    if (self.scanning) {
        self.scanCancelled = YES;
        return;
    }
    // 撤销 / 清空移交给独立管理 App（可快速开启、关闭、删除规则），这里只展示汇总。
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:@"本次探索清单"
                         message:[self _scanSummaryText]
                  preferredStyle:UIAlertControllerStyleAlert];
    [sheet addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)_toggleSelectAll {
    self.allSelected = !self.allSelected;
    [self.tableView beginUpdates];
    for (NSIndexPath *indexPath in [self _allIndexPaths]) {
        if (self.allSelected) {
            [self.tableView selectRowAtIndexPath:indexPath
                                        animated:NO
                                  scrollPosition:UITableViewScrollPositionNone];
        } else {
            [self.tableView deselectRowAtIndexPath:indexPath animated:NO];
        }
    }
    [self.tableView endUpdates];
    self.selectAllItem.title = self.allSelected ? @"取消全选" : @"全选清单";
    [self _updateCleanButton];
}

- (void)_updateCleanButton {
    NSUInteger count = self.tableView.indexPathsForSelectedRows.count;
    self.cleanItem.enabled = (count > 0 && !self.scanning);
    self.cleanItem.title = count > 0
        ? [NSString stringWithFormat:@"清扫选中（%lu）", (unsigned long)count]
        : @"清扫选中";
    NSArray<NSIndexPath *> *selectablePaths = [self _allIndexPaths];
    NSUInteger selectable = selectablePaths.count;
    NSSet<NSIndexPath *> *selectedSet = [NSSet setWithArray:self.tableView.indexPathsForSelectedRows ?: @[]];
    NSUInteger selectedSelectable = 0;
    for (NSIndexPath *path in selectablePaths) if ([selectedSet containsObject:path]) selectedSelectable++;
    BOOL allSelected = (selectable > 0 && selectedSelectable == selectable);
    self.allSelected = allSelected;
    self.selectAllItem.title = allSelected ? @"取消全选" : @"全选清单";
    // 底部「全选潜在类」的标题跟着本区勾选数走；顶部「全选清单」仍不含静态类。
    [self _updateStaticSelectAllItem];
}

- (void)_cleanSelected {
    NSArray<NSIndexPath *> *selected = self.tableView.indexPathsForSelectedRows;
    if (selected.count == 0) {
        [self _showAlertWithTitle:@"未选择"
                          message:@"请先勾选要清扫的广告类或控制点。"
                          onClose:NO];
        return;
    }

    NSMutableArray<FLEXingGlobalAdGroup *> *viewGroups = [NSMutableArray array];
    NSMutableArray<FLEXingGlobalAdMethodGroup *> *methodGroups = [NSMutableArray array];
    NSInteger viewCount = 0, methodCount = 0;
    NSInteger persistentCount = 0, collapseCount = 0, skipCount = 0;
    NSInteger temporaryCount = 0, dataLayerCount = 0, preciseCount = 0;
    for (NSIndexPath *indexPath in selected) {
        if ([self _isEvidenceSection:indexPath.section]) continue;   // 证据分区只读，不参与清扫
        if ([self _isMethodSection:indexPath.section]) {
            FLEXingGlobalAdMethodGroup *group = self.methodGroups[indexPath.row];
            [methodGroups addObject:group];
            methodCount += group.suggestions.count;
        } else {
            BOOL isStatic = [self _isStaticSection:indexPath.section];
            FLEXingGlobalAdGroup *group = isStatic
                ? self.staticGroups[indexPath.row] : self.groups[indexPath.row];
            if (isStatic && ![self _isStaticGroupSelectable:group]) continue;
            [viewGroups addObject:group];
            viewCount += group.views.count;
            if (group.preciseFromClass.length > 0) preciseCount++;
            if (group.isStatic) { persistentCount++; continue; }
            switch (group.action) {
                case FLEXingScoutActionPersistentHide: persistentCount++; break;
                case FLEXingScoutActionCollapseCell:   collapseCount++; break;
                case FLEXingScoutActionSkipControl:    skipCount++; break;
                case FLEXingScoutActionDataLayerOnly:  dataLayerCount++; break;
                default:                               temporaryCount++; break;
            }
        }
    }

    BOOL adSkipFallback = [self _adSkipFallbackEnabled];
    NSString *skipDescription = adSkipFallback
        ? @"先尝试触发跳过控件 / 关闭方法，失败再隐藏遮罩（备用跳过已开，慢一层）；"
        : @"直接隐藏遮罩（备用跳过未开，更快更稳）；";

    NSMutableString *risk = [NSMutableString string];
    if (dataLayerCount > 0) {
        [risk appendFormat:@"\n⚠️ %ld 类信息流广告疑似与普通内容共用 Cell 类，"
                            "为避免复用误杀，不会生成类级隐藏规则；请勾选下方「全局方法/数据控制点」"
                            "里的数据层过滤 / 插入点拦截规则根治。", (long)dataLayerCount];
    }
    if (preciseCount > 0) {
        [risk appendFormat:@"\n◎ %ld 类为「从混合容器下钻得到的精确广告子视图」，"
                            "只屏蔽广告本身，不会隐藏承载正常内容的宿主容器。", (long)preciseCount];
    }
    if (self.staleHostRuleNames.count > 0) {
        [risk appendFormat:@"\n⚠️ 检测到 %lu 条旧版规则仍在隐藏混合容器（%@…），"
                            "本页不会自动删除，请在独立管理 App 里手动删除。",
                            (unsigned long)self.staleHostRuleNames.count,
                            [self.staleHostRuleNames componentsJoinedByString:@"、"]];
    }
    if (temporaryCount > 0 || self.countConflict > 0) {
        [risk appendFormat:@"\n⚠️ 已跳过 %ld 类低分 / 证据冲突项，未列入清单、未落盘。",
                            (long)temporaryCount];
    }
    [risk appendString:
        @"\n◎ 本次清扫会记入采纳样本：同一指纹累计 ≥2 次确认后，历史采纳率将参与后续评分；"
        @"在管理 App 删除规则会自动记为误判样本。"];

    __weak typeof(self) weakSelf = self;
    NSString *confirmMessage = [NSString stringWithFormat:
        @"将处理 %ld 个视图，并为 %lu 类生成规则（另有 %ld 条方法控制点建议）。\n"
        @"启动/插屏 %ld：%@"
        @"横幅/悬浮 %ld：隐藏并回收占位；"
        @"信息流 %ld：折叠 Cell 内容、不留白且抗复用。%@",
        (long)viewCount, (unsigned long)viewGroups.count, (long)methodCount,
        (long)skipCount, skipDescription,
        (long)persistentCount, (long)collapseCount, risk];
    // 用自绘面板而不是 UIAlertController：文案长、且在宿主进程里系统弹窗底色常常透明。
    FLEXingShowConfirm(@"确认全局清扫", confirmMessage, @"清扫", @"取消", YES, ^{
        [weakSelf _applyViewGroups:viewGroups methodGroups:methodGroups];
    });
}

#pragma mark - 分级屏蔽 + 规则落盘

- (void)_applyViewGroups:(NSArray<FLEXingGlobalAdGroup *> *)groups
            methodGroups:(NSArray<FLEXingGlobalAdMethodGroup *> *)methodGroups {
    NSString *bundleID = self.bundleID ?: @"";
    // 每轮清扫重新允许对所有广告对象尝试一次关闭方法。
    FLEXingScoutResetCloseFired();
    NSArray<FLEXingRule *> *existingRules =
        [[FLEXingRuleStore sharedStore] localRulesForBundle:bundleID] ?: @[];

    NSMutableArray<FLEXingRule *> *rulesToSave = [NSMutableArray array];
    NSMutableSet<NSString *> *seenKeys = [NSMutableSet set];
    // 本次清扫确认的广告类，稍后写入类族记忆（放后台，避免主线程连续写 plist）。
    NSMutableArray<NSString *> *confirmedClassNames = [NSMutableArray array];
    NSInteger hiddenCount = 0, skipTriggered = 0, collapsedCount = 0, closeMethodTriggered = 0;
    NSInteger appliedViewCount = 0;
    NSInteger generatedPersistent = 0, generatedCollapse = 0, generatedSkip = 0;

    // ── 启动广告优先「根除」──
    // 开屏只写类级隐藏规则等于只盖住画面：广告对象照样请求、执行、占时间，换个跳过
    // 按钮或换模板就失效。只要方法控制点里存在开屏相关类（倒计时归零 / 拦截请求 /
    // 不启动流程），就把这些建议一并并进本次应用，落成 L1 方法规则。
    NSMutableArray<FLEXingGlobalAdMethodGroup *> *effectiveMethodGroups = [methodGroups mutableCopy];
    // 启动链路键已在扫描阶段收敛到 ≤3 条，并且排除了埋点 / 上报 / 纯配置 setter。
    // 只要链路存在，就说明有「不启动 / 时间归零 / 拦截请求」的方法级根除点。
    // 但识别出开屏宿主时以宿主整页隐藏为准：实测 SDK 子视图方法会残留启动图。
    BOOL launchHostAvailable = self.launchHostClassNames.count > 0;
    BOOL launchKillAvailable = self.launchMethodKeys.count > 0 && !launchHostAvailable;
    NSMutableSet<NSString *> *effectiveMethodKeys = [NSMutableSet set];
    for (FLEXingGlobalAdMethodGroup *g in effectiveMethodGroups) {
        for (FLEXingAdControlSuggestion *s in g.suggestions) {
            [effectiveMethodKeys addObject:[NSString stringWithFormat:@"%d|%@|%@",
                                            s.isClassMethod ? 1 : 0, s.className, s.selector]];
        }
    }
    for (FLEXingGlobalAdMethodGroup *candidate in self.methodGroups) {
        if (!launchKillAvailable) break;
        BOOL hasLaunchKey = NO;
        NSMutableArray<NSString *> *chainKeys = [NSMutableArray array];
        for (FLEXingAdControlSuggestion *s in candidate.suggestions) {
            NSString *key = [NSString stringWithFormat:@"%d|%@|%@",
                             s.isClassMethod ? 1 : 0, s.className, s.selector];
            if ([self.launchMethodKeys containsObject:key]) {
                hasLaunchKey = YES;
                [chainKeys addObject:key];
            }
        }
        if (!hasLaunchKey) continue;
        BOOL alreadyCovered = YES;
        for (NSString *key in chainKeys) {
            if (![effectiveMethodKeys containsObject:key]) { alreadyCovered = NO; break; }
        }
        if (alreadyCovered) continue;
        [effectiveMethodKeys addObjectsFromArray:chainKeys];
        [effectiveMethodGroups addObject:candidate];
    }

    // ── 1) 视图类：按广告类型分级执行即时动作 + 生成对应规则 ──────────────
    // 关键约束：复用 Cell 实例绝不写 hidden / alpha / userInteractionEnabled。
    // 该实例随后会被普通行复用，这些状态会原样带过去，造成空白行 / 不可点击，
    // 正是「信息流广告不能一刀切 hidden」的原因。这里与 F5 的安装逻辑对齐：
    // 只对 contentView 做可恢复坍陷，由 F5 钩子在该实例被普通行复用时自动还原。
    for (FLEXingGlobalAdGroup *group in groups) {
        // 静态类没有可即时操作的视图：已加入 / 已停用的类直接跳过，不重复生成规则。
        if (group.isStatic && ![self _isStaticGroupSelectable:group]) continue;
        // 精准度双保险：混合内容宿主绝不整块 hidden / 折叠，
        // 即使清单数据来自旧缓存也不能把正常内容一起抹掉。
        if (group.broadHost && !group.preciseTarget) continue;
        if (!group.isStatic) {
            for (UIView *view in group.views) {
                if (!view) continue;

                // 逐视图判断是否就是复用 Cell 本身（group 的代表画像未必覆盖全部视图）。
                UIView *enclosingCell = FLEXingScoutEnclosingCell(view);
                BOOL viewIsCell = (enclosingCell != nil && enclosingCell == view);
                UIView *contentView = nil;
                if (viewIsCell && [view respondsToSelector:@selector(contentView)]) {
                    contentView = [(id)view contentView];
                }

                appliedViewCount++;

                // 启动 / 插屏：默认直接隐藏（我们识别到广告即不显示，主动、快、无副作用）。
                // 只有用户显式开启「备用跳过」才走三级降级：先调广告对象关闭方法、
                // 再触发跳过控件，失败仍隐藏兜底。这条路径慢一层（等广告主真的放了可跳过控件），
                // 且触发动作不落盘成常驻规则——本轮清扫结束后不再监听，避免误触与性能开销。
                if (group.action == FLEXingScoutActionSkipControl &&
                    [self _adSkipFallbackEnabled]) {
                    // 清扫的即时触发同样受注入总闸约束：启动 10 秒窗口内若清扫跑在
                    // 首页上，绝不能在业务控件上调关闭方法 / 触发跳过 target。
                    BOOL armed = gFLEXingLaunchSkipArmed;
                    BOOL closeOK = (!armed ||
                        FLEXingScoutInjectionScopeAllows(view, view.window, @"sweep.close", NO)) &&
                        FLEXingScoutTryCloseAdObject(view);
                    BOOL targetOK = NO;
                    if (!closeOK && group.skipTarget &&
                        (!armed ||
                         FLEXingScoutInjectionScopeAllows(group.skipTarget, group.skipTarget.window,
                                                         @"sweep.target", YES))) {
                        targetOK = FLEXingScoutTriggerSkipTarget(group.skipTarget);
                    }
                    if (closeOK) closeMethodTriggered++;
                    else if (targetOK) skipTriggered++;
                }

                if (contentView) {
                    // 只坍陷 contentView；F5 钩子会在该实例被普通行复用时自动还原。
                    [FLEXingViewEngine collapseSpaceForView:contentView];
                    collapsedCount++;
                } else {
                    if (!view.hidden) { view.hidden = YES; hiddenCount++; }
                    if (view.alpha != 0.0) view.alpha = 0.0;
                    if (view.userInteractionEnabled) view.userInteractionEnabled = NO;
                    [FLEXingViewEngine collapseSpaceForView:view];
                }
            }
        }

        // 低分 / 冲突 / 共用 Cell 类：绝不生成类级规则（误杀兜底）。
        if (group.action == FLEXingScoutActionTemporary ||
            group.action == FLEXingScoutActionDataLayerOnly) continue;
        if (group.conflicted) continue;

        // 广告类族记忆：用户逐条确认执行过的清扫结果，就是「这确实是广告」的可靠证据。
        // 记进目标 App 自己的容器后，下次冷启动同族换样式子类（类名不带 ad token）
        // 也能靠父链直接命中，不必再人工分析一遍。仅记当前界面真实出现过的组。
        if (!group.isStatic && group.className.length > 0 &&
            (!group.broadHost || group.preciseTarget) &&
            ![confirmedClassNames containsObject:group.className]) {
            [confirmedClassNames addObject:group.className];
        }
        // 启动广告有方法级根除点时不再写类级隐藏规则：隐藏只是盖住画面，
        // 方法控制点（倒计时归零 / 拦截请求）才是「不启动广告」。
        // 判定用链路家族而不是 adType：合并后的代表行可能是被纠正过的启动类型，
        // 也可能来自同族的 Imp / Mediator 层。
        if (!group.isLaunchHost && (launchKillAvailable || launchHostAvailable) &&
            (group.adType == FLEXingAdTypeLaunch ||
             FLEXingScoutClassInLaunchChain(group.className, self.launchChainFamilies))) continue;

        FLEXingRule *rule = [self _draftRuleForGroup:group bundleID:bundleID];
        if (!rule) continue;

        NSString *key = [rule deduplicationKey];
        if (key.length == 0 || [seenKeys containsObject:key]) continue;
        [seenKeys addObject:key];

        FLEXingRule *existing = nil;
        for (FLEXingRule *candidate in existingRules) {
            if ([[candidate deduplicationKey] isEqualToString:key]) { existing = candidate; break; }
        }
        if (existing) {
            // 已存在的规则（包括用户手动停用的规则）一律不覆盖、不重新启用。
            continue;
        }
        [rulesToSave addObject:rule];

        if (group.action == FLEXingScoutActionCollapseCell) generatedCollapse++;
        else if (group.action == FLEXingScoutActionSkipControl) generatedSkip++;
        else generatedPersistent++;
    }

    // 记忆写入放到后台：一次清扫可能确认多个类，逐个写 plist 不该占用主线程。
    if (confirmedClassNames.count > 0 && bundleID.length > 0) {
        NSArray<NSString *> *classNames = [confirmedClassNames copy];
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0), ^{
            for (NSString *className in classNames) {
                FLEXingAdMemoryConfirmClass(bundleID, className, @"scout");
            }
        });
    }

    // ── 2) 方法/数据类：按学习到的选择器生成 L1 规则 ───────────────────────
    for (FLEXingGlobalAdMethodGroup *group in effectiveMethodGroups) {
        for (FLEXingAdControlSuggestion *suggestion in group.suggestions) {
            FLEXingRule *rule = [FLEXingAdControlHeuristics draftRuleFromSuggestion:suggestion
                                                                           bundleID:bundleID];
            if (!rule) continue;
            rule.enabled = YES;
            rule.appVersionCreated = self.appVersion;
            rule.note = [NSString stringWithFormat:@"%@ 全局探索生成的数据/方法控制点：%@",
                         kScoutRuleNotePrefix, suggestion.explanation ?: suggestion.selector];

            NSString *key = [rule deduplicationKey];
            if (key.length == 0 || [seenKeys containsObject:key]) continue;
            [seenKeys addObject:key];

            FLEXingRule *existing = nil;
            for (FLEXingRule *candidate in existingRules) {
                if ([[candidate deduplicationKey] isEqualToString:key]) { existing = candidate; break; }
            }
            if (existing) {
                // 已存在的规则（包括停用规则）一律不覆盖、不重新启用。
                continue;
            }
            [rulesToSave addObject:rule];
        }
    }

    // D13：本次清扫是用户逐条确认「这些确实是广告」，批量写入采纳样本。
    // 落在独立 outcome 文件，不改 deleted 事件格式、不触发规则热重载。
    if (rulesToSave.count > 0) {
        NSMutableArray<NSString *> *adoptedKeys = [NSMutableArray array];
        for (FLEXingRule *rule in rulesToSave) {
            NSString *key = [rule deduplicationKey] ?: @"";
            if (key.length > 0) [adoptedKeys addObject:key];
        }
        [[FLEXingRuleStore sharedStore]
            recordOutcomesForDeduplicationKeys:adoptedKeys
                                      bundleID:bundleID
                                         event:FLEXingRuleOutcomeEventConfirmAd];
    }

    BOOL saved = YES;
    if (rulesToSave.count > 0) {
        NSError *error = nil;
        saved = [[FLEXingRuleStore sharedStore] saveLocalRulesMerged:rulesToSave error:&error];
    }
    [[FLEXingRuleInstaller sharedInstaller] reloadRules];
    [self _refreshAppliedState];
    [self.tableView reloadData];
    // 清扫后刚变成「已加入」的静态候选若仍处于选中态，取消勾选，避免二次清扫时观感混乱。
    for (NSIndexPath *path in [self.tableView indexPathsForSelectedRows]) {
        if ([self _isSelectableIndexPath:path]) continue;
        [self.tableView deselectRowAtIndexPath:path animated:NO];
    }
    [self _updateCleanButton];

    NSString *skipResult = [self _adSkipFallbackEnabled]
        ? [NSString stringWithFormat:@"（备用跳过已开：关闭方法 %ld 次 / 跳过控件 %ld 次，失败均隐藏兜底）",
           (long)closeMethodTriggered, (long)skipTriggered]
        : @"（备用跳过未开：直接隐藏）";
    if (launchHostAvailable) {
        skipResult = [skipResult stringByAppendingString:
            @"；启动广告已改为宿主容器整页隐藏（广告与残留启动图会一起清掉），未再默认勾选 SDK 子视图方法"];
    } else if (launchKillAvailable) {
        skipResult = [skipResult stringByAppendingString:
            @"；启动广告已改为方法级根除（倒计时归零 / 拦截请求 / 不启动），未再写类级隐藏规则"];
    }
    NSString *message = saved
        ? [NSString stringWithFormat:
            @"已处理 %ld 个视图（其中 %ld 个直接隐藏、%ld 个复用 Cell 只坍陷 contentView），生成/更新 %lu 条持久规则。\n"
            @"启动/插屏 %ld 条%@ · 横幅/悬浮 %ld 条 · 信息流折叠 %ld 条（已折叠 %ld 个 Cell 内容）。\n"
            @"清单只收录高置信广告（>=80），低分 / 冲突项未列入。\n"
            @"规则已按当前 App 版本记录特征指纹；如需关闭或删除，请在独立管理 App 里操作。",
            (long)appliedViewCount, (long)hiddenCount, (long)collapsedCount,
            (unsigned long)rulesToSave.count,
            (long)generatedSkip, skipResult,
            (long)generatedPersistent, (long)generatedCollapse, (long)collapsedCount]
        : @"视图已临时隐藏，但规则保存失败，重启后可能恢复。请检查存储权限。";
    [self _showAlertWithTitle:saved ? @"全局清扫完成" : @"保存失败"
                     message:message
                     onClose:NO];
}

/// 通用结构类：这类类名本身没有广告语义，用「祖先签名 + 同类序号」做精准定位时，
/// 结构签名会被之后同位置出现的任意页面复用（虎扑「隐藏 UIView（仅此处）」命中
/// 「全部频道」弹层根视图 → 整页触控失效）。全局清扫绝不为它们生成 L2 规则。
static BOOL FLEXingScoutClassIsGenericStructural(NSString *className) {
    if (className.length == 0) return NO;
    static NSSet<NSString *> *names;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        names = [NSSet setWithArray:@[@"UIView", @"UIWindow", @"UIControl", @"UIButton",
                                      @"UILabel", @"UIImageView", @"UIScrollView", @"UITableView",
                                      @"UICollectionView", @"UIStackView", @"UIApplication"]];
    });
    return [names containsObject:className];
}

/// 按分档动作构造一条 L2 规则，并写入特征指纹（版本 / 置信度 / 命中理由 / 广告类型）。
- (FLEXingRule *)_draftRuleForGroup:(FLEXingGlobalAdGroup *)group bundleID:(NSString *)bundleID {
    // 混合内容宿主不得生成整类规则；只有确实定位到单一结构锚点才允许精准规则。
    if (group.broadHost && !group.preciseTarget) return nil;
    // 规则生成端禁区：
    // ① 通用结构类（UIView 等）不做类级规则——引擎不收系统类，落盘也装不上；
    // ② 锚点是「页面根视图 / 系统转场容器」时不落盘：通用结构类会跨页面复用结构签名
    //    （虎扑「隐藏 UIView（仅此处）」命中后来弹出的「全部频道」弹层根视图），
    //    精准规则隐藏的是承载整页交互的容器本身。运行时 FLEXingViewEngine 还有同口径
    //    兜底，两条防线互不替代。
    UIView *structuralAnchor = group.views.firstObject;
    BOOL structuralTarget = structuralAnchor &&
        [FLEXingViewEngine isProtectedInteractionContainer:structuralAnchor];
    if (FLEXingScoutClassIsGenericStructural(group.className) &&
        (!group.preciseTarget || structuralTarget || !structuralAnchor)) return nil;
    if (structuralTarget && group.preciseTarget) return nil;
    FLEXingRule *rule = [FLEXingRule newLocalRuleForBundle:bundleID];
    rule.layer = FLEXingRuleLayerL2;
    rule.className = group.className;
    rule.selector = nil;
    rule.enabled = YES;
    rule.recoverable = YES;
    rule.adType = group.adType;
    rule.detectionConfidence = group.score;
    rule.executionSafety = group.conflicted
        ? FLEXingAdExecutionSafetyConditional : FLEXingAdExecutionSafetyPass;
    rule.appVersionCreated = self.appVersion;
    rule.name = [NSString stringWithFormat:@"全局广告清扫 · %@ · %@",
                 FLEXingScoutTypeName(group.adType), group.className];

    // 【优化点】preciseTarget 不能再被写成类级规则。
    // 只有组内视图的 window/祖先链/同类序号一致时才落盘精准规则；
    // 同类但结构不一致时拒绝生成，避免一个规则误伤其它页面/其它位置。
    if (group.preciseTarget) {
        UIView *anchor = group.views.firstObject;
        if (!anchor || group.views.count == 0) return nil;
        NSMutableArray<NSString *> *ancestorNames = [NSMutableArray array];
        UIView *ancestor = anchor.superview;
        NSInteger depth = 0;
        while (ancestor && depth++ < 4) {
            [ancestorNames addObject:NSStringFromClass(ancestor.class) ?: @""];
            ancestor = ancestor.superview;
        }
        NSString *ancestorSignature = [ancestorNames componentsJoinedByString:@">"];
        UIWindow *window = anchor.window;
        NSString *windowClass = window ? NSStringFromClass(window.class) : nil;
        NSInteger sameClassIndex = 0;
        NSInteger sameClassCount = 0;
        if (anchor.superview) {
            for (UIView *sibling in anchor.superview.subviews) {
                if (![NSStringFromClass(sibling.class) isEqualToString:group.className]) continue;
                if (sibling == anchor) sameClassIndex = sameClassCount;
                sameClassCount++;
            }
        }
        // 同一聚合组内所有实例必须具有相同定位签名，否则不创建一个会扩大命中面的规则。
        for (UIView *candidate in group.views) {
            // 不同父容器中的同类 View 即使祖先类名相同、同类序号相同，也可能是不同广告位。
            // 只有同一个实际父容器内的候选才允许合并为一条精准规则。
            if (!candidate || candidate.superview != anchor.superview ||
                ![NSStringFromClass(candidate.class) isEqualToString:group.className]) return nil;
            NSMutableArray<NSString *> *candidateAncestors = [NSMutableArray array];
            UIView *cursor = candidate.superview;
            NSInteger candidateDepth = 0;
            while (cursor && candidateDepth++ < 4) {
                [candidateAncestors addObject:NSStringFromClass(cursor.class) ?: @""];
                cursor = cursor.superview;
            }
            NSString *candidateSignature = [candidateAncestors componentsJoinedByString:@">"];
            UIWindow *candidateWindow = candidate.window;
            NSString *candidateWindowClass = candidateWindow ? NSStringFromClass(candidateWindow.class) : nil;
            NSInteger candidateIndex = 0;
            if (candidate.superview) {
                for (UIView *sibling in candidate.superview.subviews) {
                    if (![NSStringFromClass(sibling.class) isEqualToString:group.className]) continue;
                    if (sibling == candidate) break;
                    candidateIndex++;
                }
            }
            BOOL sameWindowClass = (candidateWindowClass.length == 0 && windowClass.length == 0) ||
                                  [candidateWindowClass isEqualToString:windowClass];
            if (![candidateSignature isEqualToString:ancestorSignature] ||
                !sameWindowClass || candidateIndex != sameClassIndex) return nil;
        }
        rule.ancestorSignature = ancestorSignature;
        rule.windowClass = windowClass;
        rule.sameClassIndex = sameClassIndex;
        rule.siblingIndexTargeting = (sameClassCount > 1);
        rule.preciseTargeting = YES;
    } else {
        rule.preciseTargeting = NO;
    }

    NSMutableString *note = [NSMutableString stringWithString:kScoutRuleNotePrefix];
    [note appendFormat:@" 类型=%@；置信度=%ld；动作=%@；命中特征=%@；定位=%@",
           FLEXingScoutTypeName(group.adType), (long)group.score,
           FLEXingScoutActionName(group.action, [self _adSkipFallbackEnabled]),
           [group.reasons componentsJoinedByString:@"、"] ?: @"类名特征",
           rule.preciseTargeting ? @"精准结构定位" : @"类级定位"];
    if (group.negativeReasons.count > 0) {
        [note appendFormat:@"；负面证据=%@", [group.negativeReasons componentsJoinedByString:@"、"]];
    }
    rule.note = note;

    switch (group.action) {
        case FLEXingScoutActionPersistentHide:
        case FLEXingScoutActionSkipControl:
            rule.action = FLEXingRuleActionPersistentHidden;
            break;
        case FLEXingScoutActionCollapseCell:
            rule.action = FLEXingRuleActionCollapseAdCell;
            rule.detectionConfidence = MAX(80, group.score);
            rule.strategyRank = FLEXingAdStrategyRankF5;
            break;
        default:
            return nil;
    }
    return rule;
}

#pragma mark - 提示

// 撤销 / 清空本 App 探索规则的能力已移交独立管理 App：那里可快速开启、关闭、删除规则，
// 因此本页不再保留「撤销本次 / 清空探索规则」入口与视图状态回滚逻辑。

- (void)_showAlertWithTitle:(NSString *)title
                    message:(NSString *)message
                    onClose:(BOOL)close {
    // 统一走自绘面板：FLEX 注入在宿主进程里，系统 alert 的玻璃底色在宿主窗口上
    // 经常几乎透明，加上广告 SDK 悬浮窗层级更高，会盖住弹窗只剩几个字。
    void (^onClose)(void) = nil;
    if (close) {
        __weak typeof(self) weakSelf = self;
        onClose = ^{ [weakSelf dismissViewControllerAnimated:YES completion:nil]; };
    }
    FLEXingShowConfirm(title, message, @"好", nil, NO, onClose);
}

@end
