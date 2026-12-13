# FLEX_4 · 多条件命中设计（P3 草案 v0.1，2026-12-13）

> 目标：一条 L1 规则可以带多条命中条件，条件可以看 **self 的属性**，也可以看 **第 N 个参数本身或它的属性**，比较方式支持 **等于 / 不等于 / 包含 / 开头 / 结尾 / 大于 / 小于 / 为真 / 为假 / 为空 / 非空 / 类型是**。
> 参考：appfix 1.2.21 `AFXRuleCondition` / `AFXForwardCondition`（subject、argumentIndex、keyPath、comparison、value + 中文校验文案）。
> **本文只是设计，代码还没动。**

---

## 1. 现状与约束（读源码确认）

| 事实 | 位置 | 对设计的影响 |
|---|---|---|
| 条件只有两个字符串字段 `conditionKeyPath` / `conditionValue` | `FLEXingRuleModel.h:237-239` | 新能力必须加字段 |
| 求值：先对 self 做 KVC，取不到再对第 1 个对象参数做；期望值为空 = 要求为真，yes/no/nil 特判，其余按字符串相等 | `FLEXingUnitEngine.m` `FLEXingEvaluateRuleCondition` | 旧语义要原样保留，作为「自动」主体 |
| **`fromDictionary` 遇到 `schemaVersion > 1` 直接丢弃整条规则** | `FLEXingRuleModel.m:160-164` | **不能升 schemaVersion**：否则旧版管理 App / 旧版注入插件 / 订阅里的旧客户端会把规则整条丢掉 |
| **`toDictionary` 按白名单逐字段输出**，未知字段读进来后再保存就丢了 | `FLEXingRuleModel.m:240-296` | 旧版本编辑并保存一次，新字段就没了，要保证这种情况下**规则变成不生效**，不能变成**无条件生效** |
| typed 条件包装只支持 0~1 个参数、第 1 个参数必须是对象、返回值 void / id / BOOL / 整型 | `_conditionalIMPForActionIMP:` | 看第 2 个以后参数、看非对象参数的条件必须走转发 |
| 转发引擎已有 `conditionHandler(self, firstArgument)` | P2 | 需要扩展成能拿到全部参数 |
| 去重键只到 `类.selector`，不含条件 | `deduplicationKey` | 同一个方法目前只能有一条规则（见 §9 待确认） |
| AI 规则有字段白名单（含 `conditionKeyPath/conditionValue`） | `FLEXingAIRuleSpec.m:224-231`、`FLEXingAIRuleValidator.m:193、312` | 要把新字段加进白名单和规范说明 |
| 搜索索引收录 `conditionKeyPath` | `FLEXingPathSearch.m:150` | 新条件的 keyPath 也要收录 |
| 视图层 L2 / L3 规则不使用条件 | `FLEXingViewEngine.m` 无引用 | P3 只覆盖 L1 |

## 2. 数据模型

### 2.1 新字段（schemaVersion 保持 1）

```objc
typedef NS_ENUM(NSInteger, FLEXingConditionSubject) {
    FLEXingConditionSubjectAuto = 0,      // 旧语义：self 取不到再取第 1 个对象参数
    FLEXingConditionSubjectSelf,          // self（类方法时是类对象）
    FLEXingConditionSubjectArgument,      // 第 argumentIndex 个参数（从 1 起）
};

typedef NS_ENUM(NSInteger, FLEXingConditionComparison) {
    FLEXingConditionCompareTruthy = 0,    // 为真（旧规则 value 为空 / yes / true）
    FLEXingConditionCompareFalsy,         // 为假（旧规则 no / false）
    FLEXingConditionCompareEquals,        // 等于（字符串比较；两边都是数字时按数值）
    FLEXingConditionCompareNotEquals,
    FLEXingConditionCompareContains,      // 包含（不区分大小写）
    FLEXingConditionCompareHasPrefix,
    FLEXingConditionCompareHasSuffix,
    FLEXingConditionCompareGreater,       // 只比数字
    FLEXingConditionCompareGreaterOrEqual,
    FLEXingConditionCompareLess,
    FLEXingConditionCompareLessOrEqual,
    FLEXingConditionCompareIsNil,         // 为空（nil / NSNull）
    FLEXingConditionCompareNotNil,
    FLEXingConditionCompareKindOfClass,   // 类型是（isKindOfClass:，value 填类名）
};

@interface FLEXingRuleCondition : NSObject <NSCopying>
@property (nonatomic) FLEXingConditionSubject subject;
@property (nonatomic) NSInteger argumentIndex;          // subject = Argument 时有效，从 1 起
@property (nonatomic, copy, nullable) NSString *keyPath; // 空 = 直接比主体本身（参数常用）
@property (nonatomic) FLEXingConditionComparison comparison;
@property (nonatomic, copy, nullable) NSString *value;
- (nullable NSString *)validationErrorForTypeEncoding:(nullable NSString *)encoding;
- (NSString *)summaryText;                               // 「参数 #2 包含 “vip”」
+ (nullable instancetype)fromDictionary:(NSDictionary *)dict;
- (NSDictionary *)toDictionary;
@end

// FLEXingRule 新增
@property (nonatomic, copy, nullable) NSArray<FLEXingRuleCondition *> *conditions;
@property (nonatomic) BOOL conditionsMatchAny;          // NO = 全部满足（默认），YES = 任一满足
```

JSON 形如：

```json
"conditions": [
  {"subject": 1, "keyPath": "isAd", "cmp": 0},
  {"subject": 2, "index": 2, "cmp": 4, "value": "vip"}
],
"conditionsMatchAny": false
```

### 2.2 与旧字段的读写规则（核心）

**读取**（`fromDictionary`）：
- 有 `conditions` → 用它；忽略旧字段（旧字段此时只是降级哨兵，见下）。
- 只有旧字段 → 合成一条 `{subject: Auto, keyPath: conditionKeyPath, cmp: 由 conditionValue 推出}`：
  空 / yes / true → Truthy；no / false / nil / null → Falsy；其他 → Equals(value)。
  **语义与 `FLEXingEvaluateRuleCondition` 逐字一致**。

**写入**（`toDictionary`）：
- 条件能**无损表示成旧格式**（只有 1 条、主体是 Auto、比较是 Truthy / Falsy / Equals）→ **只写旧字段**，不写 `conditions`。老客户端完全兼容。
- 否则 → 写 `conditions`，并把旧字段写成**降级哨兵**：
  `conditionKeyPath = "__flexing_requires_conditions_v2__"`，`conditionValue` 不写。

**降级哨兵为什么安全**：旧版本读不懂 `conditions`，只会看旧字段。对 self 做 KVC 取 `__flexing_requires_conditions_v2__` 会抛异常 → 旧求值函数返回「不命中」→ 调用原实现。旧 typed 包装拼不出时则直接「Hook 失败」不装。两种情况都是**规则不生效**，绝不会变成无条件生效。
旧版管理 App 编辑保存后 `conditions` 会丢，但哨兵还在，规则仍然不生效；新版里显示「条件数据在旧版本里被丢失，请重新设置条件」。

## 3. 求值

### 3.1 统一入口

```objc
/// argumentAt(i)：返回第 i 个参数装箱后的值（对象原样；BOOL / 整数 / 小数 → NSNumber；
/// 指针 / SEL / C 字符串 → NSValue；结构体 → 不支持，安装期就拒绝）。i 越界返回 nil。
BOOL FLEXingEvaluateConditions(NSArray<FLEXingRuleCondition *> *conditions, BOOL matchAny,
                               id self, id _Nullable (^argumentAt)(NSUInteger index));
```

- 取值：`subject` 定对象，`keyPath` 非空时再做 `valueForKeyPath:`（`@try`，异常 = 这一条不满足）。
- Auto 主体完全复用旧逻辑（self 抛异常再试第 1 个对象参数）。
- 比较：
  - 数值比较（> ≥ < ≤）：两边都要能转成数字（NSNumber，或能完整解析的字符串），否则这一条不满足。
  - Equals / NotEquals：两边都是数字时按数值比，否则转字符串精确比（与旧口径一致）。
  - Contains / Prefix / Suffix：转字符串，不区分大小写。
  - KindOfClass：`NSClassFromString(value)` 找不到类时这一条不满足。
- 全部满足 / 任一满足；短路求值。**任何异常按不满足处理**，走原实现（和 P2 一致）。

### 3.2 走哪条路径

| 条件里用到的主体 | typed 路径 | 转发路径 |
|---|---|---|
| 只有 self / Auto，且 Auto 只会回退到第 1 个对象参数 | ✅ 现有包装改调 `FLEXingEvaluateConditions` | ✅ |
| 第 1 个参数且它是对象 | ✅ | ✅ |
| 第 2 个以后的参数，或非对象参数 | ❌ | ✅（`argumentAt` 从 NSInvocation 取） |

typed 包装拼不出时，按 P2 已有逻辑：开了「消息转发兜底」就走转发，没开就在状态里写明原因并提示开启。

转发引擎接口改动：`conditionHandler` 签名从 `(self, firstArgument)` 改成 `(self, argumentAt)`；`argumentAt` 在 `forwardInvocation:` 里按 `getArgument:atIndex:` + 类型字符装箱，懒取（只取用到的参数）。

### 3.3 性能

- 条件数上限 **8 条**；keyPath 深度上限 4 段。
- 条件对象在安装期 copy 一份冻结，热路径不分配新对象（装箱 NSNumber 例外，只在用到时发生）。
- 频率熔断照旧（转发路径 2000 次/秒）。typed 路径不熔断，但编辑器对 `layoutSubviews` 这类高频方法加条件时给出提示。

## 4. 校验（编辑器与安装期共用，文案参考 appfix）

| 情况 | 文案 |
|---|---|
| subject = Argument 且参数号 < 1 | 条件里的参数号要从 1 开始 |
| 参数号超过方法实际参数数 | 条件里的参数 #N 不存在：这个方法只有 M 个参数 |
| 结构体参数 | 参数 #N 是结构体，不能当条件 |
| keyPath 含空格 / 超过 4 段 | 属性名不能含空格 / 属性路径太深 |
| 非对象参数却填了 keyPath | 参数 #N 不是对象，不能取属性，请留空 keyPath 直接比较 |
| 数值比较但 value 不是数字 | 「大于 / 小于」只能比数字，“xx” 不是数字 |
| 需要值的比较没填 value | 条件缺了要比的值 |
| KindOfClass 填的类名在当前进程不存在（仅注入侧能判断） | 安装时提示「找不到类 xx，这一条永远不满足」，不拒绝安装 |
| 超过 8 条 | 命中条件最多 8 条 |

## 5. 编辑器 UI（`FLEXingRuleEditorController`）

- 现在的「条件 keyPath / 条件值」两行替换成 **「命中条件」分区**：
  - 每条条件一行，标题是 `summaryText`（如「self.isAd 为真」「参数 #2 包含 “vip”」），校验失败的行显示红字原因。
  - 末尾「＋ 添加条件」；左滑删除；长按拖动排序。
  - 两条及以上时出现分段控件「全部满足 / 任一满足」。
- 点一条进入条件编辑页：
  1. 主体：分段「自动 / self / 参数」，选「参数」时出现参数号选择，按 typeEncoding 列出「#1 id · #2 BOOL · #3 CGRect（不可用）」。
  2. 属性路径（可空，参数为非对象时禁用）。
  3. 比较方式：菜单，按主体类型只列可用项（BOOL 参数只给为真 / 为假 / 等于）。
  4. 值：按比较方式显示或隐藏；数值比较时用数字键盘。
  5. 底部实时校验与一句话预览。
- 带「参数 #2 以后 / 非对象参数」条件、且当前 App 没开转发兜底时，分区页脚提示「这些条件需要在应用设置里开启『消息转发兜底』」。
- 列表页（管理 App 的规则列表、应用设置页、FLEX 规则列表）把原来的「条件 isAd=1」改成：1 条显示 summary，多条显示「N 个条件（全部满足）」。

## 6. 其它要跟着改的地方

| 位置 | 改动 |
|---|---|
| `FLEXingRuleModel.h/.m` | 新类型、字段、读写、哨兵、`validationError` 调条件校验 |
| `FLEXingUnitEngine.m` | `FLEXingEvaluateConditions`；typed 条件包装改调它；判定是否需要转发；`FLEXingEvaluateRuleCondition` 保留为 Auto 主体的实现 |
| `FLEXingForwardEngine.h/.m` | `conditionHandler` 签名、`argumentAt` 懒装箱；自检加多条件用例 |
| `FLEXingRuleEditorController.m` | §5 |
| `FLEXingPatchListViewController.m`、`FLEXingAppSettingsViewController.m` | 列表摘要 |
| `Shared/FLEXingPathSearch.m` | 收录所有条件的 keyPath / value |
| `FLEXingAIRuleSpec.m` / `FLEXingAIRuleValidator.m` | 白名单加 `conditions`、`conditionsMatchAny`；规范文档举例；校验复用 §4 |
| `FLEXingRuleStore.m`（Flex3 导入） | 不变（Flex3 没有条件） |
| 订阅 / 分享导出 | 走 `toDictionary`，自动带上；旧客户端按 §2.2 降级 |

## 7. 自检与测试

注入侧（并入「转发引擎自检」）：
1. 旧格式规则读出 → 合成 Auto 条件 → 求值结果与 `FLEXingEvaluateRuleCondition` 在 12 组输入上完全一致。
2. self 属性 + 参数 #3 字符串包含，全部满足 / 任一满足各一组。
3. BOOL 参数为假、整数参数大于、小数参数小于等于。
4. KindOfClass、IsNil / NotNil。
5. keyPath 取值抛异常 → 不满足 → 原实现执行。
6. 序列化往返：可无损表示的只写旧字段；不能的写 `conditions` + 哨兵；**去掉 `conditions` 再读回（模拟旧版本保存）→ 规则不生效**。

管理 App 侧（无注入也能跑）：序列化往返与校验文案，放在「设置 → 数据与诊断」。

## 8. 分期

| 期 | 内容 |
|---|---|
| P3a | 模型 + 读写 + 哨兵降级 + 统一求值 + typed / 转发接入 + 自检 |
| P3b | 编辑器条件分区与条件编辑页 + 列表摘要 + 搜索 |
| P3c | AI 规则规范与校验 |

P3a 完成后即使没有新 UI，导入的 / AI 生成的多条件规则也能正确执行；P3b 才给用户手动编辑入口。

## 9. 待确认

1. **同一个方法要不要允许多条规则**（不同条件对应不同动作，例如 arg1 含 "vip" 返回 YES、含 "ad" 跳过）？
   - 要的话需要把条件摘要加进 L1 去重键，并且引擎要支持同一方法挂多条规则按顺序判定。改动面大，建议单独做。
   - 不要的话保持「一个方法一条规则」，P3 只在一条规则内部组合条件。**建议先不要。**
2. 组合方式只做「全部满足 / 任一满足」两种，不做嵌套括号，可以吗？
3. 「包含 / 开头 / 结尾」不区分大小写、「等于」区分大小写（与旧口径一致），可以吗？
4. 条件上限 8 条是否够用？

## 10. 结论与落地状态（2026-12-13）

**待确认项已定**：
1. **一个方法只挂一条规则，先不做多条**（P3 只在一条规则内部组合条件）。L1 去重键不含条件，`deduplicationKey` 保持原样。
2. 组合方式只做「全部满足 / 任一满足」，不做嵌套括号。
3. 「包含 / 开头 / 结尾」不区分大小写；「等于」先按数值（两边都能转数字时）再按字符串精确比，与旧口径一致。
4. 上限 8 条（`FLEXingRuleMaxConditions`）。

**P3a 已落地**（1.9.18）：
- `FLEXingRuleCondition`：13 种比较、`summaryText`、`needsValue`、`validationErrorForTypeEncoding:`、`fromDictionary:` / `toDictionary:`（key 就是设计里的 `subject/index/keyPath/cmp/value`）。
- `FLEXingRule.conditions / conditionsMatchAny / effectiveConditions / hasConditions / conditionsLostInOldVersion / conditionsSummaryText / conditionsValidationError / conditionsNeedForwarding`。
- 读写与哨兵：能无损表示成旧格式就只写旧字段；否则写 `conditions` + `conditionKeyPath = __flexing_requires_conditions_v2__`。`schemaVersion` 仍为 1。
- 求值：`FLEXingEvaluateConditions(conditions, matchAny, self, firstObjectArgument, argumentAt)`；自动主体逐字走 `FLEXingEvaluateLegacyCondition`（旧实现原样迁入模型层），其它比较走新逻辑；异常一律按「不满足」。
- typed 路径：`FLEXingUnitConditionEvaluator` 安装期冻结条件；只看 self 的条件调用期不建 block。
- 转发路径：`conditionHandler(self, firstObjectArgument, argumentAt)`，`argumentAt` 按 token 懒装箱（对象 / NSNumber / Class / SEL / 指针 / C 字符串，结构体返回 nil）。
- 准入：`conditionsLostInOldVersion` 与条件不合法在 `installRule:` 里直接拒绝（不会退化成无条件生效）；需要看参数的条件在转发兜底关闭时给出明确文案。
- 自检：`FLEXingRuleConditionSelfTestReport()`（12 组旧口径对照 + 比较方式 + 全部/任一 + 异常 + 校验文案 + 序列化/降级），Manager「设置 → 数据与诊断 → 命中条件自检」与注入侧「转发引擎自检」末尾都会跑。

**P3b 待做**：编辑器「命中条件」分区与条件编辑页。当前编辑器对多条件规则只展示摘要、点进去提示「在 P3b 分区里改」，避免旧的两个文本框把 `conditions` 悄悄改回旧格式。

**P3c 待做**：AI 规则规范里的条件举例。字段白名单与导入解析已加入 `conditions` / `conditionsMatchAny`（读到就保留，不会被序列化白名单丢掉）。
