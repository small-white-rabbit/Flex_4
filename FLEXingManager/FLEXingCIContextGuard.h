//
//  FLEXingCIContextGuard.h
//  FLEXingManager
//
//  分享面板「更多」闪退的定点修复（见 .m 顶部说明）。
//  纯 App 侧补丁：不进注入 dylib、不新增编译期依赖。
//

#import <Foundation/Foundation.h>

/// 安装 CIContext 兜底（幂等，可重复调用）。只在「本进程拿不到 Metal 设备」时生效：
/// ① 接管 +[CIContext _MI_sharedIconCompositorContext] 返回软件渲染上下文，
/// ② 兜底给 -[CIContext initWithOptions:] 补 kCIContextUseSoftwareRenderer。
/// 有 GPU 的进程（普通沙盒 App）行为完全不变。
void FLEXingInstallCIContextGuard(void);

/// 本进程当前能否拿到 Metal 设备（诊断用）。
BOOL FLEXingMetalDeviceUsable(void);
