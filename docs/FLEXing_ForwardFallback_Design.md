# FLEX_4 · L1 消息转发兜底 Hook 设计（v0.4，2026-12-13 · P0 + P1 + P2 已实施，待编译验证）

> 目标：让 `FLEXingUnitEngine` 装得上现在被「阶段1签名白名单」拒绝的方法，
> 同时**不改变任何已有规则的执行路径**、不改规则持久化格式。
> 参考：appfix 1.2.21 `AFXGuardForward`（逆向结论见同目录报告 §3 P1-1）。

---

## 1. 现状与缺口

`FLEXingTypeEncoding +unsupportedReasonForTypeEncoding:` 目前拒绝：

| 类别 | 现在 | 兜底后 |
|---|---|---|
| 用户参数 > 2 个 | 拒绝 | ✅ 支持 |
| 指针参数 `^` | 拒绝 | ✅ 支持（原样透传；改参数只允许置 nil/0） |
| 结构体参数 `{` | 拒绝 | ✅ 支持（原样透传；**不允许改**） |
| 数组参数 `[`、变参 `?`、long double `D` | 拒绝 | ❌ 仍拒绝 |
| 指针返回 `^` / `*` | 拒绝 | ✅ 仅「跳过 / 返回 nil」 |
| 非 CGRect 结构体返回 | 拒绝 | ✅ 仅「跳过（整块置零）」 |
| 联合体 / 位域返回 | 拒绝 | ❌ 仍拒绝 |

typed IMP（`imp_implementationWithBlock` 按签名分派）本身没问题，问题是组合爆炸：每多一种参数形态就要多写一组 block。转发路径用 `NSInvocation` 统一处理任意参数，代价是慢一个数量级。

## 2. 总原则

1. **typed 优先，转发兜底**：签名在阶段1白名单内 → 走现有路径，一行不改；只有被拒绝且属于「可转发」集合时才走转发。
2. **默认关闭**：AppConfig 新增 `ForwardFallbackEnabled`（按 App，默认 NO）。打开后才尝试兜底，便于灰度和出问题时一键回退。
3. **不改 FLEXingRule 持久化**：不加字段。是否走转发由安装时运行时判定，只体现在 `installStatus = @"installedForward"`。
4. **所有 IMP 替换经 `FLEXingHookRegistry`**：owner = `unit-forward:<ruleUUID>`，与 PlaceholderHealer / FeedAdDataFilter 等模块共用仲裁。
5. **只接管 App 自己镜像里的类**（`class_getImageName` 在 `mainBundle.bundlePath` 下，含内嵌 framework）。系统类一律不接管（见 §6 风险 R1/R2）。

## 3. 机制

### 3.1 安装（每条规则）

```
installRule:
  ├─ typed 可装 → 现有逻辑（不变）
  └─ unsupported 且 forwardable 且 ForwardFallbackEnabled
       ├─ 安全闸门（§5）任一不过 → installStatus = "不支持：<原因>"，返回 UnsupportedSignature
       ├─ origIMP = method_getImplementation(m)
       ├─ origIMP == forwardIMP → 拒绝（「方法本来就走消息转发，不接管」：Aspects/JSPatch/RAC 等已占用）
       ├─ backupSEL = "flexing_fwd_orig_" + sel（可读、可在 FLEX 里搜到）
       │    class_addMethod(cls, backupSEL, origIMP, types)；已存在则 method_setImplementation 刷新
       ├─ FLEXingForwardEnsureClassTakenOver(cls / metaclass)   // 每类一次，见 3.2
       ├─ 登记 FLEXingForwardRecord（按 class+sel+isClassMethod）
       └─ FLEXingHookRegistryInstall(m, cls, sel, isCls, owner, forwardIMP)
```

`forwardIMP` 获取：`class_getMethodImplementation(cls, @selector(flexing_forward_probe_doesNotExist))`，不直接链接私有符号 `_objc_msgForward`（appfix 同款做法）。arm64 没有 `_stret` 变体，结构体返回同样走这一个入口。

### 3.2 接管 forwardInvocation:（每个类一次，永不撤销）

```objc
static void FLEXingForwardInvocation(id self, SEL _cmd, NSInvocation *inv) {
    FLEXingForwardRecord *rec = FLEXingForwardLookup(object_getClass(self), inv.selector);
    if (!rec || rec.disabled) {
        // 不是我们的：交给接管前的 forwardInvocation:（没有就走 NSObject 默认 → doesNotRecognizeSelector:）
        FLEXingForwardCallPrevious(self, _cmd, inv);
        return;
    }
    FLEXingForwardHandle(rec, self, inv);
}
```

- **查找要沿 superclass 链向上**：子类实例调用父类被 hook 的方法、KVO 动态子类（`NSKVONotifying_*`）的 isa 都不是登记类。
- 接管前的 `forwardInvocation:` IMP 按类保存；我们的实现注册到**该类自身**（`class_addMethod`，已有则 `method_setImplementation`），不碰 NSObject。
- 卸载规则时**只删 record、还原方法 IMP**，`forwardInvocation:` 接管保留——没有 record 时它就是透传，撤掉反而有并发窗口（另一线程正停在转发途中）。

### 3.3 FLEXingForwardHandle（按动作）

| 动作 | 行为 |
|---|---|
| Skip | 不调用原实现；返回值缓冲区按 `methodReturnLength` 置零 |
| ReturnValue | 不调用原实现；按返回类型写入规则值（只允许阶段1已支持的返回类型；指针/结构体只允许 nil/0） |
| CallOrigThenOverride | `inv.selector = backupSEL; [inv invoke];` 再覆盖返回值 |
| SetArgument | 按 `rule.argumentIndex` 改参数后调用原实现；对象 / BOOL / 整数 / 小数可改，指针只允许 nil，结构体禁止 |
| 其它（FilterAdItems / AutoClean / SkipAdInsertion / InvokeAdFinish） | **不走转发**，这些动作都有专用签名，维持现状 |

条件拦截（`conditionKeyPath`）：沿用 `FLEXingEvaluateRuleCondition(keyPath, expected, self, arg1)`，arg1 取第一个对象参数；不满足条件 → 直接调用 backupSEL 原实现。

原实现抛出的 ObjC 异常**原样向上抛**（不吞，和不 hook 时行为一致）；只在我们自己的取值 / 写值代码外包 `@try`，出错计入 §5.3 熔断计数。

## 4. 代码落点

| 文件 | 改动 |
|---|---|
| `Patches/FLEXingForwardEngine.h/.m`（新） | record 表（`os_unfair_lock`）、forwardIMP 探测、类接管、Handle、熔断、自检；**只加进 tweak 的 FILES**，Manager 不编译 |
| `Patches/FLEXingTypeEncoding.h/.m` | `+forwardUnsupportedReasonForTypeEncoding:action:`：返回转发路径下仍不支持的原因；nil = 可兜底 |
| `Patches/FLEXingUnitEngine.m` | `installRule:` 签名检查分支：typed 不支持 → 询问 ForwardEngine；`uninstallRule:` / `uninstallAllRules` 对转发记录调用 `FLEXingForwardEngineUninstall` |
| `Patches/FLEXingRuleModel.m` | 显示文案 `installedForward` → 「已安装（消息转发兜底，较慢）」 |
| `Shared/FLEXingAppConfig.h/.m` | `ForwardFallbackEnabled` 按 App 开关 |
| `Patches/FLEXingMethodPickerController.m` | 签名不支持但可兜底的方法：标签从红色「⚠ 签名暂不支持」改为黄色「⚑ 需转发兜底」，不再弹「阶段1不支持」警告 |
| `FLEXingManager/FLEXingAppSettingsViewController.m` | 应用设置页加开关 + 说明 |
| 命中统计 | 转发 record 也有 `FLEXingUnitIMPHolder`，`hitSnapshot` 合并，HitReporter / 管理 App 无需改 |

## 5. 安全闸门

### 5.1 安装前拒绝（任一命中即不装，状态里写原因）

- 类不在 App 自己的镜像里（系统 / 第三方系统库）
- `NSProxy` 子类、类重写了 `methodSignatureForSelector:` 且不是 NSObject 默认实现
- 方法 IMP 已经是 forwardIMP（其他转发框架占用）
- 类的 `forwardInvocation:` 已被已知框架替换：IMP 所在镜像不是 libobjc/CoreFoundation/Foundation 且不是本 App 镜像
- **疑似变参**：selector 含 `WithFormat:` / `arguments:` / `format:`，或以 `...` 结尾（`method_getTypeEncoding` 看不出变参，转发会丢参数）
- **高频黑名单**：`layoutSubviews` `drawRect:` `hitTest:withEvent:` `pointInside:withEvent:` `scrollViewDidScroll:` `tableView:cellForRowAtIndexPath:` `collectionView:cellForItemAtIndexPath:` `observeValueForKeyPath:…` `respondsToSelector:` `isKindOfClass:` `class` `description` `hash` `isEqual:` `retain` `release` `dealloc` `.cxx_destruct`，以及 `set*` 前缀且只有 1 个参数的属性 setter（多为高频）
- 参数 / 返回中有 `[` `?` `D` `b` `(` 编码

### 5.2 运行期频率熔断（借鉴 appfix「连续出错自动停用」）

- 每条转发 record 1 秒滑动窗口计数；**> 2000 次/秒** 连续 2 个窗口 → `rec.disabled = YES`，经 Registry 还原 IMP，状态写「已自动停用：调用过于频繁（%ld 次/秒）」。
- 已停用的规则本次运行不再自动重装，热重载 / 下次冷启动重试。

### 5.3 运行期错误熔断

- 我们自己的取值 / 写值代码连续出错 5 次 → 同样自动停用，状态「已自动停用：连续出错 5 次（最后一次：…）」。

## 6. 风险清单

| # | 风险 | 后果 | 应对 |
|---|---|---|---|
| R1 | 变参方法被转发 | 参数丢失 / 崩溃 | §5.1 selector 黑名单 + 仅 App 自有类；自检覆盖 |
| R2 | 系统类 / 系统框架内部依赖 forwarding（UIKit 私有代理、NSProxy） | 系统行为异常 | 只接管 App 镜像类；拒绝 NSProxy、自定义 methodSignatureForSelector: |
| R3 | 与 Aspects / JSPatch / RAC / 其他 tweak 的转发框架冲突 | 双重接管、无限递归 | 方法已是 forwardIMP 拒绝；forwardInvocation: 已被外部替换拒绝；我们的实现找不到 record 时调用接管前的 IMP |
| R4 | 高频方法变慢（NSInvocation ≈ 微秒级 + 分配） | 掉帧、发热 | 高频黑名单 + 频率熔断；界面上标「较慢」 |
| R5 | 子类 / KVO 子类调用找不到 record | 落到 doesNotRecognizeSelector: 崩溃 | 查找沿 superclass 链；自检覆盖 KVO 场景 |
| R6 | 卸载时另一线程正在转发 | 用到已释放 record | record 只标 disabled、延迟释放（保留到进程结束）；forwardInvocation: 接管不撤销 |
| R7 | backupSEL 与 App 已有方法重名 | 调错实现 | 前缀 `flexing_fwd_orig_`；class_addMethod 失败且现有 IMP 不是我们记录的 origIMP 时拒绝安装 |
| R8 | 热重载反复装卸 | backup 方法 IMP 过期 | 每次安装用当前 origIMP 刷新 backup；Registry 保证还原顺序 |
| R9 | 结构体返回写回尺寸错误 | 栈破坏 | 只允许置零：`methodReturnLength` 大小的 calloc 缓冲区 `setReturnValue:` |
| R10 | 改指针参数 | 野指针 | 指针参数只允许 nil；结构体参数禁止改 |
| R11 | 类方法（元类）接管 | 与实例方法记录混淆 | record key 带 isClassMethod；元类单独接管 `+forwardInvocation:` |
| R12 | Swift 类 | 纯 Swift 方法不在 ObjC 运行时 | 只处理运行时能取到 Method 的（`@objc dynamic`），与现状一致 |

## 7. 自检（不依赖任何第三方 App）

注入侧新增「转发引擎自检」（设置 → 数据与诊断，DEBUG 和正式包都有，只在用户点击时跑）：

1. `objc_allocateClassPair` 运行时造一个 `FLEXingForwardSelfTest` 类，`class_addMethod` 加入以下签名的方法（IMP 记录调用参数）：
   - `-(BOOL)a:(id)x b:(id)y c:(id)z`（3 个对象参数）
   - `-(NSInteger)rect:(CGRect)r flag:(BOOL)f`（结构体参数）
   - `-(void)ptr:(int *)p count:(NSInteger)n`（指针参数）
   - `-(void *)rawPointer`（指针返回）
   - `-(CGAffineTransform)transform`（非 CGRect 结构体返回）
   - `+(double)classScale:(id)a :(id)b :(id)c`（类方法）
2. 对每个方法依次装 Skip / ReturnValue / CallOrigThenOverride / SetArgument 规则（内存规则，不落盘），调用并断言返回值、参数、原实现是否被调用。
3. 造子类、对实例 `addObserver:forKeyPath:` 产生 KVO 子类，再调用一次，验证 R5。
4. 卸载后再调用，验证原实现恢复、forwardInvocation: 透传。
5. 输出逐项 PASS/FAIL 文本，可复制。

## 8. 分期

| 期 | 内容 | 验收 |
|---|---|---|
| P0 | ForwardEngine 骨架 + 安全闸门 + 自检；`installRule:` 接入但只开放 Skip | 自检全 PASS；开关关闭时行为与现在完全一致 |
| P1 | ReturnValue / CallOrigThenOverride；频率 / 错误熔断；状态文案；Picker「需转发兜底」标签 | 真机 3 个 App 各挑 5 个多参数方法验证 |
| P2 | SetArgument（任意参数号）；条件拦截 | 自检 + 真机 |
| P3（可选） | 多条件命中（self 属性 / 参数 #N，>/< 比较），需要规则模型加字段，单独评审 | — |

## 9. 待你确认

已确认（2026-12-13）：
1. **按 App 开关，默认关闭**，没有全局总开关。
2. **SpringBoard / 系统 App 先不放开**：只接管 App 自有镜像的类。
3. 熔断阈值暂定 2000 次/秒 × 连续 2 个窗口，P1 真机数据回来再调。
4. 自检入口放 **FLEX 全局菜单「FlexPatch — 转发引擎自检」**（转发必须在注入进程里验证）。

## 10. P0 实施记录

| 文件 | 内容 |
|---|---|
| `Patches/FLEXingForwardEngine.h/.m`（新，仅 tweak） | `_objc_msgForward` 探测；每类一次接管 `forwardInvocation:`（永不撤销，查不到记录交还原实现）；记录表 `os_unfair_lock`、沿 superclass 链查找（子类 / KVO 子类）；卸载只标停用不删除；`FLEXingForwardGateReason` 安全闸门（App 镜像、NSProxy、非 NSObject 根类、自定义 methodSignatureForSelector: / forwardInvocation:、变参、高频黑名单、setter）；Skip = 返回值按 `methodReturnLength` 整块置零；频率熔断（异步经 HookRegistry 还原 + 回调改状态）；停用后的残余调用经 `-invokeUsingIMP:` 走回原实现（_cmd 不变），不可用时退回备份 selector `flexing_fwd_orig_<sel>`；自检 + 自检页面 |
| `Patches/FLEXingTypeEncoding.h/.m` | `typeTokensForTypeEncoding:`（限定符 / 偏移 / `@"Cls"` / `@?` / `^type` / 嵌套结构体）；`forwardUnsupportedReasonForTypeEncoding:action:` |
| `Patches/FLEXingUnitEngine.m` | `installRule:`：阶段1不支持 → 开关开 + 可转发 + Skip + 无条件拦截才走转发，状态 `installedForward`；否则状态里写清「可在应用设置开启」或「转发也接不了：原因」。`uninstallRule:` / `uninstallAllRules` 对转发记录走转发引擎卸载 |
| `Shared/FLEXingAppConfig.h/.m` | `ForwardFallbackEnabled`（按 App，默认 NO） |
| `FLEXingManager/FLEXingAppSettingsViewController.m` | 「Hook 与加载」第 7 行「消息转发兜底（实验）」开关，开启前二次确认 |
| `Patches/FLEXingRuleBridge.m` | 注册 FLEX 全局菜单「FlexPatch — 转发引擎自检」 |
| `Patches/FLEXingMethodPickerController.m` | 可转发的签名标黄色「⚑ 需转发兜底（仅跳过）」，不可转发仍是红色「⚠」 |
| `Patches/FLEXingRuleModel.m` | `installedForward` → 「已安装（消息转发兜底，较慢）」 |
| `Makefile` | tweak FILES 加 `Patches/FLEXingForwardEngine.m`（Manager 不加） |

**与设计稿的差异**
- 安装期所有类查询改用 `class_copyMethodList` 逐级查 IMP，不用 `class_getMethodImplementation`：后者会触发目标类 `+initialize`，而规则可能在后台队列安装（MEMORY §8）。
- 错误熔断（连续出错 5 次）推迟到 P1：P0 只有 Skip，引擎自己没有会出错的取值 / 写值代码。
- 子类自己重写了 `forwardInvocation:` 的情况安装期无法枚举，记为已知风险（命中时会进到子类实现）。

**自检覆盖**：3 个对象参数、CGRect 参数、指针参数、指针返回、CGAffineTransform 返回（arm64）、类方法 3 参数、子类实例、KVO 子类、卸载后恢复、未登记方法行为不变、闸门（高频 / setter / 变参 / 非 App 镜像）。频率熔断不在自检里。

**P0 验收步骤**
1. `make package` 两个 target 都编译通过。
2. 开关关着：现有规则行为、状态文案与之前一致（签名不支持的会多一句「可在应用设置里开启…」）。
3. 任一 App 的 FLEX 菜单 → 「FlexPatch — 转发引擎自检」→ 运行，全部 ✅。
4. 对该 App 开启开关 → 选一个 3 参数的 BOOL 方法建「跳过」规则 → 重启 App → 管理 App 规则列表显示「已安装（消息转发兜底，较慢）」，触发后命中数增加。

## 11. P1 实施记录

| 文件 | 内容 |
|---|---|
| `Patches/FLEXingForwardEngine.h/.m` | 新增动作 `ReturnValue`、`CallOrigThenOverride`；`Install` 增加 `valueType / value` 参数，安装期一次性解析规则值（对象由记录强持有，保证返回后仍有效）；写回按返回类型逐个宽度写入 `methodReturnLength` 大小的清零缓冲区，宽度不符拒写；**出错熔断**：写回连续失败 5 次自动停用（失败那次返回值整块置零）；原实现自己抛的异常照常上抛不计数；闸门新增 **alloc / new / copy / mutableCopy / init 方法族不接管**（返回值 +1 所有权、init 消耗 self，转发会让引用计数错位）；安装时按**运行时真实签名**再做一次类型 / 值校验；诊断显示动作名 |
| `Patches/FLEXingTypeEncoding.h/.m` | `forwardUnsupportedReasonForTypeEncoding:action:valueType:value:`：void 方法不能「调用后覆盖」；返回指针 / C 字符串 / SEL / 结构体只允许 nil / 0 |
| `Patches/FLEXingUnitEngine.m` | 动作映射 Skip / ReturnValue / CallOrigThenOverride；**typed 引擎从未实现「调用后覆盖」（以前一律报 Hook 失败）**，现在开关开着时交给转发，关着时状态改为「不支持：普通 Hook 不支持「原方法后改返回值」（可在应用设置里开启…）」 |
| `FLEXingManager/*` | 开关说明与确认弹窗更新；「已自动停用：…」显示红色 |
| `Patches/FLEXingMethodPickerController.m` | 标签改为「⚑ 需转发兜底（较慢）」 |

**取值口径（与 typed 引擎一致）**：对象只认非空字符串，其余 nil；Class 只认 Class 类型（`FLEXingRuleClassFromLiteral`）；`B` / `c` 按 BOOL（Boolean 用 boolValue，其它看 yes/true 或非零）；整数 `longLongValue`、小数 `doubleValue`，Boolean 值写到数值返回时按 1 / 0。

**自检新增**：对象返回改返回值（"patched"、原实现不调用）、对象返回调用后覆盖（原实现执行 + 返回 "after"）、CGRect 参数透传 + 调用后覆盖整数、类方法改返回值小数、BOOL 改返回值、结构体返回调用后置零（arm64）、值校验拒绝（void 调用后覆盖 / 指针返回填非零）、init 族闸门。

**P1 验收步骤**
1. 编译通过；FLEX 菜单自检全部 ✅。
2. 选一个 3 参数、返回 BOOL 的会员判断方法，建「覆盖返回值 = YES」规则，重启 App → 状态「已安装（消息转发兜底，较慢）」，功能生效。
3. 选一个返回对象的多参数方法，建「调用后覆盖 = 字符串」规则 → 原逻辑照跑，返回值被改。
4. 把开关关掉重启 → 两条规则都回到「不支持：…（可在应用设置里开启…）」，App 行为恢复原样。

**P2 待做**：SetArgument（任意参数号；对象 / BOOL / 整数 / 小数可改，指针只允许 nil，结构体禁止）、条件拦截在转发路径上的支持。

## 12. P2 实施记录

| 文件 | 内容 |
|---|---|
| `Patches/FLEXingForwardEngine.h/.m` | 新动作 `SetArgument`；`Install` 增加 `argumentIndex`、`conditionHandler`；安装期按参数真实类型编码好字节并与 `NSGetSizeAndAlignment` 核对宽度，不符拒装；运行期 `setArgument:atIndex:` 后调用原实现、返回原实现的返回值；对象参数沿用 typed 口径（非空且非 nil / (FLNULL) 都按字符串传，记录强持有）；Block 参数强制 nil；**条件拦截**：不满足 → 原样调用原实现、不计命中；条件求值抛异常按不满足处理；第 1 个参数是对象时才交给条件（与 typed 一致）；出错计数抽成 `FLEXingFwdNoteOutcome`，返回值写回与改参数共用 |
| `Patches/FLEXingTypeEncoding.h/.m` | `…argumentIndex:` 重载：参数号必须存在、结构体参数禁止、指针 / C 字符串 / SEL / Block 只允许 nil / 0；返回值置空检查只对「改返回值 / 调用后覆盖」生效；`literalIsZeroForValueType:value:` |
| `Patches/FLEXingUnitEngine.m` | 安装逻辑抽成 `-_installForwardLockedForRule:…`；资格判断抽成 `FLEXingForwardIneligibleReason` / `FLEXingForwardHint`；**typed 拼不出 IMP 时也兜底**（以前直接报 Hook 失败：改参数只支持 1~2 个 BOOL / 对象参数、条件只支持 0~1 个对象参数）；条件拦截复用 `FLEXingEvaluateRuleCondition`；Class / CGRect + 条件在转发可接时放行 |
| `FLEXingManager/FLEXingAppSettingsViewController.m` | 开关说明与确认弹窗更新 |

**自检新增**：改对象参数 #2 / #3 = nil、CGRect 方法改 BOOL 参数 #2（结构体参数透传）、指针方法改整数参数 #2、指针参数改 nil（原实现照常执行）、拒绝场景（结构体参数、参数号越界、指针参数填非零）、条件拦截满足 / 不满足 / 条件抛异常。

**行为变化（开关打开时）**：以前状态是「Hook 失败」的两类规则现在会走转发：① 改参数但参数是整数 / 小数 / 超过 2 个；② 带条件且参数多于 1 个或第 1 个不是对象。开关关闭时状态变成带原因的「Hook 失败：普通 Hook 拼不出这种参数 / 条件组合（可在应用设置里开启…）」，执行行为不变。

**P2 验收步骤**
1. 编译通过；自检全部 ✅。
2. 选一个 3 参数方法建「改参数 #3 = YES / 某字符串」规则 → 状态「已安装（消息转发兜底，较慢）」，效果符合预期。
3. 给一条转发规则加条件（如 `isAd`）→ 只在条件满足的调用上生效，其它调用行为不变、不计命中。
4. 关掉开关重启 → 相关规则回到带原因的不支持 / Hook 失败，App 恢复原样。

**之后可选（P3）**：多条件命中（self 属性 / 参数 #N、大于小于比较）需要规则模型加字段，影响订阅 / AI 规则兼容，单独评审。
