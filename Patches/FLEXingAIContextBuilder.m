//
//  FLEXingAIContextBuilder.m
//  FlexPatch — 当前屏幕描述驱动证据包
//

#import "FLEXingAIContextBuilder.h"
#import "FLEXingElementScorer.h"
#import "FLEXingMethodAnalyzer.h"
#import "FLEXingAIRuleSpec.h"
#import "FLEXingRuleStore.h"
#import <objc/runtime.h>
#import <sys/utsname.h>

static NSData *FLEXingAIJSONData(id object);
static NSString *NSStringFromFLEXingRuleAction(FLEXingRuleAction action);
static NSString *NSStringFromFLEXingRuleValueType(FLEXingRuleValueType type);

@implementation FLEXingAIContextBundle
@end

static BOOL FLEXingAIIsOwnView(UIView *view) {
    NSString *name = NSStringFromClass(view.class);
    return [name hasPrefix:@"FLEX"] || [name hasPrefix:@"FlexPatch"];
}

static NSArray<UIWindow *> *FLEXingAIAppWindows(void) {
    NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes.allObjects) {
        if (![scene isKindOfClass:UIWindowScene.class] || scene.activationState != UISceneActivationStateForegroundActive) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (![window isKindOfClass:UIWindow.class] || window.hidden || window.alpha <= 0.01 || FLEXingAIIsOwnView(window)) continue;
            [windows addObject:window];
        }
    }
    if (windows.count == 0) {
        for (UIWindow *window in UIApplication.sharedApplication.windows) {
            if (!window.hidden && window.alpha > 0.01 && !FLEXingAIIsOwnView(window)) [windows addObject:window];
        }
    }
    return windows;
}

static NSArray<NSString *> *FLEXingAITextsForView(UIView *view) {
    NSMutableOrderedSet<NSString *> *texts = [NSMutableOrderedSet orderedSet];
    NSArray<NSString *> *keys = @[@"text", @"attributedText", @"title", @"placeholder"];
    for (NSString *key in keys) {
        @try {
            id value = [view valueForKey:key];
            if ([value isKindOfClass:NSAttributedString.class]) value = [(NSAttributedString *)value string];
            if ([value isKindOfClass:NSString.class] && [(NSString *)value length] > 0) [texts addObject:value];
        } @catch (NSException *exception) { (void)exception; }
    }
    NSMutableArray *result = [NSMutableArray array];
    for (NSString *sourceText in texts) {
        NSString *text = sourceText;
        if (text.length > 200) text = [text substringToIndex:200];
        [result addObject:text];
    }
    return result;
}

static NSString *FLEXingAIRedactedText(NSString *text) {
    if (text.length == 0) return text;
    static NSRegularExpression *email, *phone, *digits, *identifier;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        email = [NSRegularExpression regularExpressionWithPattern:@"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}" options:0 error:nil];
        phone = [NSRegularExpression regularExpressionWithPattern:@"(?<!\\d)(?:\\+?86[ -]?)?1[3-9]\\d{9}(?!\\d)" options:0 error:nil];
        digits = [NSRegularExpression regularExpressionWithPattern:@"(?<!\\d)\\d{12,}(?!\\d)" options:0 error:nil];
        identifier = [NSRegularExpression regularExpressionWithPattern:@"(?<!\\d)\\d{17}[0-9Xx](?!\\d)" options:0 error:nil];
    });
    NSString *result = [identifier stringByReplacingMatchesInString:text options:0 range:NSMakeRange(0, text.length) withTemplate:@"***"];
    result = [email stringByReplacingMatchesInString:result options:0 range:NSMakeRange(0, result.length) withTemplate:@"***"];
    result = [phone stringByReplacingMatchesInString:result options:0 range:NSMakeRange(0, result.length) withTemplate:@"***"];
    result = [digits stringByReplacingMatchesInString:result options:0 range:NSMakeRange(0, result.length) withTemplate:@"***"];
    return result;
}

static NSArray<NSString *> *FLEXingAICues(NSString *input) {
    NSMutableArray *result = [NSMutableArray array];
    for (NSString *part in [input componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@",，、;；\n"]]) {
        NSString *value = [part stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (value.length > 0 && ![result containsObject:value]) [result addObject:value];
    }
    return result;
}

static NSDictionary *FLEXingAIFrameDictionary(CGRect frame) {
    return @{@"x": @(frame.origin.x), @"y": @(frame.origin.y), @"w": @(frame.size.width), @"h": @(frame.size.height)};
}

static NSString *FLEXingAIAncestorSignature(UIView *view) {
    NSMutableArray *parts = [NSMutableArray array];
    UIView *current = view.superview;
    NSInteger depth = 0;
    while (current && depth < 12) {
        [parts addObject:NSStringFromClass(current.class)];
        current = current.superview;
        depth++;
    }
    return [[[parts reverseObjectEnumerator] allObjects] componentsJoinedByString:@">"];
}

static BOOL FLEXingAIContainsString(NSString *string, NSString *search) {
    return search.length > 0 && [string rangeOfString:search options:NSCaseInsensitiveSearch].location != NSNotFound;
}

static NSInteger FLEXingAISameClassIndex(UIView *view) {
    NSInteger index = 0;
    for (UIView *sibling in view.superview.subviews) {
        if (sibling == view) return index;
        if (sibling.class == view.class) index++;
    }
    return 0;
}

static NSArray<NSString *> *FLEXingAISuperclassChain(Class cls) {
    NSMutableArray *result = [NSMutableArray array];
    NSInteger depth = 0;
    while (cls && depth < 20) {
        [result addObject:NSStringFromClass(cls)];
        cls = class_getSuperclass(cls);
        depth++;
    }
    return result;
}

static CGFloat FLEXingAIScoreView(UIView *view, FLEXingAICaptureIntent *intent, FLEXingElementScore *elementScore) {
    NSArray<NSString *> *texts = FLEXingAITextsForView(view);
    NSString *className = NSStringFromClass(view.class);
    NSMutableString *haystack = [NSMutableString stringWithString:className.lowercaseString];
    for (NSString *text in texts) [haystack appendFormat:@" %@", text.lowercaseString];
    CGFloat score = 0;
    for (NSString *cue in intent.visualCues) {
        NSString *lower = cue.lowercaseString;
        for (NSString *text in texts) {
            if (FLEXingAIContainsString(text, lower)) { score += 35; break; }
        }
    }
    for (NSString *cue in intent.classCues) {
        if (FLEXingAIContainsString(className, cue)) score += 20;
    }
    if (intent.listIndex > 0 && intent.region.length > 0) score += 15;
    for (UIView *parent = view.superview; parent; parent = parent.superview) {
        for (NSString *text in FLEXingAITextsForView(parent)) {
            if (FLEXingAIContainsString(text, intent.anchorText)) { score += 10; parent = nil; break; }
        }
    }
    score += elementScore.totalScore * 0.1;
    CGRect frame = view.bounds;
    if (frame.size.width * frame.size.height > 10000) score += 5;
    if ([[FLEXingRuleStore sharedStore] wasEverDeletedForDeduplicationKey:[[FLEXingElementScorer sharedScorer] deduplicationKeyForView:view bundleID:NSBundle.mainBundle.bundleIdentifier ?: @""] bundleID:NSBundle.mainBundle.bundleIdentifier ?: @""]) score += 5;
    for (NSString *cue in intent.negativeCues) {
        if ([haystack containsString:cue.lowercaseString]) score -= 30;
    }
    return MAX(0, MIN(100, score));
}

static NSData *FLEXingAIScreenshot(NSArray<UIWindow *> *windows) {
    if (windows.count == 0) return nil;
    CGRect screenBounds = windows.firstObject.bounds;
    CGFloat scale = MIN(1.0, 1600.0 / MAX(screenBounds.size.width, screenBounds.size.height));
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(screenBounds.size.width * scale, screenBounds.size.height * scale), NO, 1.0);
    for (UIWindow *window in windows) {
        CGRect drawRect = CGRectMake(window.frame.origin.x * scale, window.frame.origin.y * scale,
                                     window.bounds.size.width * scale, window.bounds.size.height * scale);
        [window drawViewHierarchyInRect:drawRect afterScreenUpdates:NO];
    }
    UIImage *image = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    if (!image) return nil;
    NSData *result = UIImageJPEGRepresentation(image, 0.72);
    for (NSString *quality in @[@0.6, @0.5, @0.4]) {
        if (result.length <= 800 * 1024) break;
        result = UIImageJPEGRepresentation(image, quality.doubleValue);
    }
    return result;
}

@implementation FLEXingAIContextBuilder

+ (FLEXingAIContextBundle *)buildBundleWithIntent:(FLEXingAICaptureIntent *)intent {
    intent = intent ?: [FLEXingAICaptureIntent new];
    FLEXingAIContextBundle *bundle = [FLEXingAIContextBundle new];
    NSDateFormatter *dateFormatter = [[NSDateFormatter alloc] init];
    dateFormatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    NSDateFormatter *isoFormatter = [[NSDateFormatter alloc] init];
    isoFormatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    isoFormatter.dateFormat = @"yyyy-MM-dd'T'HH:mm:ssZ";
    dateFormatter.dateFormat = @"yyyyMMdd-HHmmss";
    bundle.captureId = [NSString stringWithFormat:@"cap-%@-%@", [dateFormatter stringFromDate:[NSDate date]],
                        [[[[NSUUID UUID] UUIDString] substringToIndex:4] uppercaseString]];

    NSArray<UIWindow *> *windows = FLEXingAIAppWindows();
    NSMutableArray<UIView *> *allViews = [NSMutableArray array];
    NSMutableArray<UIView *> *queue = [windows mutableCopy];
    NSUInteger head = 0;
    while (head < queue.count && allViews.count < 40000) {
        UIView *view = queue[(head++)];
        if (FLEXingAIIsOwnView(view)) continue;
        [allViews addObject:view];
        [queue addObjectsFromArray:view.subviews];
    }

    NSMutableArray<NSDictionary *> *ranked = [NSMutableArray arrayWithCapacity:allViews.count];
    FLEXingElementScorer *scorer = [FLEXingElementScorer sharedScorer];
    for (UIView *view in allViews) {
        FLEXingElementScore *score = [scorer scoreView:view];
        CGFloat total = FLEXingAIScoreView(view, intent, score);
        if (total > 0) [ranked addObject:@{@"view": view, @"score": @(total), @"element": score}];
    }
    [ranked sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        CGFloat av = [a[@"score"] doubleValue], bv = [b[@"score"] doubleValue];
        return av == bv ? NSOrderedSame : (av > bv ? NSOrderedAscending : NSOrderedDescending);
    }];

    NSMutableArray<UIView *> *seeds = [NSMutableArray array];
    for (NSUInteger i = 0; i < MIN((NSUInteger)5, ranked.count); i++) [seeds addObject:ranked[i][@"view"]];
    if (seeds.count == 0 && allViews.count > 0) [seeds addObject:allViews.firstObject];

    NSMutableOrderedSet<UIView *> *selectedViews = [NSMutableOrderedSet orderedSet];
    for (UIView *seed in seeds) {
        NSMutableArray<UIView *> *local = [NSMutableArray array];
        UIView *parent = seed;
        for (int i = 0; i < 3 && parent; i++) { [local addObject:parent]; parent = parent.superview; }
        NSMutableArray<UIView *> *descendants = [NSMutableArray arrayWithObject:seed];
        for (NSUInteger i = 0; i < descendants.count && descendants.count < 301; i++) {
            [descendants addObjectsFromArray:descendants[i].subviews];
        }
        [local addObjectsFromArray:[descendants subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)300, descendants.count))]];
        for (UIView *view in local) {
            if (selectedViews.count >= 400) break;
            if (!FLEXingAIIsOwnView(view)) [selectedViews addObject:view];
        }
    }

    NSMutableDictionary<NSValue *, NSString *> *viewIDs = [NSMutableDictionary dictionary];
    NSMutableArray *viewCandidates = [NSMutableArray array];
    NSMutableOrderedSet<NSString *> *classNames = [NSMutableOrderedSet orderedSet];
    NSMutableArray<FLEXingMethodCandidate *> *methods = [NSMutableArray array];
    NSMutableSet<NSString *> *methodKeys = [NSMutableSet set];
    for (UIView *view in selectedViews) {
        NSString *nodeId = [NSString stringWithFormat:@"v%lu", (unsigned long)viewIDs.count + 1];
        viewIDs[[NSValue valueWithNonretainedObject:view]] = nodeId;
        [classNames addObject:NSStringFromClass(view.class)];
        Class cls = view.class;
        while (cls) { [classNames addObject:NSStringFromClass(cls)]; cls = class_getSuperclass(cls); }
        id responder = view.nextResponder;
        if ([responder isKindOfClass:UIViewController.class]) [classNames addObject:NSStringFromClass([responder class])];
    }

    for (UIView *seed in seeds) {
        NSArray<FLEXingMethodCandidate *> *candidates = [FLEXingMethodAnalyzer rankCandidatesForView:seed maxSuperclassDepth:5 maxCount:120];
        for (FLEXingMethodCandidate *candidate in candidates) {
            NSString *key = [NSString stringWithFormat:@"%d|%@|%@", candidate.isClassMethod ? 1 : 0, candidate.className, candidate.selector];
            if ([methodKeys containsObject:key]) continue;
            if (candidate.returnsUnsupportedStruct || [candidate.typeEncoding containsString:@"..."]) continue;
            [methodKeys addObject:key];
            [methods addObject:candidate];
            [classNames addObject:candidate.className];
        }
    }
    [methods sortUsingComparator:^NSComparisonResult(FLEXingMethodCandidate *a, FLEXingMethodCandidate *b) {
        if (a.score != b.score) return a.score > b.score ? NSOrderedAscending : NSOrderedDescending;
        return [a.className compare:b.className];
    }];
    if (methods.count > 300) methods = [[methods subarrayWithRange:NSMakeRange(0, 300)] mutableCopy];

    NSArray<NSString *> *sortedClasses = classNames.array;
    NSMutableDictionary<NSString *, NSString *> *classIDs = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < sortedClasses.count; i++) classIDs[sortedClasses[(NSUInteger)i]] = [NSString stringWithFormat:@"c%lu", (unsigned long)i + 1];
    NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *methodIDsByClass = [NSMutableDictionary dictionary];
    NSMutableArray<NSDictionary *> *methodRows = [NSMutableArray array];
    for (NSUInteger i = 0; i < methods.count; i++) {
        FLEXingMethodCandidate *method = methods[i];
        NSString *methodId = [NSString stringWithFormat:@"m%lu", (unsigned long)i + 1];
        methodIDsByClass[method.className] = [methodIDsByClass[method.className] ?: [NSMutableArray array] mutableCopy];
        [methodIDsByClass[method.className] addObject:methodId];
        NSMutableDictionary *row = [@{
            @"methodId": methodId, @"classId": classIDs[method.className] ?: @"", @"className": method.className,
            @"ownerClassName": method.ownerClassName ?: method.className, @"selector": method.selector,
            @"isClassMethod": @(method.isClassMethod), @"typeEncoding": method.typeEncoding,
            @"returnTypeName": method.returnTypeName ?: @"", @"argCount": @(MAX(0, (NSInteger)[method.selector componentsSeparatedByString:@":"].count - 1)),
            @"suggestedAction": NSStringFromFLEXingRuleAction(method.suggestedAction),
            @"suggestedValueType": NSStringFromFLEXingRuleValueType(method.suggestedValueType),
            @"suggestedValue": method.suggestedValue ?: @"", @"suggestedArgumentIndex": @(method.suggestedArgumentIndex),
            @"score": @(method.score), @"purpose": method.purposeText ?: @"", @"risk": method.riskText ?: @"",
            @"hasRule": @(method.hasRule)
        } mutableCopy];
        if (method.matchedKeywords.count) row[@"matchedKeywords"] = method.matchedKeywords;
        [methodRows addObject:row];
    }

    NSMutableArray *classRows = [NSMutableArray array];
    for (NSString *className in sortedClasses) {
        Class cls = objc_getClass(className.UTF8String);
        [classRows addObject:@{@"classId": classIDs[className], @"className": className,
                              @"superclassName": cls && class_getSuperclass(cls) ? NSStringFromClass(class_getSuperclass(cls)) : @"",
                              @"isView": cls && [cls isSubclassOfClass:UIView.class] ? @YES : @NO,
                              @"methodIds": methodIDsByClass[className] ?: @[]}];
    }

    for (UIView *view in selectedViews) {
        NSString *nodeId = viewIDs[[NSValue valueWithNonretainedObject:view]];
        NSMutableArray *parentChain = [NSMutableArray array];
        UIView *parent = view.superview;
        NSInteger depth = 0;
        while (parent && depth < 12) {
            NSString *parentId = viewIDs[[NSValue valueWithNonretainedObject:parent]];
            if (parentId) {
                id responder = parent.nextResponder;
                NSString *role = [responder isKindOfClass:UIViewController.class] ? @"viewController" : @"view";
                [parentChain addObject:@{@"nodeId": parentId, @"className": NSStringFromClass(parent.class), @"role": role}];
            }
            parent = parent.superview;
            depth++;
        }
        NSArray *texts = FLEXingAITextsForView(view);
        NSMutableArray *exportedTexts = [NSMutableArray array];
        for (NSString *text in texts) [exportedTexts addObject:intent.privacyRedact ? FLEXingAIRedactedText(text) : text];
        NSMutableDictionary *candidate = [@{
            @"nodeId": nodeId, @"className": NSStringFromClass(view.class),
            @"superclassChain": FLEXingAISuperclassChain(view.class),
            @"frame": FLEXingAIFrameDictionary(view.frame), @"hidden": @(view.hidden), @"alpha": @(view.alpha),
            @"texts": exportedTexts, @"accessibilityIdentifier": view.accessibilityIdentifier ?: @"",
            @"parentChain": parentChain, @"sameClassCount": @([view.superview.subviews filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"class == %@", view.class]].count),
            @"scores": @{@"total": @([scorer scoreView:view].totalScore)},
            @"methodIds": methodIDsByClass[NSStringFromClass(view.class)] ?: @[],
            @"targeting": @{@"ancestorSignature": FLEXingAIAncestorSignature(view),
                            @"windowClass": NSStringFromClass(view.window.class),
                            @"sameClassIndex": @(FLEXingAISameClassIndex(view)),
                            @"siblingIndexTargeting": @YES, @"preciseTargeting": @YES}
        } mutableCopy];
        NSMutableArray *reasons = [NSMutableArray array];
        for (NSString *text in texts) {
            for (NSString *cue in intent.visualCues) {
                if (FLEXingAIContainsString(text, cue)) [reasons addObject:[NSString stringWithFormat:@"文本命中“%@”", cue]];
            }
        }
        if (reasons.count) candidate[@"matchedEvidence"] = reasons;
        [viewCandidates addObject:candidate];
    }

    FLEXingAICaptureIntent *exportIntent = [intent copy];
    if (intent.privacyRedact) {
        exportIntent.freeText = FLEXingAIRedactedText(intent.freeText);
        exportIntent.pageName = FLEXingAIRedactedText(intent.pageName);
        exportIntent.anchorText = FLEXingAIRedactedText(intent.anchorText);
        NSMutableArray *visualCues = [NSMutableArray array];
        NSMutableArray *negativeCues = [NSMutableArray array];
        NSMutableArray *classCues = [NSMutableArray array];
        for (NSString *cue in intent.visualCues) [visualCues addObject:FLEXingAIRedactedText(cue)];
        for (NSString *cue in intent.negativeCues) [negativeCues addObject:FLEXingAIRedactedText(cue)];
        for (NSString *cue in intent.classCues) [classCues addObject:FLEXingAIRedactedText(cue)];
        exportIntent.visualCues = visualCues;
        exportIntent.negativeCues = negativeCues;
        exportIntent.classCues = classCues;
    }

    NSData *intentData = FLEXingAIJSONData(exportIntent.dictionaryRepresentation);
    NSData *candidatesData = FLEXingAIJSONData(@{@"captureId": bundle.captureId, @"viewCandidates": viewCandidates,
                                                 @"dataLayerCandidates": @[], @"globalControlCandidates": @[]});
    NSMutableData *methodsData = [NSMutableData data];
    for (NSDictionary *row in methodRows) {
        NSData *line = [NSJSONSerialization dataWithJSONObject:row options:NSJSONWritingSortedKeys error:nil];
        if (line) { [methodsData appendData:line]; [methodsData appendData:[@"\n" dataUsingEncoding:NSUTF8StringEncoding]]; }
    }
    NSData *classData = FLEXingAIJSONData(@{@"classes": classRows});
    NSArray<FLEXingRule *> *existingRules = [[FLEXingRuleStore sharedStore] localRulesForBundle:NSBundle.mainBundle.bundleIdentifier ?: @""] ?: @[];
    NSMutableArray *existing = [NSMutableArray array];
    NSMutableArray *hits = [NSMutableArray array];
    for (FLEXingRule *rule in existingRules) {
        [existing addObject:[rule toDictionary]];
        [hits addObject:@{@"ruleUUID": rule.ruleUUID, @"className": rule.className ?: @"", @"selector": rule.selector ?: @"", @"hitCount": @(rule.hitCount), @"lastHitTime": @(rule.lastHitTime)}];
    }
    NSData *existingData = FLEXingAIJSONData(existing);
    NSData *historyData = FLEXingAIJSONData(@{@"cases": @[], @"hits": hits, @"deletions": @[]});

    NSMutableDictionary<NSString *, NSData *> *files = [NSMutableDictionary dictionary];
    files[@"01-intent.json"] = intentData;
    files[@"02-candidates.json"] = candidatesData;
    files[@"03-methods.jsonl"] = methodsData;
    files[@"04-class-index.json"] = classData;
    files[@"05-existing-rules.json"] = existingData;
    files[@"06-history.json"] = historyData;
    files[@"spec/rule-spec.md"] = [FLEXingAIRuleSpec ruleSpecMarkdown];
    files[@"spec/enums.json"] = [FLEXingAIRuleSpec enumsJSON];
    files[@"spec/examples.json"] = [FLEXingAIRuleSpec examplesJSON];
    files[@"AI-PROMPT.md"] = [FLEXingAIRuleSpec promptMarkdown];
    if (intent.screenshot) {
        NSData *image = FLEXingAIScreenshot(windows);
        if (image) files[@"07-screenshot.jpg"] = image;
    }
    NSMutableArray *manifestFiles = [NSMutableArray array];
    NSUInteger totalBytes = 0;
    for (NSString *name in [[files allKeys] sortedArrayUsingSelector:@selector(compare:)]) {
        NSUInteger size = files[name].length;
        totalBytes += size;
        [manifestFiles addObject:@{@"path": name, @"bytes": @(size)}];
    }
    struct utsname systemInfo;
    uname(&systemInfo);
    NSDictionary *manifest = @{
        @"schemaVersion": @1, @"bundleId": NSBundle.mainBundle.bundleIdentifier ?: @"",
        @"appVersion": NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] ?: @"",
        @"iosVersion": UIDevice.currentDevice.systemVersion ?: @"", @"deviceModel": [NSString stringWithUTF8String:systemInfo.machine] ?: @"",
        @"capturedAt": [isoFormatter stringFromDate:[NSDate date]],
        @"captureId": bundle.captureId, @"captureScope": @"current-screen", @"files": manifestFiles,
        @"limits": @{@"nodes": @400, @"methods": @300, @"classes": @300},
        @"redaction": @{@"text": @(intent.privacyRedact), @"screenshot": @(intent.screenshot)},
        @"toolVersion": NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] ?: @""
    };
    files[@"00-manifest.json"] = FLEXingAIJSONData(manifest);
    bundle.files = files;
    bundle.nodeCount = viewCandidates.count;
    bundle.methodCount = methodRows.count;
    bundle.classCount = classRows.count;
    bundle.estimatedTokens = (NSUInteger)(totalBytes / 4);
    return bundle;
}

static NSData *FLEXingAIJSONData(id object) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:object options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:nil];
    return data ?: [NSData data];
}

static NSString *NSStringFromFLEXingRuleAction(FLEXingRuleAction action) {
    switch (action) {
        case FLEXingRuleActionReturnValue: return @"ReturnValue";
        case FLEXingRuleActionSkip: return @"Skip";
        case FLEXingRuleActionSetArgument: return @"SetArgument";
        case FLEXingRuleActionCallOrigThenOverride: return @"CallOrigThenOverride";
        case FLEXingRuleActionHidden: return @"Hidden";
        case FLEXingRuleActionAlphaZero: return @"AlphaZero";
        case FLEXingRuleActionDisableInteraction: return @"DisableInteraction";
        case FLEXingRuleActionRemoveFromSuperview: return @"RemoveFromSuperview";
        case FLEXingRuleActionFinishCountdown: return @"FinishCountdown";
        case FLEXingRuleActionActivateControl: return @"ActivateControl";
        case FLEXingRuleActionReclaimConstraints: return @"ReclaimConstraints";
        case FLEXingRuleActionReclaimFrame: return @"ReclaimFrame";
        case FLEXingRuleActionReclaimRowHeight: return @"ReclaimRowHeight";
        case FLEXingRuleActionFilterAdItems: return @"FilterAdItems";
        case FLEXingRuleActionAutoCleanAdSubviews: return @"AutoCleanAdSubviews";
        case FLEXingRuleActionPersistentHidden: return @"PersistentHidden";
        case FLEXingRuleActionBlockAdHosts: return @"BlockAdHosts";
        case FLEXingRuleActionSkipAdInsertion: return @"SkipAdInsertion";
        case FLEXingRuleActionInvokeAdFinish: return @"InvokeAdFinish";
        case FLEXingRuleActionCollapseAdCell: return @"CollapseAdCell";
    }
    return @"Skip";
}

static NSString *NSStringFromFLEXingRuleValueType(FLEXingRuleValueType type) {
    switch (type) {
        case FLEXingRuleValueTypeObject: return @"Object";
        case FLEXingRuleValueTypeBoolean: return @"Boolean";
        case FLEXingRuleValueTypeInteger: return @"Integer";
        case FLEXingRuleValueTypeFloating: return @"Floating";
        case FLEXingRuleValueTypeString: return @"String";
        case FLEXingRuleValueTypeNull: return @"Null";
        case FLEXingRuleValueTypeVoid: return @"Void";
    }
    return @"Void";
}

@end
