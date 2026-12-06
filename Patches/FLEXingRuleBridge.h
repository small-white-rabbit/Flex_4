//
//  FLEXingRuleBridge.h
//  FlexPatch — FLEX 接线层 + 四条入口桥接
//
//  通过 FLEXManager registerGlobalEntryWithName:viewControllerFutureBlock:
//  挂进 FLEX 面板，Tweak.xm 零改动。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "FLEXingRuleModel.h"

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingRuleBridge : NSObject

+ (instancetype)sharedBridge;

/// FLEX 视图选择手势最近一次点选的屏幕坐标（UIWindow 坐标系）。
/// WKCompositingView 以下的广告是 DOM，只能靠这个点做 elementFromPoint 命中；
/// 初始值为 (-1,-1)，表示尚未记录。
@property (nonatomic) CGPoint lastSelectionScreenPoint;

/// 将「规则编辑器」入口注册到 FLEX 全局菜单（需在 FLEXManager 加载后调用）
- (void)registerFLEXEntryIfNeeded:(id)flexManager;

/// 四条入口 → 生成规则草稿 ─────────────────────────────────────────────────────

/// 入口1：从 FLEX 视图选择器（UIView 实例）生成 L2 规则草稿
- (FLEXingRule *)draftL2RuleFromView:(UIView *)view bundleID:(NSString *)bundleID;

/// 入口1 的快捷版：选中视图后直接弹出动作菜单（隐藏/透明/禁用交互/完整编辑），
/// 选完即落地保存。供 FLEX 视图选择器上的「＋规则」按钮调用。
- (void)presentQuickAddForView:(UIView *)view host:(UIViewController *)host;

/// 统一「智能识别中心」：概览 / 元素地图 / 方法候选 / 全局类 / 广告 SDK。
/// 这是选中元素后的唯一智能分析入口。
- (void)presentSmartCenterForView:(UIView *)view host:(UIViewController *)host;

/// 入口2：从 Heap Objects 实例 → 类 → 方法列表，让用户选择 selector，生成 L1 规则草稿
/// 返回该实例所在类的方法列表（供 UI 展示），userInfo 含 className
- (NSArray<NSDictionary *> *)methodListForObject:(id)object;

/// 入口3：从类浏览器（已知 className）→ 方法列表
- (NSArray<NSDictionary *> *)methodListForClassName:(NSString *)className;

/// 入口4：从方法列表行（已有 className/selector/typeEncoding）生成 L1 规则草稿（最短路径）
- (FLEXingRule *)draftL1RuleFromClass:(NSString *)className
                             selector:(NSString *)selector
                        isClassMethod:(BOOL)isClassMethod
                         typeEncoding:(NSString *)typeEncoding
                             bundleID:(NSString *)bundleID;

/// FlexPatch：从 FLEX 元素详情页批量选取条目并生成规则草稿列表，
/// 推入预览确认页。drafts 格式见 FLEXObjectExplorerViewController 注释。
+ (void)batchAddRuleDrafts:(NSArray<NSDictionary *> *)drafts
        fromViewController:(UIViewController *)host;

/// 全局广告探索：扫描 App 内所有窗口的视图树，按广告类聚合并一键清扫 + 生成持久规则。
/// 由 FLEX 底部工具栏的「ads」入口调用（libFLEX 与注入侧分属两个 dylib，运行时桥接）。
+ (void)presentGlobalAdScoutFromHost:(UIViewController *)host;

@end

NS_ASSUME_NONNULL_END
