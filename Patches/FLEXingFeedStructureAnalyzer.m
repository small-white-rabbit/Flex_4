//
//  FLEXingFeedStructureAnalyzer.m
//  FlexPatch
//

#import "FLEXingFeedStructureAnalyzer.h"
#import <objc/runtime.h>

NSString *FLEXingFeedContainerTypeDisplayName(FLEXingFeedContainerType type) {
    switch (type) {
        case FLEXingFeedContainerTypeTableView:
            return @"UITableView";
        case FLEXingFeedContainerTypeCollectionView:
            return @"UICollectionView";
        case FLEXingFeedContainerTypeSuspectedSectionController:
            return @"疑似 Section Controller 架构（弱证据，仅类名命中）";
        case FLEXingFeedContainerTypeCustomScrollView:
            return @"UIScrollView（自定义子视图）";
        case FLEXingFeedContainerTypeUnknown:
        default:
            return @"未识别";
    }
}

/// IGListKit / Texture(AsyncDisplayKit) 等 Section Controller 架构的弱证据：
/// 类名命中这些片段时只标"疑似"，不作为可执行判定的唯一依据（§6.1 第三类架构）。
static BOOL FLEXingClassNameSuggestsSectionController(NSString *className) {
    if (className.length == 0) return NO;
    NSString *lower = className.lowercaseString;
    NSArray<NSString *> *hints = @[@"iglist", @"sectioncontroller", @"listadapter",
                                   @"asdk", @"astablenode", @"ascollectionnode",
                                   @"asdisplaynode"];
    for (NSString *hint in hints) {
        if ([lower containsString:hint]) return YES;
    }
    return NO;
}

@implementation FLEXingFeedStructureAnalyzer

+ (nullable UIViewController *)_hostViewControllerForView:(UIView *)view {
    UIResponder *responder = view.nextResponder;
    NSInteger depth = 0;
    while (responder && depth < 20) {
        if ([responder isKindOfClass:[UIViewController class]]) {
            return (UIViewController *)responder;
        }
        responder = responder.nextResponder;
        depth++;
    }
    return nil;
}

+ (nullable UIView *)containerViewForView:(UIView *)view {
    UIView *cursor = view;
    NSInteger depth = 0;
    while (cursor && depth < 20) {
        if ([cursor isKindOfClass:[UITableView class]] ||
            [cursor isKindOfClass:[UICollectionView class]] ||
            [cursor isKindOfClass:[UIScrollView class]]) {
            return cursor;
        }
        cursor = cursor.superview;
        depth++;
    }
    return nil;
}

+ (FLEXingFeedContainerType)containerTypeForView:(UIView *)view {
    UIView *container = [self containerViewForView:view];
    if (!container) return FLEXingFeedContainerTypeUnknown;

    if ([container isKindOfClass:[UITableView class]]) {
        return FLEXingFeedContainerTypeTableView;
    }
    if ([container isKindOfClass:[UICollectionView class]]) {
        return FLEXingFeedContainerTypeCollectionView;
    }
    if ([container isKindOfClass:[UIScrollView class]]) {
        UIScrollView *scrollView = (UIScrollView *)container;
        NSString *delegateClassName = scrollView.delegate
            ? NSStringFromClass([(id)scrollView.delegate class]) : @"";
        if (FLEXingClassNameSuggestsSectionController(delegateClassName)) {
            return FLEXingFeedContainerTypeSuspectedSectionController;
        }
        UIViewController *host = [self _hostViewControllerForView:container];
        if (host && FLEXingClassNameSuggestsSectionController(NSStringFromClass(host.class))) {
            return FLEXingFeedContainerTypeSuspectedSectionController;
        }
        return FLEXingFeedContainerTypeCustomScrollView;
    }
    return FLEXingFeedContainerTypeUnknown;
}

+ (NSArray<FLEXingAdControlSuggestion *> *)insertionCandidatesForView:(UIView *)view
                                                               maxCount:(NSUInteger)maxCount {
    if (maxCount == 0) return @[];
    UIView *container = [self containerViewForView:view];
    if (!container) return @[];

    NSMutableOrderedSet<NSString *> *classNames = [NSMutableOrderedSet orderedSet];

    if ([container isKindOfClass:[UITableView class]]) {
        UITableView *tableView = (UITableView *)container;
        if (tableView.dataSource) {
            [classNames addObject:NSStringFromClass([(id)tableView.dataSource class])];
        }
        if (tableView.delegate) {
            [classNames addObject:NSStringFromClass([(id)tableView.delegate class])];
        }
    } else if ([container isKindOfClass:[UICollectionView class]]) {
        UICollectionView *collectionView = (UICollectionView *)container;
        if (collectionView.dataSource) {
            [classNames addObject:NSStringFromClass([(id)collectionView.dataSource class])];
        }
        if (collectionView.delegate) {
            [classNames addObject:NSStringFromClass([(id)collectionView.delegate class])];
        }
    } else if ([container isKindOfClass:[UIScrollView class]]) {
        UIScrollView *scrollView = (UIScrollView *)container;
        if (scrollView.delegate) {
            [classNames addObject:NSStringFromClass([(id)scrollView.delegate class])];
        }
    }

    UIViewController *host = [self _hostViewControllerForView:container];
    if (host) [classNames addObject:NSStringFromClass(host.class)];

    NSMutableArray<FLEXingAdControlSuggestion *> *all = [NSMutableArray array];
    for (NSString *className in classNames) {
        Class cls = NSClassFromString(className);
        if (!cls) continue;
        NSArray<FLEXingAdControlSuggestion *> *items =
            [FLEXingAdControlHeuristics insertionSuggestionsForClass:cls maxCount:maxCount];
        [all addObjectsFromArray:items];
    }

    [all sortUsingComparator:^NSComparisonResult(FLEXingAdControlSuggestion *a,
                                                 FLEXingAdControlSuggestion *b) {
        if (a.authority != b.authority) {
            return a.authority > b.authority ? NSOrderedAscending : NSOrderedDescending;
        }
        return [a.selector compare:b.selector];
    }];

    if (all.count > maxCount) {
        return [all subarrayWithRange:NSMakeRange(0, maxCount)];
    }
    return all;
}

+ (NSString *)cellToModelLinkDescriptionForView:(UIView *)view {
    UIView *container = [self containerViewForView:view];
    if (!container) {
        return @"未找到宿主列表容器，无法推断 Cell↔Model 关联。";
    }

    id dataSource = nil;
    if ([container isKindOfClass:[UITableView class]]) {
        dataSource = ((UITableView *)container).dataSource;
    } else if ([container isKindOfClass:[UICollectionView class]]) {
        dataSource = ((UICollectionView *)container).dataSource;
    }

    if (!dataSource) {
        if ([container isKindOfClass:[UITableView class]] ||
            [container isKindOfClass:[UICollectionView class]]) {
            return @"宿主列表容器存在，但 dataSource 为空，无法推断 Cell↔Model 关联。";
        }
        return @"宿主容器不是标准的 UITableView/UICollectionView，Cell↔Model 关联无法做可靠推断。";
    }

    NSString *dsClassName = NSStringFromClass([dataSource class]);
    return [NSString stringWithFormat:
            @"宿主 dataSource 为「%@」；这是最佳努力推断，非精确绑定 API——"
            @"建议结合「方法候选」里该类的 cellForRowAtIndexPath: / "
            @"cellForItemAtIndexPath: 方法人工核对具体的 Cell↔Model 取值逻辑。",
            dsClassName];
}

@end
