//
//  FLEXingAICaptureIntent.h
//  FlexPatch — AI 分析采集参数（简化版）
//
//  旧版描述卡中的时机 / 参照文案 / 场景 / 区域 / 正反面线索等字段已全部移除，
//  改为「可选描述 + 可选关注类」。关注类可来自当前页面 UI 或按类名搜索添加。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingAICaptureIntent : NSObject <NSCopying>

/// 可选的一句话描述（不再强制填写）。
@property (nonatomic, copy) NSString *freeText;

/// 用户选中的关注类名（广告显示层等）。导出时这些类优先获得完整方法 / 成员元数据。
@property (nonatomic, copy) NSArray<NSString *> *focusClassNames;

/// 是否在 JSON 内嵌入当前窗口截图。默认关闭：截图渲染是额外耗时项。
@property (nonatomic) BOOL screenshot;

/// 文本脱敏（手机号 / 邮箱 / 证件号）。
@property (nonatomic) BOOL privacyRedact;

/// 可选阶段：扫描「哪些类持有广告类对象」（ivar / property / 方法签名三通道）。
/// 默认开启；严格预算且可随时取消，关闭后不产生 runtime.classReferences。
@property (nonatomic) BOOL includeClassReferences;

- (NSDictionary *)dictionaryRepresentation;

/// 始终允许导出：描述与关注类都允许为空（留空即导出完整当前页面）。
- (BOOL)isValid;

@end

NS_ASSUME_NONNULL_END
