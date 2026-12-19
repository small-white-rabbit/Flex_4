//
//  FLEXingDesignSystem.h
//  FLEXingManager
//
//  管理端 App 统一设计 Token（纯头文件 static inline：零编译单元、零链接依赖）。
//
//  风格基准 = 现有原生 HIG 风格：
//    · 页面底色 systemGroupedBackground，卡片 / 单元格 secondarySystemGroupedBackground，
//      弹窗 / 浮层 systemBackground（与 FLEXingNoticePanel、FLEXingShareCenter 一致）；
//    · 颜色全部用系统动态语义色（蓝=强调，绿=成功，橙=等待 / 警示，红=失败 / 删除），
//      浅色底纹沿用规则列表既有的 0.15 / 0.12 / 0.12 透明度；
//    · 字体统一 SF 系统字体：文档标题 24 bold / 指标数字 26 semibold / 弹窗标题 17 semibold /
//      卡片与面板标题 16 semibold / 行标题 16 regular / 正文 15 / 说明 14 / 脚注 12 / 标签 11；
//    · 卡片、弹窗、菜单统一 16pt 连续圆角；面板入场 0.18s、退场 0.16s，遮罩 0.45。
//
//  新增管理端界面请优先引用这里，不要再次散落字面量。
//

#ifndef FLEXING_DESIGN_SYSTEM_H
#define FLEXING_DESIGN_SYSTEM_H

#import <UIKit/UIKit.h>

#pragma mark - 色板（全部系统动态色，深浅模式自动适配）

static inline UIColor *FLEXingDSColorBackground(void)     { return UIColor.systemGroupedBackgroundColor; }
static inline UIColor *FLEXingDSColorSurface(void)        { return UIColor.secondarySystemGroupedBackgroundColor; }
static inline UIColor *FLEXingDSColorPanelSurface(void)   { return UIColor.systemBackgroundColor; }
static inline UIColor *FLEXingDSColorAccent(void)         { return UIColor.systemBlueColor; }
static inline UIColor *FLEXingDSColorSuccess(void)        { return UIColor.systemGreenColor; }
static inline UIColor *FLEXingDSColorWarning(void)        { return UIColor.systemOrangeColor; }
static inline UIColor *FLEXingDSColorDanger(void)         { return UIColor.systemRedColor; }
static inline UIColor *FLEXingDSColorTextPrimary(void)    { return UIColor.labelColor; }
static inline UIColor *FLEXingDSColorTextSecondary(void)  { return UIColor.secondaryLabelColor; }
static inline UIColor *FLEXingDSColorTextTertiary(void)   { return UIColor.tertiaryLabelColor; }
static inline UIColor *FLEXingDSColorSeparator(void)      { return UIColor.separatorColor; }
static inline UIColor *FLEXingDSColorFillSubtle(void)     { return UIColor.tertiarySystemFillColor; }

/// 规则行浅色底纹 / 角标底色：浅绿 0.15、浅红 0.12、浅橙 0.12。
static inline UIColor *FLEXingDSColorSuccessTint(void) {
    return [FLEXingDSColorSuccess() colorWithAlphaComponent:0.15];
}
static inline UIColor *FLEXingDSColorDangerTint(void) {
    return [FLEXingDSColorDanger() colorWithAlphaComponent:0.12];
}
static inline UIColor *FLEXingDSColorWarningTint(void) {
    return [FLEXingDSColorWarning() colorWithAlphaComponent:0.12];
}

#pragma mark - 字体（SF 系统字体，固定字号）

static inline UIFont *FLEXingDSFontMetric(void) {
    return [UIFont systemFontOfSize:26.0 weight:UIFontWeightSemibold];      // 首页统计数字
}
static inline UIFont *FLEXingDSFontDocumentTitle(void) {
    return [UIFont systemFontOfSize:24.0 weight:UIFontWeightBold];         // 文档主标题
}
static inline UIFont *FLEXingDSFontHeading(void) {
    return [UIFont systemFontOfSize:18.0 weight:UIFontWeightSemibold];     // 文档小节标题
}
static inline UIFont *FLEXingDSFontPanelTitle(void) {
    return [UIFont systemFontOfSize:17.0 weight:UIFontWeightSemibold];     // 弹窗标题
}
static inline UIFont *FLEXingDSFontCardTitle(void) {
    return [UIFont systemFontOfSize:16.0 weight:UIFontWeightSemibold];     // 卡片 / 面板标题
}
static inline UIFont *FLEXingDSFontAction(void) {
    return [UIFont systemFontOfSize:16.0 weight:UIFontWeightMedium];       // 操作按钮 / 菜单按钮
}
static inline UIFont *FLEXingDSFontRowTitle(void) {
    return [UIFont systemFontOfSize:16.0 weight:UIFontWeightRegular];      // 列表 / 菜单行标题
}
static inline UIFont *FLEXingDSFontBody(void) {
    return [UIFont systemFontOfSize:15.0 weight:UIFontWeightRegular];      // 常规正文
}
static inline UIFont *FLEXingDSFontSubheadline(void) {
    return [UIFont systemFontOfSize:14.0 weight:UIFontWeightRegular];      // 弹窗正文 / 说明
}
static inline UIFont *FLEXingDSFontSectionTitle(void) {
    return [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];     // 分组头标题
}
static inline UIFont *FLEXingDSFontFootnote(void) {
    return [UIFont systemFontOfSize:12.0 weight:UIFontWeightRegular];      // 脚注 / 副标题
}
static inline UIFont *FLEXingDSFontCaption(void) {
    return [UIFont systemFontOfSize:11.0 weight:UIFontWeightMedium];       // 小标签
}
static inline UIFont *FLEXingDSFontNumeric(CGFloat size) {
    return [UIFont monospacedDigitSystemFontOfSize:size weight:UIFontWeightSemibold];
}

#pragma mark - 圆角 / 间距 / 动效

static inline CGFloat FLEXingDSRadiusPanel(void)   { return 16.0; } ///< 卡片、弹窗、菜单
static inline CGFloat FLEXingDSRadiusControl(void) { return 10.0; } ///< 按钮等控件
static inline CGFloat FLEXingDSRadiusSmall(void)   { return 8.0; }  ///< 小图标 / 小容器
static inline CGFloat FLEXingDSSpacingInset(void)  { return 16.0; } ///< 内容左右边距基准
static inline CGFloat FLEXingDSHairline(void)      { return 0.5; }  ///< 细分隔线

static inline NSTimeInterval FLEXingDSAnimationPanelPresent(void) { return 0.18; }
static inline NSTimeInterval FLEXingDSAnimationPanelDismiss(void) { return 0.16; }
static inline CGFloat FLEXingDSDimAlpha(void) { return 0.45; }      ///< 弹窗 / 面板遮罩

/// 面板缩放：入场从 1.03 → 1；退场从 1 → 0.97。与 FLEXingNoticePanel 一致。
static inline CGFloat FLEXingDSPanelPresentScale(void) { return 1.03; }
static inline CGFloat FLEXingDSPanelDismissScale(void) { return 0.97; }

#pragma mark - 小工具

/// 生成指定字号 / 粗细的 SF Symbol；名称为空或系统无此符号时返回 nil。
static inline UIImage *FLEXingDSSymbol(NSString *name, CGFloat pointSize, UIImageSymbolWeight weight) {
    if (name.length == 0) return nil;
    UIImageSymbolConfiguration *config =
        [UIImageSymbolConfiguration configurationWithPointSize:pointSize weight:weight];
    return [UIImage systemImageNamed:name withConfiguration:config];
}

#endif /* FLEXING_DESIGN_SYSTEM_H */
