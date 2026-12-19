//
//  FLEXingViewEngine.h
//  FlexPatch — L2 视图层 + L3 占位回收层引擎
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "FLEXingRuleModel.h"

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, FLEXingViewApplyResult) {
    FLEXingViewApplyResultSuccess = 0,
    FLEXingViewApplyResultViewNil,          // 目标视图为 nil
    FLEXingViewApplyResultUnsupportedAction,// 阶段1不支持的动作
    FLEXingViewApplyResultConstraintShared, // 约束被共享，拒绝回收
    FLEXingViewApplyResultUnrecoverable,    // 不可恢复动作，需重启
    FLEXingViewApplyResultProtectedTarget,  // 旧版结构容器保护返回值（现仅创建时提醒，运行时不再拦截，保留兼容）
};

@interface FLEXingViewEngine : NSObject

+ (instancetype)sharedEngine;

/// 该视图是否属于「隐藏 / 透明 / 禁用交互 / 移除」时需要提醒的风险目标：**主界面窗口里**的页面
/// （UIViewController）根视图与 UIKit 转场 / 容器视图（UITransitionView / UIDropShadowView /
/// UILayoutContainerView / UINavigationTransitionView / UIViewControllerWrapperView）。
/// 对它们做隐藏类动作可能让整页内容不可见或完全点不动，但规则可随时关闭/删除恢复，
/// 因此只在创建规则时二次确认提醒；运行时不再拦截，全局清扫自动生成规则时仍以此跳过。
/// 明确放行：UIWindow 自身（隐藏整窗不会留下吞触摸层，是独立开屏窗口屏蔽的主力手段）
/// 与独立开屏 / 广告窗口内部的视图（主界面在另一个窗口）。
+ (BOOL)isProtectedInteractionContainer:(UIView *)view;

/// 对指定视图应用 L2/L3 规则中的动作
- (FLEXingViewApplyResult)applyRule:(FLEXingRule *)rule toView:(UIView *)view;

/// 【优化点】公开与执行路径一致的定位判断，供智能识别中心关联精准规则。
- (BOOL)rule:(FLEXingRule *)rule matchesView:(UIView *)view;

/// 恢复已应用的可恢复动作（逆序）
- (BOOL)revertRule:(FLEXingRule *)rule forView:(UIView *)view needsReboot:(BOOL *)needsReboot;

/// 注册一个「视图出现时」的 L2/L3 规则，待匹配视图出现时自动触发
- (void)registerDeferredRule:(FLEXingRule *)rule;

/// 取消注册单条规则
- (void)unregisterDeferredRule:(FLEXingRule *)rule;

/// 清除所有已注册的延迟规则（热重载前调用）
- (void)unregisterAllDeferredRules;

/// 移除全部「持久隐藏」的类级 layoutSubviews 钩子（热重载 / 关闭补丁时调用）
/// 批次 3 新增：同时清理 CollapseAdCell（F5）的类级钩子，不新增公开方法，
/// 保持调用方（FLEXingRuleInstaller）无需改动。
- (void)uninstallAllPersistentRules;

/// 视图规则命中快照：ruleUUID → @{@"count": NSNumber, @"last": NSNumber}
- (NSDictionary<NSString *, NSDictionary<NSString *, id> *> *)hitSnapshot;

/// 当前是否有待匹配的 L2/L3 规则（用于 UIView 热路径的廉价短路）
@property (nonatomic, readonly) BOOL hasDeferredRules;

/// 视图进入父视图 / 窗口时调用：匹配 className 并应用动作。
/// 由 Tweak 侧 hook UIView -didMoveToSuperview / -didMoveToWindow 触发；同一视图对同一规则只应用一次。
- (void)applyDeferredRulesToView:(UIView *)view;

/// 回收被隐藏视图的占位空间（主线程安全，内部自动切主线程）。
/// 会按顺序尝试：UIStackView 自动收拢 → 折叠广告专用父容器 →
/// 归零已有高度约束 → 追加 height=0 必选约束 → 归零容器与父视图的上下贴边间距 →
/// 非 Auto Layout 时归零 frame。
/// 同一视图实例只执行一次，避免 layoutSubviews 反复调用造成布局死循环。
+ (void)collapseSpaceForView:(UIView *)view;

/// 遵守规则隐藏视图前调用：记录原始 hidden，关闭开关时可原样还原。
+ (void)markHiddenByRule:(UIView *)view;

/// 还原所有被规则改过的视图外观（hidden / alpha / 交互）与被回收的占位。
/// 关闭规则开关或卸载全部规则后调用，否则已在屏幕上的视图会继续保持旧状态。
+ (void)restoreAllAppliedRuleEffects;

@end

NS_ASSUME_NONNULL_END
