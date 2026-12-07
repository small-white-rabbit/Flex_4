//
//  FLEXingUIStyle.h
//  FlexPatch
//
//  FLEX 是以 tweak 形式注入宿主 App 的：宿主进程里任何 UIAppearance 全局设置
//  （[[UILabel appearance] setFont:] / [[UIBarButtonItem appearance]
//  setTitleTextAttributes:] / [[UINavigationBar appearance] setStandardAppearance:]
//  / UIView.appearance.tintColor）都会一并作用在 FLEX 面板上。表现为：
//    · 我们自己加的「全选 / 批量 / 全部 / 添加所选」等按钮有时是透明色、
//      有时变成宿主 App 的自定义字体，甚至整个导航栏按钮都看不见；
//    · FLEX 原生表格、说明文字也跟着宿主 App 的字体走。
//
//  这里给出一套与宿主 App 完全解耦的「统一字体 + 统一色板」：
//    · 字体一律固定系统字体（按钮固定 15/15-semibold，标题 17-semibold），
//      不跟宿主字体族、不跟 appearance；普通文本只归一字体族、保留原有字号
//      和粗体，避免把标题/脚注的层级压平。
//    · 颜色统一用 FLEX 自身主题同款的系统动态色（FLEXColor.tintColor 就是
//      systemBlueColor，primaryTextColor 就是 labelColor），深浅模式自动适配，
//      但绝不再继承宿主 App 的 tintColor / appearance 前景色。
//    · UIBarButtonItem 显式写全状态 titleTextAttributes（含 disabled），
//      导航栏 / 工具栏显式写独立的 iOS 13+ appearance，隔离宿主全局透明栏。
//
//  全部实现为 static inline：纯头文件、零编译单元、零链接符号，libFLEX.dylib
//  （独立 subproject）、tweak、FLEXingManager.app 都能直接内联，不需要改
//  Makefile 的 *_FILES，也不会产生跨 dylib 的未定义符号。
//

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <string.h>

// 头文件守卫：全部实现是 static inline，理论上 #import 已幂等；但若同一编译单元
// 混用 "FLEXingUIStyle.h" 与 "../Shared/FLEXingUIStyle.h" 两种路径，重复定义
// 会直接编译失败。加守卫彻底杜绝这一类事故。
#ifndef FLEXING_UI_STYLE_H
#define FLEXING_UI_STYLE_H

// 刻意不用 NS_ASSUME_NONNULL：这里的入参允许传 nil（color=nil 表示沿用语义色、
// view=nil 表示跳过），全部函数在入口处自行判空。

#pragma mark - 统一色板（与 FLEXColor 主题一致）

static inline UIColor *FLEXingUIAccentColor(void)          { return UIColor.systemBlueColor; }
static inline UIColor *FLEXingUIPrimaryTextColor(void)    { return UIColor.labelColor; }
static inline UIColor *FLEXingUISecondaryTextColor(void)  { return UIColor.secondaryLabelColor; }
static inline UIColor *FLEXingUIDisabledTextColor(void)   { return UIColor.tertiaryLabelColor; }
static inline UIColor *FLEXingUIDestructiveColor(void)    { return UIColor.systemRedColor; }
static inline UIColor *FLEXingUISuccessColor(void)        { return UIColor.systemGreenColor; }
static inline UIColor *FLEXingUIWarningColor(void)        { return UIColor.systemOrangeColor; }
static inline UIColor *FLEXingUIBarBackgroundColor(void)  { return UIColor.systemBackgroundColor; }

#pragma mark - 统一字体（固定系统字体，杜绝宿主 App 字体 / appearance 干扰）

/// 普通导航/工具栏按钮：统一 15 号 medium
static inline UIFont *FLEXingUIBarFont(void) {
    return [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
}
/// Done 类主操作按钮：统一 15 号 semibold（只靠字重区分，不靠颜色）
static inline UIFont *FLEXingUIBarStrongFont(void) {
    return [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
}
static inline UIFont *FLEXingUINavigationTitleFont(void) {
    return [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
}
static inline UIFont *FLEXingUIBodyFont(void)      { return [UIFont systemFontOfSize:14]; }
static inline UIFont *FLEXingUICaptionFont(void)   { return [UIFont systemFontOfSize:12]; }
static inline UIFont *FLEXingUIHeadlineFont(void)  { return [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold]; }

/// 把宿主 App 的自定义字体换成同字号、同粗细的系统字体；层级字号保持不变。
static inline UIFont *FLEXingUINormalizedFont(UIFont *font) {
    if (!font) return FLEXingUIBodyFont();
    CGFloat size = font.pointSize;
    if (!(size > 6.0 && size <= 48.0)) size = 14.0;
    UIFontDescriptorSymbolicTraits traits = font.fontDescriptor.symbolicTraits;
    if (traits & UIFontDescriptorTraitBold) return [UIFont boldSystemFontOfSize:size];
    return [UIFont systemFontOfSize:size];
}

/// 已是系统字体（含 Dynamic Type 的 .SFUI-*）就不再改写，避免在 didMoveToWindow
/// 热路径上反复 setFont 触发无谓的 layout。
static inline BOOL FLEXingUIIsSystemFont(UIFont *font) {
    if (!font) return YES;
    NSString *name = font.fontName ?: @"";
    return [name hasPrefix:@".SF"] || [name containsString:@"SFUI"] ||
           [name hasPrefix:@"Helvetica"] || [name hasPrefix:@"AppleSystem"];
}

/// 文字色是否等于「看不见」：宿主 App 常把 appearance 前景色设成 clearColor
/// 或极淡的同底色，这就是按钮「和透明的一样」的根因。
static inline BOOL FLEXingUIIsInvisibleColor(UIColor *color) {
    if (!color) return YES;
    CGColorRef cg = color.CGColor;
    return !cg || CGColorGetAlpha(cg) < 0.12;
}

/// 是否 FLEX 自己的窗口。只在这个窗口内做样式归一，宿主 App 的 UI 一律不碰。
/// 用 class_getName 而不是 NSStringFromClass：这是 didMoveToWindow 热路径，
/// 每个宿主 App 的每个视图入窗都会走一次，必须避免 NSString 分配。
static inline BOOL FLEXingIsFLEXWindow(UIWindow *window) {
    if (!window) return NO;
    static Class flexWindowClass = Nil;
    if (!flexWindowClass) flexWindowClass = NSClassFromString(@"FLEXWindow");
    if (flexWindowClass && [window isKindOfClass:flexWindowClass]) return YES;
    // 兜底：FLEX 的窗口类名都以 FLEX 开头。class_getName 返回 C 字符串，
    // 前缀比较零分配。
    const char *name = class_getName(object_getClass(window));
    return name && strncmp(name, "FLEX", 4) == 0;
}

#pragma mark - UIBarButtonItem：显式写死字体 + 颜色，覆盖宿主 appearance

static inline NSDictionary<NSAttributedStringKey, id> *
FLEXingUIBarTitleAttributes(UIFont *font, UIColor *color) {
    return @{
        NSFontAttributeName: font ?: FLEXingUIBarFont(),
        NSForegroundColorAttributeName: color ?: FLEXingUIAccentColor(),
    };
}

/// color 传 nil 时：保留该 item 已经显式设置过的语义色（红/绿/橙），
/// 否则统一用主题蓝。这样「统一」不等于把所有语义色抹平。
static inline void FLEXingStyleBarButtonItem(UIBarButtonItem *item, UIColor *color) {
    if (!item) return;
    // 不直接信任 item.tintColor：宿主 App 常把 tintColor（或 bar 的继承色）设成
    // clearColor，若拿它当文字色，按钮又会变透明。只有可见的已有色才当语义色保留。
    UIColor *existing = item.tintColor;
    BOOL hasVisibleSemanticColor = existing && !FLEXingUIIsInvisibleColor(existing);
    UIColor *resolved = color ?: (hasVisibleSemanticColor ? existing : FLEXingUIAccentColor());
    UIFont *font = (item.style == UIBarButtonItemStyleDone)
        ? FLEXingUIBarStrongFont() : FLEXingUIBarFont();

    NSDictionary *normal = FLEXingUIBarTitleAttributes(font, resolved);
    NSDictionary *pressed = FLEXingUIBarTitleAttributes(font, [resolved colorWithAlphaComponent:0.55]);
    // disabled 必须显式给可见色：宿主 App 常把 disabled 前景色设成 clearColor，
    // 而「添加所选」默认就是 disabled，表现出来就是按钮整个消失。
    NSDictionary *disabled = FLEXingUIBarTitleAttributes(font, FLEXingUIDisabledTextColor());

    [item setTitleTextAttributes:normal forState:UIControlStateNormal];
    [item setTitleTextAttributes:normal forState:UIControlStateSelected];
    [item setTitleTextAttributes:normal forState:UIControlStateFocused];
    [item setTitleTextAttributes:pressed forState:UIControlStateHighlighted];
    [item setTitleTextAttributes:disabled forState:UIControlStateDisabled];
    item.tintColor = resolved;
}

static inline void FLEXingStyleBarButtonItems(NSArray<UIBarButtonItem *> *items) {
    for (UIBarButtonItem *item in items) FLEXingStyleBarButtonItem(item, nil);
}

static inline void FLEXingStyleNavigationItem(UINavigationItem *item) {
    if (!item) return;
    FLEXingStyleBarButtonItems(item.leftBarButtonItems);
    FLEXingStyleBarButtonItems(item.rightBarButtonItems);
}

#pragma mark - 导航栏 / 工具栏：独立 appearance，隔离宿主全局透明栏

static inline UIBarButtonItemAppearance *FLEXingUINewItemAppearance(BOOL done) {
    UIBarButtonItemAppearance *appearance = [[UIBarButtonItemAppearance alloc] init];
    UIFont *font = done ? FLEXingUIBarStrongFont() : FLEXingUIBarFont();
    NSDictionary *normal = FLEXingUIBarTitleAttributes(font, FLEXingUIAccentColor());
    NSDictionary *pressed = FLEXingUIBarTitleAttributes(font, [FLEXingUIAccentColor() colorWithAlphaComponent:0.55]);
    NSDictionary *disabled = FLEXingUIBarTitleAttributes(font, FLEXingUIDisabledTextColor());
    appearance.normal.titleTextAttributes = normal;
    appearance.highlighted.titleTextAttributes = pressed;
    appearance.disabled.titleTextAttributes = disabled;
    appearance.focused.titleTextAttributes = normal;
    return appearance;
}

static inline void FLEXingStyleNavigationBar(UINavigationBar *bar) {
    if (!bar) return;
    bar.tintColor = FLEXingUIAccentColor();
    NSDictionary *title = @{
        NSFontAttributeName: FLEXingUINavigationTitleFont(),
        NSForegroundColorAttributeName: FLEXingUIPrimaryTextColor(),
    };
    if (@available(iOS 13.0, *)) {
        UINavigationBarAppearance *appearance = [[UINavigationBarAppearance alloc] init];
        [appearance configureWithDefaultBackground];
        // 明确不透明底色，宿主 App 的「透明导航栏」appearance 不再生效。
        appearance.backgroundColor = FLEXingUIBarBackgroundColor();
        appearance.titleTextAttributes = title;
        appearance.largeTitleTextAttributes = @{
            NSFontAttributeName: [UIFont systemFontOfSize:34 weight:UIFontWeightBold],
            NSForegroundColorAttributeName: FLEXingUIPrimaryTextColor(),
        };
        appearance.buttonAppearance = FLEXingUINewItemAppearance(NO);
        appearance.doneButtonAppearance = FLEXingUINewItemAppearance(YES);
        appearance.backButtonAppearance = FLEXingUINewItemAppearance(NO);
        bar.standardAppearance = appearance;
        bar.compactAppearance = appearance;
        bar.scrollEdgeAppearance = appearance;
        if (@available(iOS 15.0, *)) bar.compactScrollEdgeAppearance = appearance;
    } else {
        bar.titleTextAttributes = title;
    }
}

static inline void FLEXingStyleToolbarView(UIToolbar *toolbar) {
    if (!toolbar) return;
    toolbar.tintColor = FLEXingUIAccentColor();
    if (@available(iOS 13.0, *)) {
        UIToolbarAppearance *appearance = [[UIToolbarAppearance alloc] init];
        [appearance configureWithDefaultBackground];
        appearance.backgroundColor = FLEXingUIBarBackgroundColor();
        appearance.buttonAppearance = FLEXingUINewItemAppearance(NO);
        appearance.doneButtonAppearance = FLEXingUINewItemAppearance(YES);
        toolbar.standardAppearance = appearance;
        toolbar.compactAppearance = appearance;
    }
}

#pragma mark - 文本兜底：只修「字体族被换掉」和「文字透明」，保留层级与语义色

/// 只处理 view 自身，供 didMoveToWindow 热路径调用（O(1)，不递归）。
static inline void FLEXingNormalizeTextView(UIView *view) {
    if (!view) return;
    if ([view isKindOfClass:[UILabel class]]) {
        UILabel *label = (UILabel *)view;
        if (!FLEXingUIIsSystemFont(label.font)) label.font = FLEXingUINormalizedFont(label.font);
        if (label.text.length > 0 && FLEXingUIIsInvisibleColor(label.textColor)) {
            label.textColor = FLEXingUIPrimaryTextColor();
        }
        return;
    }
    if ([view isKindOfClass:[UITextField class]]) {
        UITextField *field = (UITextField *)view;
        if (!FLEXingUIIsSystemFont(field.font)) field.font = FLEXingUINormalizedFont(field.font);
        if (FLEXingUIIsInvisibleColor(field.textColor)) field.textColor = FLEXingUIPrimaryTextColor();
        return;
    }
    if ([view isKindOfClass:[UITextView class]]) {
        UITextView *textView = (UITextView *)view;
        if (!FLEXingUIIsSystemFont(textView.font)) textView.font = FLEXingUINormalizedFont(textView.font);
        if (FLEXingUIIsInvisibleColor(textView.textColor)) textView.textColor = FLEXingUIPrimaryTextColor();
        return;
    }
    if ([view isKindOfClass:[UIButton class]]) {
        UIButton *button = (UIButton *)view;
        UILabel *label = button.titleLabel;
        if (label && !FLEXingUIIsSystemFont(label.font)) label.font = FLEXingUINormalizedFont(label.font);
        if (FLEXingUIIsInvisibleColor([button titleColorForState:UIControlStateNormal])) {
            [button setTitleColor:FLEXingUIAccentColor() forState:UIControlStateNormal];
        }
        return;
    }
}

/// 有界 BFS（600 节点 / 12 层），供页面出现时一次性补齐已创建的 cell / header。
static inline void FLEXingNormalizeTextTree(UIView *root) {
    if (!root) return;
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:root];
    NSUInteger head = 0, budget = 600, depthLeft = 12, levelEnd = 1;
    while (head < queue.count && budget > 0) {
        if (head >= levelEnd) {
            if (--depthLeft == 0) break;
            levelEnd = queue.count;
        }
        UIView *view = queue[head++];
        budget--;
        FLEXingNormalizeTextView(view);
        for (UIView *sub in view.subviews) {
            if (budget == 0 || queue.count >= 600) break;
            [queue addObject:sub];
        }
    }
}

#pragma mark - 页面级一键接入

static inline void FLEXingApplyUniformAppearance(UIViewController *vc) {
    if (!vc || !vc.isViewLoaded) return;
    // 阻断宿主 App 的 tintColor 继承链；只改我们自己的视图，不动宿主窗口。
    vc.view.tintColor = FLEXingUIAccentColor();
    FLEXingStyleNavigationBar(vc.navigationController.navigationBar);
    FLEXingStyleToolbarView(vc.navigationController.toolbar);
    FLEXingStyleNavigationItem(vc.navigationItem);
    FLEXingStyleBarButtonItems(vc.toolbarItems);
    FLEXingNormalizeTextTree(vc.view);
}

/// FLEX 窗口级：面板一出现就把整棵视图树的字体族 / 透明文字统一掉。
static inline void FLEXingApplyUniformAppearanceToFLEXWindow(UIWindow *window) {
    if (!FLEXingIsFLEXWindow(window)) return;
    window.tintColor = FLEXingUIAccentColor();
    FLEXingNormalizeTextTree(window);
}

#endif /* FLEXING_UI_STYLE_H */
