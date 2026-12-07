//
//  FLEXingCIContextGuard.h
//  FLEXingManager
//
//  分享面板「更多」闪退的定点修复（见 .m 顶部说明）。
//  纯 App 侧补丁：不进注入 dylib、不新增编译期依赖。
//

#import <Foundation/Foundation.h>

/// 安装 CIContext 兜底（幂等，可重复调用）。在没有 Metal 设备的进程里
/// 强制 CIContext 走软件渲染，绕开 CI::GLContext 的空指针崩溃。
void FLEXingInstallCIContextGuard(void);

/// 本进程当前能否拿到 Metal 设备（诊断用）。
BOOL FLEXingMetalDeviceUsable(void);
