//
//  FLEXingRuleExporter.h
//  FLEXingManager
//
//  规则导出序列化与压缩：
//  · 导出 JSON 用与落盘相同的紧凑字段（省略与 fromDictionary 缺省值相同的字段），
//    读回值完全一致；不缩进、不转义斜杠，比完整字段 + PrettyPrinted 小约一半。
//  · 可选 gzip 压缩（.json.gz），规则字段与长中文说明高度重复，体积通常只有 1/10 左右。
//

#import <Foundation/Foundation.h>

@class FLEXingRule;

NS_ASSUME_NONNULL_BEGIN

/// 把规则序列化为导出用紧凑 JSON（顶层规则数组，与从文件导入完全兼容）。
/// 空数组失败并返回 nil。
FOUNDATION_EXPORT NSData * _Nullable FLEXingRuleExportJSONData(NSArray<FLEXingRule *> *rules,
                                                               NSError * _Nullable * _Nullable outError);

/// 标准 gzip 压缩（任意解压工具 / gzip 命令可直接解）。失败返回 nil。
FOUNDATION_EXPORT NSData * _Nullable FLEXingGzipCompress(NSData *data);

/// data 是 gzip（1f 8b 开头）则解压，否则原样返回。
/// 解压失败、数据截断或解压结果超过上限时返回 nil（防压缩炸弹）。
FOUNDATION_EXPORT NSData * _Nullable FLEXingGunzipIfNeeded(NSData *data,
                                                           NSError * _Nullable * _Nullable outError);

NS_ASSUME_NONNULL_END
