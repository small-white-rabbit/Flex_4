//
//  FLEXingAdDiagnostics.h
//  FlexPatch — 识别自诊断（小包）
//
//  为什么要有它：AI 分析包是「逆向用」的完整树（几十万类、几十 MB），
//  每次广告漏了都导出一次，成本高、也没必要。真正需要回答的通常只有三件事：
//    1) 这次到底有几个视图被当成广告处理了、是哪几个类？
//    2) 数据出口有没有被接管、剔掉了多少条、什么类被判成广告？
//    3) 有没有「明显是广告但判据没覆盖」的线索（被规则藏掉、名字却不带 ad token 的类）？
//  这份报告只装判定证据，几 KB 到几十 KB，异常时还会自己落盘，用户一键导出即可。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 症状类别。
extern NSString * const FLEXingAdDiagnosticsKindUncategorizedAd;  // 被隐藏/藏掉，但类名不含广告语义
extern NSString * const FLEXingAdDiagnosticsKindViewHidden;        // 兜底隐藏命中的视图类
extern NSString * const FLEXingAdDiagnosticsKindOutletMiss;        // 数据出口接管了但一条没剔

@interface FLEXingAdDiagnostics : NSObject

+ (instancetype)sharedRecorder;

/// 记录一条症状。同 kind + summary 只保留一条，次数累加（自动限制总条数）。
/// 任意线程可调用，内部加锁，不做磁盘 IO。
+ (void)noteKind:(NSString *)kind
         summary:(NSString *)summary
          detail:(NSDictionary<NSString *, id> * _Nullable)detail;

/// 同一个类只记一条（首次出现时记祖先链），用于「类是广告 / 但词表没覆盖」的线索。
+ (void)noteClassOnce:(NSString *)kind
            className:(NSString *)className
                extra:(NSDictionary<NSString *, id> * _Nullable)extra;

/// 生成报告字典（只含判定证据，不含完整视图树）。
+ (NSDictionary<NSString *, id> *)reportForBundle:(NSString *)bundleIdentifier;

/// 把报告写成 JSON 文件（Documents 目录），返回路径；失败返回 nil。
+ (NSString *)writeReportForBundle:(NSString *)bundleIdentifier;

/// 文件路径（不写入，只算名字）。
+ (NSString *)reportPathForBundle:(NSString *)bundleIdentifier;

@end

/// FLEX 全局菜单里的「识别诊断」页：预览报告 + 一键分享。
@interface FLEXingAdDiagnosticsViewController : UIViewController
- (instancetype)initForCurrentBundle;
@end

NS_ASSUME_NONNULL_END
