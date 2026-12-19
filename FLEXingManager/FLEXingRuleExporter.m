//
//  FLEXingRuleExporter.m
//  FLEXingManager
//

#import "FLEXingRuleExporter.h"
#import "../Patches/FLEXingRuleModel.h"
#import <zlib.h>
#import <limits.h>
#import <stdint.h>

/// 解压上限：正常导出的规则 JSON 最多几 MB，128MB 足够并挡住压缩炸弹。
static const NSUInteger kFLEXingGunzipMaxBytes = 128UL * 1024UL * 1024UL;

static NSError *FLEXingExporterError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:@"FLEXingRuleExport"
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

NSData *FLEXingRuleExportJSONData(NSArray<FLEXingRule *> *rules, NSError **outError) {
    if (rules.count == 0) {
        if (outError) *outError = FLEXingExporterError(1, @"所选范围内没有可导出的本地规则。");
        return nil;
    }

    NSMutableArray *dicts = [NSMutableArray arrayWithCapacity:rules.count];
    for (FLEXingRule *rule in rules) {
        // 与落盘共用 compactDictionary：省略默认字段，fromDictionary 读回后值与导出前一致。
        // 字段名保持不变，旧客户端照常能读（缺省值一直是 fromDictionary 的兼容路径）。
        [dicts addObject:[rule compactDictionary]];
    }

    NSError *error = nil;
    // 不缩进、不转义斜杠：导出文件主要给导入端和分享用，实测比 PrettyPrinted 少约 20%。
    NSData *data = [NSJSONSerialization dataWithJSONObject:dicts
                                                   options:NSJSONWritingWithoutEscapingSlashes
                                                     error:&error];
    if (!data && outError) *outError = error ?: FLEXingExporterError(2, @"规则序列化失败。");
    return data;
}

NSData *FLEXingGzipCompress(NSData *data) {
    if (data.length == 0) return nil;

    z_stream stream;
    memset(&stream, 0, sizeof(stream));
    // 15 窗口位 + 16 = gzip 容器（标准 .gz，系统工具可直接解开）。
    if (deflateInit2(&stream, Z_BEST_COMPRESSION, Z_DEFLATED, 15 + 16, 8, Z_DEFAULT_STRATEGY) != Z_OK) {
        return nil;
    }

    stream.next_in = (Bytef *)data.bytes;
    stream.avail_in = (uInt)MIN(data.length, (NSUInteger)UINT_MAX);

    NSMutableData *output = [NSMutableData dataWithLength:64 * 1024];
    int status = Z_OK;
    while (status == Z_OK) {
        if (stream.total_out >= output.length) {
            [output increaseLengthBy:64 * 1024];
        }
        stream.next_out = (Bytef *)output.mutableBytes + stream.total_out;
        stream.avail_out = (uInt)(output.length - stream.total_out);
        status = deflate(&stream, stream.avail_in == 0 ? Z_FINISH : Z_NO_FLUSH);
    }
    deflateEnd(&stream);

    if (status != Z_STREAM_END) return nil;
    output.length = (NSUInteger)stream.total_out;
    return output;
}

NSData *FLEXingGunzipIfNeeded(NSData *data, NSError **outError) {
    if (data.length < 2) return data;
    const uint8_t *magic = (const uint8_t *)data.bytes;
    // 普通 JSON / Flex3 plist：不是 gzip 就原样交给后面的解析链路。
    if (magic[0] != 0x1f || magic[1] != 0x8b) return data;

    z_stream stream;
    memset(&stream, 0, sizeof(stream));
    // 15 + 32：自动识别 gzip / zlib 头。
    if (inflateInit2(&stream, 15 + 32) != Z_OK) {
        if (outError) *outError = FLEXingExporterError(3, @"压缩数据初始化失败。");
        return nil;
    }

    stream.next_in = (Bytef *)data.bytes;
    stream.avail_in = (uInt)MIN(data.length, (NSUInteger)UINT_MAX);

    NSMutableData *output = [NSMutableData dataWithLength:256 * 1024];
    int status = Z_OK;
    while (status == Z_OK) {
        if (stream.total_out >= output.length) {
            if (output.length >= kFLEXingGunzipMaxBytes) {
                inflateEnd(&stream);
                if (outError) *outError = FLEXingExporterError(4, @"解压结果过大，已拒绝。");
                return nil;
            }
            [output increaseLengthBy:256 * 1024];
        }
        stream.next_out = (Bytef *)output.mutableBytes + stream.total_out;
        stream.avail_out = (uInt)(output.length - stream.total_out);
        status = inflate(&stream, Z_NO_FLUSH);
    }
    inflateEnd(&stream);

    if (status != Z_STREAM_END) {
        if (outError) *outError = FLEXingExporterError(5, @"压缩文件损坏或不是有效的 gzip。");
        return nil;
    }
    output.length = (NSUInteger)stream.total_out;
    return output;
}
