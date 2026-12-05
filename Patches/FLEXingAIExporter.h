//
//  FLEXingAIExporter.h
//  FlexPatch — ZIP 证据包导出
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingAIExporter : NSObject

/// files 的 key 是包内相对路径，value 是文件内容。使用无压缩 STORE 格式，
/// 无需额外动态库，所有常见解压工具与 AI 附件界面均可读取。
+ (BOOL)writeZipToPath:(NSString *)path files:(NSDictionary<NSString *, NSData *> *)files error:(NSError **)error;

@end

NS_ASSUME_NONNULL_END
