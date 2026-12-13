//
//  FLEXingTypeEncoding.h
//  FlexPatch — 类型编码解析工具（无 hook 依赖，tweak 与 Manager App 共用）
//

#import <Foundation/Foundation.h>

@class UIColor, UIImage;

NS_ASSUME_NONNULL_BEGIN

/// 方法返回类型分组（方法列表左侧色点 / 漏斗筛选用）。
/// 数值只用于内存展示，不参与持久化；新增分组请追加在末尾。
typedef NS_ENUM(NSInteger, FLEXingReturnGroup) {
    FLEXingReturnGroupUnknown = 0,  // 其它 / 解析不出
    FLEXingReturnGroupBool,         // B c C        → 绿
    FLEXingReturnGroupInteger,      // i l q s I L Q S → 蓝
    FLEXingReturnGroupFloat,        // f d          → 青
    FLEXingReturnGroupObject,       // @            → 紫
    FLEXingReturnGroupVoid,         // v            → 灰
    FLEXingReturnGroupPointer,      // # : * ^      → 橙
    FLEXingReturnGroupStruct,       // { ( [        → 红
};

/// 分组总数（含 Unknown），遍历分组计数时用。
FOUNDATION_EXPORT const NSInteger FLEXingReturnGroupCount;

@interface FLEXingTypeEncoding : NSObject

/// 返回阶段1不支持该签名的原因；支持时返回 nil
+ (nullable NSString *)unsupportedReasonForTypeEncoding:(NSString *)encoding;

/// 返回返回类型的可读描述，如 "(void)方法"
+ (NSString *)readableDescriptionForTypeEncoding:(NSString *)encoding;

// ─── 消息转发兜底（P0）判定 ─────────────────────────────────────────────

/// 阶段1不支持的签名，改走消息转发时还能不能接：nil = 可以；否则返回仍不支持的原因。
/// action 传 FLEXingRuleAction 的数值（支持 Skip / ReturnValue / CallOrigThenOverride / SetArgument）。
/// 只看类型编码，不做类 / selector 层面的安全闸门（那部分在 FLEXingForwardEngine 里）。
+ (nullable NSString *)forwardUnsupportedReasonForTypeEncoding:(nullable NSString *)encoding
                                                        action:(NSInteger)action;

/// 同上，并校验规则值与返回类型是否相容（P1）：
/// · void 返回不能「原方法后改返回值」；
/// · 返回指针 / C 字符串 / SEL / 结构体的方法只能置空（nil / 0）。
/// valueType 传 FLEXingRuleValueType 的数值，传 -1 表示只做结构检查。
+ (nullable NSString *)forwardUnsupportedReasonForTypeEncoding:(nullable NSString *)encoding
                                                        action:(NSInteger)action
                                                     valueType:(NSInteger)valueType
                                                         value:(nullable NSString *)value;

/// 同上，并校验 SetArgument（P2）：argumentIndex 从 1 起（≤0 按 1）；
/// · 参数号必须存在；结构体参数不能改（会写坏调用栈）；
/// · 指针 / C 字符串 / SEL / Block 参数只能改成 nil / 0。
+ (nullable NSString *)forwardUnsupportedReasonForTypeEncoding:(nullable NSString *)encoding
                                                        action:(NSInteger)action
                                                     valueType:(NSInteger)valueType
                                                         value:(nullable NSString *)value
                                                 argumentIndex:(NSInteger)argumentIndex;

/// 规则字面量是否表示「空」：空串 / 0 / nil / null / (FLNULL)，或值类型本身是 Null / Void。
+ (BOOL)literalIsZeroForValueType:(NSInteger)valueType value:(nullable NSString *)value;

/// 把 typeEncoding 切成类型 token（跳过限定符与偏移数字，结构体 / 带引号类名 / block 整段保留）。
/// 第 0 个是返回值，之后依次是 self、_cmd、各参数。
+ (NSArray<NSString *> *)typeTokensForTypeEncoding:(nullable NSString *)encoding;

// ─── 返回类型分组（借鉴 appfix 的方法色点） ─────────────────────────────

/// 按完整 typeEncoding（或单独的返回类型编码）判断返回类型分组。
/// 会先跳过 r n N o O R V 这类类型限定符，所以 "rB"、"Vv" 也能分对。
+ (FLEXingReturnGroup)returnGroupForTypeEncoding:(nullable NSString *)encoding;
/// 分组对应的系统色（适配深浅色）。
+ (UIColor *)colorForReturnGroup:(FLEXingReturnGroup)group;
/// 分组中文名：BOOL / 整数 / 小数 / 对象 / void / 指针·Class·SEL / 结构体 / 其它。
+ (NSString *)titleForReturnGroup:(FLEXingReturnGroup)group;
/// 共享的模板圆点图（circle.fill，AlwaysTemplate），cell 只需改 tintColor。
+ (nullable UIImage *)returnGroupDotImage;
/// 共享的模板星标图（star.circle.fill），用于「可能是关键开关」的方法。
+ (nullable UIImage *)keyMethodDotImage;

// ─── 关键方法提示（FLEX_4 自己的增强：类型 + 命名启发式） ─────────────────

/// 按 selector 命名 + 返回类型判断「可能是关键开关」的方法，返回命中的关键词
/// （例如 "vip"、"ad"），不是则返回 nil。
/// 只对 BOOL / 整数 / 小数返回值生效；void 只对广告类关键词生效（showAd / loadSplashAd）。
/// 纯字符串判断，不触发 +initialize，可在后台线程调用。
+ (nullable NSString *)keyMethodHintForSelector:(nullable NSString *)selector
                                   typeEncoding:(nullable NSString *)encoding;

@end

NS_ASSUME_NONNULL_END
