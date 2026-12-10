//
// FLEXingAdControlChainAnalyzer.m
// Conservative, read-only analysis of UIControl target/action relationships.
#import "FLEXingAdControlChainAnalyzer.h"
#import "FLEXingDataFlowAnalyzer.h"
#import <objc/runtime.h>

@implementation FLEXingAdControlChainCandidate
@end

static NSString *FLEXingControlText(UIControl *control) {
    @try {
        if ([control isKindOfClass:UIButton.class]) {
            UIButton *button = (UIButton *)control;
            NSString *title = button.currentTitle ?: button.titleLabel.text;
            if (title.length) return title;
        }
        if (control.accessibilityLabel.length) return control.accessibilityLabel;
        if (control.accessibilityIdentifier.length) return control.accessibilityIdentifier;
    } @catch (__unused NSException *exception) {}
    return @"";
}

static BOOL FLEXingControlTokenMatch(NSString *value, NSArray<NSString *> *tokens) {
    NSString *lower = (value ?: @"").lowercaseString;
    for (NSString *token in tokens) if ([lower containsString:token]) return YES;
    return NO;
}

/// 只查方法实现，不向类对象发消息 / 不触发 +initialize。
static BOOL FLEXingChainClassImplements(Class cls, SEL selector) {
    Class cursor = cls;
    NSInteger depth = 0;
    while (cursor && depth++ < 6) {
        if (class_getInstanceMethod(cursor, selector)) return YES;
        cursor = class_getSuperclass(cursor);
    }
    return NO;
}

/// 列表控制链的运行时证据：只读取「列表运行时观察」已经记下的数据，不安装任何钩子。
/// 返回追加到 reason 的说明，并通过 scoreBonus 回填加分（实际调用过 / 观察到疑似广告行）。
static NSString *FLEXingChainRuntimeEvidence(UIView *listView, NSString *kind, CGFloat *scoreBonus) {
    NSDictionary *observed = FLEXingDataFlowListObservationForList(listView);
    if (![observed isKindOfClass:NSDictionary.class]) {
        return @"尚无运行时证据：可在 AI 分析页启动「列表运行时观察」后滑动 / 点击列表再查看。";
    }
    NSUInteger cellFor = [observed[@"cellForCalls"] unsignedIntegerValue];
    NSUInteger selects = [observed[@"didSelectCalls"] unsignedIntegerValue];
    NSUInteger rows = [observed[@"distinctRows"] unsignedIntegerValue];
    NSArray *adRows = [observed[@"adLikeRows"] isKindOfClass:NSArray.class] ? observed[@"adLikeRows"] : @[];
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    [parts addObject:[NSString stringWithFormat:@"运行时观察：取值 %lu 次 / 点击 %lu 次 / 覆盖 %lu 行",
                      (unsigned long)cellFor, (unsigned long)selects, (unsigned long)rows]];
    CGFloat bonus = 0;
    BOOL isClick = [kind isEqualToString:@"点击"];
    if ((isClick && selects > 0) || (!isClick && cellFor > 0)) bonus += 6.0;
    NSArray *selectRows = [observed[@"selects"] isKindOfClass:NSArray.class] ? observed[@"selects"] : @[];
    NSDictionary *lastSelect = selectRows.lastObject;
    if (isClick && [lastSelect isKindOfClass:NSDictionary.class]) {
        NSString *modelClass = lastSelect[@"modelClass"];
        [parts addObject:[NSString stringWithFormat:@"最近点击 第%@组第%@行 → %@%@",
                          lastSelect[@"section"] ?: @0, lastSelect[@"row"] ?: @0,
                          lastSelect[@"cellClass"] ?: @"?",
                          modelClass.length > 0 ? [NSString stringWithFormat:@"（模型 %@）", modelClass] : @""]];
    }
    if (adRows.count > 0) {
        bonus += 8.0;
        NSDictionary *first = adRows.firstObject;
        [parts addObject:[NSString stringWithFormat:@"观察到 %lu 个疑似广告行，例如 第%@组第%@行 %@%@；相邻正常行必须保留",
                          (unsigned long)adRows.count, first[@"section"] ?: @0, first[@"row"] ?: @0,
                          first[@"cellClass"] ?: @"?",
                          [first[@"modelClass"] length] > 0
                              ? [NSString stringWithFormat:@"（模型 %@）", first[@"modelClass"]] : @""]];
    }
    if (scoreBonus) *scoreBonus = bonus;
    return [parts componentsJoinedByString:@"；"];
}

@implementation FLEXingAdControlChainAnalyzer

+ (NSArray<FLEXingAdControlChainCandidate *> *)candidatesForView:(UIView *)root
                                                        maxDepth:(NSInteger)maxDepth
                                                        maxCount:(NSInteger)maxCount {
    if (!root || maxCount <= 0) return @[];
    NSInteger depthLimit = MAX(1, MIN(maxDepth, 10));
    NSInteger resultLimit = MIN(maxCount, 40);
    static NSArray<NSString *> *strongTokens;
    static NSArray<NSString *> *mediumTokens;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        strongTokens = @[@"skipad", @"closead", @"dismissad", @"skip", @"close", @"dismiss",
                         @"跳过", @"关闭", @"取消广告", @"广告关闭", @"adclose", @"splashfinish"];
        mediumTokens = @[@"download", @"install", @"openurl", @"landing", @"adclick",
                         @"detail", @"立即下载", @"查看详情", @"了解更多", @"去看看", @"广告"];
    });

    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
    NSMutableArray<NSNumber *> *depths = [NSMutableArray arrayWithObject:@0];
    NSMutableArray<FLEXingAdControlChainCandidate *> *result = [NSMutableArray array];
    NSInteger visited = 0;
    NSInteger listLinkCount = 0;
    while (stack.count && visited < 600) {
        UIView *view = stack.lastObject; [stack removeLastObject];
        NSInteger depth = depths.lastObject.integerValue; [depths removeLastObject];
        visited++;
        NSString *className = NSStringFromClass(view.class) ?: @"";
        if ([className hasPrefix:@"FLEX"] || [className hasPrefix:@"FLEXing"] ||
            [className hasPrefix:@"FlexPatch"]) continue;

        if ([view isKindOfClass:UIControl.class]) {
            UIControl *control = (UIControl *)view;
            NSMutableOrderedSet<NSString *> *targets = [NSMutableOrderedSet orderedSet];
            NSMutableOrderedSet<NSString *> *actions = [NSMutableOrderedSet orderedSet];
            @try {
                for (id target in control.allTargets) {
                    if (!target) continue;
                    NSString *targetClass = NSStringFromClass([target class]);
                    if (targetClass.length) [targets addObject:targetClass];
                    for (NSNumber *event in @[@(UIControlEventTouchUpInside), @(UIControlEventPrimaryActionTriggered),
                                              @(UIControlEventTouchUpOutside), @(UIControlEventValueChanged), @(UIControlEventAllEvents)]) {
                        for (NSString *action in [control actionsForTarget:target forControlEvent:event.unsignedIntegerValue] ?: @[]) {
                            if (action.length) [actions addObject:action];
                        }
                    }
                }
            } @catch (__unused NSException *exception) {}

            NSString *title = FLEXingControlText(control);
            NSString *actionText = [[actions array] componentsJoinedByString:@" · "];
            NSString *targetText = [[targets array] componentsJoinedByString:@" · "];
            NSString *combined = [NSString stringWithFormat:@"%@ %@ %@", title, actionText, targetText];
            BOOL strong = FLEXingControlTokenMatch(combined, strongTokens);
            BOOL medium = FLEXingControlTokenMatch(combined, mediumTokens);
            if (strong || medium) {
                FLEXingAdControlChainCandidate *candidate = [FLEXingAdControlChainCandidate new];
                candidate.view = control;
                candidate.title = title.length ? title : @"（无可访问文本）";
                candidate.controlClassName = className;
                candidate.targetClassNames = targetText.length ? targetText : @"未读取到 target";
                candidate.actionNames = actionText.length ? actionText : @"未读取到 action";
                candidate.strongSignal = strong;
                candidate.score = strong ? 88.0 : 66.0;
                if (targets.count && actions.count) candidate.score += 6.0;
                if (depth <= 3) candidate.score += 2.0;
                candidate.score = MIN(98.0, candidate.score);
                candidate.chainSummary = [NSString stringWithFormat:@"%@ → %@ → %@",
                    className, candidate.targetClassNames, candidate.actionNames];
                candidate.reason = strong
                    ? @"控件文本或 action 命中跳过 / 关闭 / dismiss 特征；只读证据，尚未验证实际调用效果。"
                    : @"控件文本或 action 命中广告跳转 / 转化特征；建议先核对调用链，不直接执行。";
                [result addObject:candidate];
            }
        }

        // 列表 delegate 点击链：插入式广告 / 直播间 / 商品卡的点击和取值通常由
        // cellForItem / didSelectItem 处理，不在 UIControl 的 target/action 上。
        // 这里补只读证据，避免控制链列表对这类广告永远为空。
        if (listLinkCount < 4 &&
            ([view isKindOfClass:UICollectionView.class] || [view isKindOfClass:UITableView.class])) {
            id listDelegate = nil;
            id listDataSource = nil;
            NSMutableArray<NSDictionary<NSString *, NSString *> *> *links = [NSMutableArray array];
            if ([view isKindOfClass:UICollectionView.class]) {
                listDelegate = ((UICollectionView *)view).delegate;
                listDataSource = ((UICollectionView *)view).dataSource;
                if (FLEXingChainClassImplements([listDelegate class],
                                                @selector(collectionView:didSelectItemAtIndexPath:))) {
                    [links addObject:@{@"target": NSStringFromClass([listDelegate class]) ?: @"",
                                       @"selector": @"collectionView:didSelectItemAtIndexPath:",
                                       @"kind": @"点击"}];
                }
                if (FLEXingChainClassImplements([listDataSource class],
                                                @selector(collectionView:cellForItemAtIndexPath:))) {
                    [links addObject:@{@"target": NSStringFromClass([listDataSource class]) ?: @"",
                                       @"selector": @"collectionView:cellForItemAtIndexPath:",
                                       @"kind": @"取值"}];
                }
            } else {
                listDelegate = ((UITableView *)view).delegate;
                listDataSource = ((UITableView *)view).dataSource;
                if (FLEXingChainClassImplements([listDelegate class],
                                                @selector(tableView:didSelectRowAtIndexPath:))) {
                    [links addObject:@{@"target": NSStringFromClass([listDelegate class]) ?: @"",
                                       @"selector": @"tableView:didSelectRowAtIndexPath:",
                                       @"kind": @"点击"}];
                }
                if (FLEXingChainClassImplements([listDataSource class],
                                                @selector(tableView:cellForRowAtIndexPath:))) {
                    [links addObject:@{@"target": NSStringFromClass([listDataSource class]) ?: @"",
                                       @"selector": @"tableView:cellForRowAtIndexPath:",
                                       @"kind": @"取值"}];
                }
            }
            for (NSDictionary<NSString *, NSString *> *link in links) {
                if (listLinkCount >= 4) break;
                CGFloat runtimeBonus = 0;
                NSString *runtimeEvidence = FLEXingChainRuntimeEvidence(view, link[@"kind"], &runtimeBonus);
                FLEXingAdControlChainCandidate *candidate = [FLEXingAdControlChainCandidate new];
                candidate.view = view;
                candidate.readOnlyEvidence = YES;
                candidate.title = [NSString stringWithFormat:@"列表%@链（只读）", link[@"kind"]];
                candidate.controlClassName = className;
                candidate.targetClassNames = link[@"target"];
                candidate.actionNames = link[@"selector"];
                candidate.strongSignal = NO;
                candidate.score = ([link[@"kind"] isEqualToString:@"点击"] ? 64.0 : 56.0) + runtimeBonus;
                candidate.chainSummary = [NSString stringWithFormat:@"%@ → %@ → %@",
                    className, link[@"target"], link[@"selector"]];
                candidate.reason = [NSString stringWithFormat:@"%@%@",
                    @"插入式广告 / 直播间 / 商品卡片的点击与取值通常走列表 delegate，"
                    @"不在 UIControl 的 target/action 上；这是只读定位证据，不会执行任何调用。",
                    runtimeEvidence.length > 0 ? [@"\n" stringByAppendingString:runtimeEvidence] : @""];
                [result addObject:candidate];
                listLinkCount++;
            }
        }

        if (depth < depthLimit) {
            NSArray<UIView *> *children = view.subviews;
            for (NSInteger i = (NSInteger)children.count - 1; i >= 0; i--) {
                [stack addObject:children[(NSUInteger)i]];
                [depths addObject:@(depth + 1)];
            }
        }
    }
    [result sortUsingComparator:^NSComparisonResult(FLEXingAdControlChainCandidate *a, FLEXingAdControlChainCandidate *b) {
        if (a.score == b.score) return [a.title compare:b.title];
        return a.score > b.score ? NSOrderedAscending : NSOrderedDescending;
    }];
    if (result.count > resultLimit) [result removeObjectsInRange:NSMakeRange(resultLimit, result.count - resultLimit)];
    return result;
}
@end
