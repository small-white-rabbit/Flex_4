//
//  FLEXingAppEnumerator.h
//  FlexPatch
//
//  独立 App（FLEXingManager）使用的应用枚举工具。
//  原位于设置页 bundle，App 内合并设置项后迁移到 Shared。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingAppInfo : NSObject
@property (nonatomic, copy) NSString *displayName;
@property (nonatomic, copy) NSString *bundleIdentifier;
@property (nonatomic, assign, getter=isSystemApplication) BOOL systemApplication;
/// 可执行文件名，用于匹配进程列表中的运行状态（LSApplicationWorkspace 来源可能为空）。
@property (nonatomic, copy, nullable) NSString *executableName;
/// .app 目录路径，用于读取应用图标（LSApplicationWorkspace 来源可能为空）。
@property (nonatomic, copy, nullable) NSString *bundlePath;
/// True for entries that only exist because they were hand-typed in "添加应用"
/// (or are already saved but no longer installed). These can be swipe-deleted.
@property (nonatomic, assign) BOOL userAdded;
@end

/// 列出设备上已安装的应用 bundle。
///
/// 主路径是扫描标准 bundle 目录（不需要额外权限），
/// LSApplicationWorkspace 作为补充，用于扫描不到的 bundle。
@interface FLEXingAppEnumerator : NSObject
+ (NSArray<FLEXingAppInfo *> *)installedApplications;
@end

NS_ASSUME_NONNULL_END
