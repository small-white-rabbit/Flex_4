//
//  FLEXingPathSearch.h
//  FlexPatch — 通用「跨行 / 层级」搜索匹配
//
//  空格（以及 ">"）分隔的多个词按顺序对应不同层级，语义类似 XPath 的 //a//b//c：
//    输入 "a b"   → 先在上层命中 a，再在其后的层级命中 b
//    输入 "a b c" → 三级依次命中
//  允许跳级（层级不必相邻），但不允许倒序；同一层内的多个词按出现顺序命中。
//  ">" 作为分隔符是为了兼容 ancestorSignature 的 "A>B>C" 路径，可直接粘路径搜索。
//
//  所有 FLEXing 自研搜索框共用这一套语义，避免各页各写一套子串匹配。
//

#import <Foundation/Foundation.h>

@class FLEXingRule;

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingPathSearch : NSObject

/// 把查询切成层级词：空白与 ">" 都是分隔符，自动去空串。
/// 返回空数组表示「不过滤」。
+ (NSArray<NSString *> *)tokensForQuery:(NSString * _Nullable)query;

/// 无有效关键词时返回 YES（不过滤，全部命中）。
+ (BOOL)isEmptyQuery:(NSString * _Nullable)query;

/// 核心：tokens 按输入顺序在 levels 里「只前进不后退」地命中。
/// 例：levels = @[@"FeedContainer", @"UITableView", @"AdCell"]，
///     "feed ad" 命中；"ad feed" 不命中。
+ (BOOL)matchesQuery:(NSString * _Nullable)query levels:(NSArray<NSString *> *)levels;
+ (BOOL)matchesTokens:(NSArray<NSString *> *)tokens levels:(NSArray<NSString *> *)levels;

/// 并列字段兜底：所有词都要在任一层命中，但不要求层级顺序。
/// 用于「多个并列展示字段」这类没有天然层级的候选（如 SDK / 推荐理由 / 分组名）。
+ (BOOL)matchesQueryAnyOrder:(NSString * _Nullable)query levels:(NSArray<NSString *> *)levels;
+ (BOOL)matchesTokensAnyOrder:(NSArray<NSString *> *)tokens levels:(NSArray<NSString *> *)levels;

/// 单行文本退化版，等价于 levels = @[text]。
+ (BOOL)matchesQuery:(NSString * _Nullable)query text:(NSString * _Nullable)text;

/// "A>B>C" → @[@"A", @"B", @"C"]；同时兼容 "/" 分隔的展示型路径。
+ (NSArray<NSString *> *)levelsFromPath:(NSString * _Nullable)path;

/// 规则的层级：window → 祖先链各级 → 类 → 方法 → 名称 / 备注 / 值 / 动作 / bundleID。
/// 这样 "feed table" 就能表达「祖先含 feed、下一层含 table」的视图树关系。
+ (NSArray<NSString *> *)levelsForRule:(FLEXingRule *)rule appName:(NSString * _Nullable)appName;

@end

NS_ASSUME_NONNULL_END
