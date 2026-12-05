//
//  FLEXingAIContextBuilder.m
//  FlexPatch — 完整当前界面树 + 运行时类目录
//
//  导出目标：单个树形 JSON。视图树不评分、不截断；对象图沿 ivar/集合展开；
//  运行时类目录包含全部已加载类，并为 App/内嵌 Framework 类及对象图引用类导出完整方法、属性、ivar 和协议。
//

#import "FLEXingAIContextBuilder.h"
#import "FLEXingAIRuleSpec.h"
#import "FLEXingRuleStore.h"
#import <objc/runtime.h>
#import <dlfcn.h>
#import <math.h>
#import <sys/utsname.h>

// buildBundleWithIntent: 只在主线程同步执行，因此用进程内采集上下文保存对象图队列。
static NSMutableArray *gFLEXingAIObjectQueue;
static NSMutableSet<NSString *> *gFLEXingAIQueuedObjectPointers;
static NSMutableArray<NSDictionary *> *gFLEXingAIObjectRows;

static NSString *FLEXingAIRedactedText(NSString *text, BOOL redact);
static NSDictionary *FLEXingAIObjectSummary(id object, BOOL redact, NSMutableSet<NSString *> *referencedClasses);
static NSArray<NSDictionary *> *FLEXingAIIvarValueRows(id object, BOOL redact, NSMutableSet<NSString *> *referencedClasses);
static NSDictionary *FLEXingAIViewNode(UIView *view,
                                       NSString *parentNodeId,
                                       NSString *windowClass,
                                       NSUInteger depth,
                                       NSUInteger indexInParent,
                                       BOOL redact,
                                       NSMutableSet<NSString *> *referencedClasses,
                                       NSMutableArray<NSDictionary *> *controllers,
                                       NSMutableSet<NSString *> *controllerPointers,
                                       NSUInteger *nodeCounter);

static NSData *FLEXingAIJSONData(id object) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:object
                                                   options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
                                                     error:nil];
    return data ?: [NSData data];
}

static NSNumber *FLEXingAINumber(double value) {
    return isfinite(value) ? @(value) : @0;
}

static NSString *FLEXingAIPointer(id object) {
    return object ? [NSString stringWithFormat:@"%p", object] : @"0x0";
}

static NSString *FLEXingAIImagePathForAddress(const void *address) {
    if (!address) return @"";
    Dl_info info;
    if (!dladdr(address, &info) || !info.dli_fname) return @"";
    return [NSString stringWithUTF8String:info.dli_fname] ?: @"";
}

static NSString *FLEXingAIClassImagePath(Class cls) {
    if (!cls) return @"";
    const char *imageName = class_getImageName(cls);
    NSString *path = imageName ? ([NSString stringWithUTF8String:imageName] ?: @"") : @"";
    return path.length > 0 ? path : FLEXingAIImagePathForAddress((__bridge const void *)cls);
}

static BOOL FLEXingAIIsSystemImage(NSString *path) {
    return [path hasPrefix:@"/System/"] || [path hasPrefix:@"/usr/lib/"] ||
           [path hasPrefix:@"/Developer/"] || [path hasPrefix:@"/usr/local/"];
}

static void FLEXingAIEnqueueObject(id object) {
    if (!object || !gFLEXingAIObjectQueue || !gFLEXingAIQueuedObjectPointers) return;
    Class cls = object_getClass(object);
    BOOL isViewObject = [object isKindOfClass:UIView.class] || [object isKindOfClass:UIViewController.class];
    if (!isViewObject && FLEXingAIIsSystemImage(FLEXingAIClassImagePath(cls))) return;
    NSString *pointer = FLEXingAIPointer(object);
    if ([gFLEXingAIQueuedObjectPointers containsObject:pointer]) return;
    [gFLEXingAIQueuedObjectPointers addObject:pointer];
    [gFLEXingAIObjectQueue addObject:object];
}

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

static NSString *FLEXingAIRedactedText(NSString *text, BOOL redact) {
    if (!redact || text.length == 0) return text ?: @"";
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

static NSString *FLEXingAIColorString(UIColor *color) {
    if (!color) return @"";
    CGFloat red = 0, green = 0, blue = 0, alpha = 0;
    if ([color getRed:&red green:&green blue:&blue alpha:&alpha]) {
        return [NSString stringWithFormat:@"rgba(%.3f,%.3f,%.3f,%.3f)", red, green, blue, alpha];
    }
    CGFloat white = 0;
    if ([color getWhite:&white alpha:&alpha]) {
        return [NSString stringWithFormat:@"rgba(%.3f,%.3f,%.3f,%.3f)", white, white, white, alpha];
    }
    return NSStringFromClass(color.class);
}

static NSDictionary *FLEXingAIRectDictionary(CGRect rect) {
    return @{@"x": FLEXingAINumber(rect.origin.x), @"y": FLEXingAINumber(rect.origin.y), @"width": FLEXingAINumber(rect.size.width), @"height": FLEXingAINumber(rect.size.height)};
}

static NSArray<NSString *> *FLEXingAISuperclassChain(Class cls) {
    NSMutableArray<NSString *> *result = [NSMutableArray array];
    NSInteger depth = 0;
    while (cls && depth < 64) {
        NSString *name = NSStringFromClass(cls);
        if (name.length > 0) [result addObject:name];
        cls = class_getSuperclass(cls);
        depth++;
    }
    return result;
}

static void FLEXingAIAddClassChain(Class cls, NSMutableSet<NSString *> *referencedClasses) {
    for (NSString *name in FLEXingAISuperclassChain(cls)) [referencedClasses addObject:name];
}

static NSString *FLEXingAIAncestorSignature(UIView *view) {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    UIView *current = view.superview;
    NSInteger depth = 0;
    while (current && depth < 64) {
        [parts addObject:NSStringFromClass(current.class)];
        current = current.superview;
        depth++;
    }
    return [[[parts reverseObjectEnumerator] allObjects] componentsJoinedByString:@">"];
}

static NSInteger FLEXingAISameClassIndex(UIView *view) {
    NSInteger index = 0;
    for (UIView *sibling in view.superview.subviews) {
        if (sibling == view) return index;
        if (sibling.class == view.class) index++;
    }
    return 0;
}

static NSArray<NSString *> *FLEXingAITextsForView(UIView *view, BOOL redact) {
    NSMutableOrderedSet<NSString *> *texts = [NSMutableOrderedSet orderedSet];
    NSArray<NSString *> *keys = @[@"text", @"attributedText", @"title", @"placeholder", @"accessibilityLabel", @"accessibilityValue"];
    for (NSString *key in keys) {
        @try {
            id value = [view valueForKey:key];
            if ([value isKindOfClass:NSAttributedString.class]) value = [(NSAttributedString *)value string];
            if ([value isKindOfClass:NSString.class] && [(NSString *)value length] > 0) {
                NSString *text = FLEXingAIRedactedText(value, redact);
                if (text.length > 2000) text = [text substringToIndex:2000];
                [texts addObject:text];
            }
        } @catch (NSException *exception) {
            (void)exception;
        }
    }
    return texts.array;
}

static NSDictionary *FLEXingAIObjectSummary(id object, BOOL redact, NSMutableSet<NSString *> *referencedClasses) {
    if (!object) return @{@"kind": @"nil"};
    Class cls = object_getClass(object);
    NSString *className = NSStringFromClass(cls) ?: @"";
    FLEXingAIAddClassChain(cls, referencedClasses);
    NSMutableDictionary *result = [@{
        @"kind": @"object",
        @"className": className,
        @"pointer": FLEXingAIPointer(object)
    } mutableCopy];

    if ([object isKindOfClass:NSString.class]) {
        NSString *value = FLEXingAIRedactedText(object, redact);
        if (value.length > 4000) value = [value substringToIndex:4000];
        result[@"kind"] = @"string";
        result[@"value"] = value;
    } else if ([object isKindOfClass:NSNumber.class]) {
        result[@"kind"] = @"number";
        result[@"value"] = [object description];
    } else if ([object isKindOfClass:NSDate.class]) {
        result[@"kind"] = @"date";
        result[@"value"] = FLEXingAINumber([(NSDate *)object timeIntervalSince1970]);
    } else if ([object isKindOfClass:NSURL.class]) {
        result[@"kind"] = @"url";
        result[@"value"] = FLEXingAIRedactedText([(NSURL *)object absoluteString], redact);
    } else if ([object isKindOfClass:NSData.class]) {
        result[@"kind"] = @"data";
        result[@"length"] = @([(NSData *)object length]);
    } else if ([object isKindOfClass:UIImage.class]) {
        result[@"kind"] = @"image";
        result[@"size"] = FLEXingAIRectDictionary(CGRectMake(0, 0, [(UIImage *)object size].width, [(UIImage *)object size].height));
    } else if ([object isKindOfClass:UIColor.class]) {
        result[@"kind"] = @"color";
        result[@"value"] = FLEXingAIColorString(object);
    } else if ([object isKindOfClass:NSValue.class]) {
        result[@"kind"] = @"value";
        result[@"objCType"] = [NSString stringWithUTF8String:[(NSValue *)object objCType]] ?: @"";
    } else if ([object isKindOfClass:NSArray.class] || [object isKindOfClass:NSSet.class] || [object isKindOfClass:NSOrderedSet.class]) {
        NSArray *items = nil;
        if ([object isKindOfClass:NSArray.class]) items = object;
        else if ([object isKindOfClass:NSOrderedSet.class]) items = [(NSOrderedSet *)object array];
        else items = [(NSSet *)object allObjects];
        NSMutableArray *summaries = [NSMutableArray arrayWithCapacity:items.count];
        for (id item in items) {
            @autoreleasepool {
                [summaries addObject:FLEXingAIObjectSummary(item, redact, referencedClasses)];
            }
        }
        result[@"kind"] = @"collection";
        result[@"count"] = @(items.count);
        result[@"items"] = summaries;
    } else if ([object isKindOfClass:NSDictionary.class]) {
        NSDictionary *dictionary = object;
        NSArray *keys = dictionary.allKeys;
        NSMutableArray *entries = [NSMutableArray arrayWithCapacity:keys.count];
        for (id key in keys) {
            @autoreleasepool {
                [entries addObject:@{
                    @"key": FLEXingAIObjectSummary(key, redact, referencedClasses),
                    @"value": FLEXingAIObjectSummary(dictionary[key], redact, referencedClasses)
                }];
            }
        }
        result[@"kind"] = @"map";
        result[@"count"] = @(keys.count);
        result[@"entries"] = entries;
    } else if ([object isKindOfClass:UIView.class]) {
        result[@"kind"] = @"view";
        result[@"frame"] = FLEXingAIRectDictionary([(UIView *)object frame]);
    } else if ([object isKindOfClass:UIViewController.class]) {
        result[@"kind"] = @"viewController";
    }
    NSString *kind = result[@"kind"];
    if ([kind isEqualToString:@"object"] || [kind isEqualToString:@"view"] || [kind isEqualToString:@"viewController"]) {
        FLEXingAIEnqueueObject(object);
    }
    return result;
}

static id FLEXingAIIvarRawValue(id object, Ivar ivar, NSString *typeEncoding) {
    const char *encoding = typeEncoding.UTF8String;
    if (!encoding || encoding[0] == '\0') return @{@"kind": @"unknown"};
    const char *base = (const char *)(__bridge void *)object;
    void *pointer = (void *)(base + ivar_getOffset(ivar));
    switch (encoding[0]) {
        case '@': return object_getIvar(object, ivar);
        case '#': {
            Class cls = *(Class *)pointer;
            return cls ? NSStringFromClass(cls) : @"nil";
        }
        case ':': {
            SEL selector = *(SEL *)pointer;
            return selector ? NSStringFromSelector(selector) : @"nil";
        }
        case 'c': return @(*(char *)pointer);
        case 'C': return @(*(unsigned char *)pointer);
        case 'B': return @(*(bool *)pointer);
        case 's': return @(*(short *)pointer);
        case 'S': return @(*(unsigned short *)pointer);
        case 'i': return @(*(int *)pointer);
        case 'I': return @(*(unsigned int *)pointer);
        case 'l': return @(*(long *)pointer);
        case 'L': return @(*(unsigned long *)pointer);
        case 'q': return @(*(long long *)pointer);
        case 'Q': return @(*(unsigned long long *)pointer);
        case 'f': return FLEXingAINumber(*(float *)pointer);
        case 'd': return FLEXingAINumber(*(double *)pointer);
        case '*': {
            const char *string = *(const char **)pointer;
            return string ? ([NSString stringWithUTF8String:string] ?: @"<invalid c string>") : @"nil";
        }
        case '^': return [NSString stringWithFormat:@"%p", *(void **)pointer];
        default: return @{@"kind": @"notExpanded", @"typeEncoding": typeEncoding};
    }
}

static NSArray<NSDictionary *> *FLEXingAIIvarValueRows(id object, BOOL redact, NSMutableSet<NSString *> *referencedClasses) {
    NSMutableArray<NSDictionary *> *rows = [NSMutableArray array];
    Class cls = object_getClass(object);
    NSInteger depth = 0;
    while (cls && depth < 64) {
        unsigned int count = 0;
        Ivar *ivars = class_copyIvarList(cls, &count);
        for (unsigned int index = 0; index < count; index++) {
            @autoreleasepool {
                Ivar ivar = ivars[index];
                NSString *name = [NSString stringWithUTF8String:ivar_getName(ivar)] ?: @"";
                NSString *typeEncoding = [NSString stringWithUTF8String:ivar_getTypeEncoding(ivar)] ?: @"";
                id rawValue = FLEXingAIIvarRawValue(object, ivar, typeEncoding);
                NSDictionary *value = nil;
                if (!rawValue) value = @{@"kind": @"nil"};
                else if ([rawValue isKindOfClass:NSDictionary.class] && rawValue[@"kind"]) value = rawValue;
                else value = FLEXingAIObjectSummary(rawValue, redact, referencedClasses);
                [rows addObject:@{
                    @"ownerClassName": NSStringFromClass(cls) ?: @"",
                    @"name": name,
                    @"typeEncoding": typeEncoding,
                    @"offset": @(ivar_getOffset(ivar)),
                    @"value": value
                }];
            }
        }
        free(ivars);
        cls = class_getSuperclass(cls);
        depth++;
    }
    return rows;
}

static NSArray<NSDictionary *> *FLEXingAIMethodRows(Class cls, BOOL classMethods) {
    Class target = classMethods ? object_getClass(cls) : cls;
    unsigned int count = 0;
    Method *methods = target ? class_copyMethodList(target, &count) : NULL;
    NSMutableArray<NSDictionary *> *rows = [NSMutableArray arrayWithCapacity:count];
    for (unsigned int index = 0; index < count; index++) {
        @autoreleasepool {
            Method method = methods[index];
            SEL selector = method_getName(method);
            const char *encoding = method_getTypeEncoding(method);
            IMP implementation = method_getImplementation(method);
            [rows addObject:@{
                @"selector": NSStringFromSelector(selector) ?: @"",
                @"typeEncoding": encoding ? ([NSString stringWithUTF8String:encoding] ?: @"") : @"",
                @"argumentCount": @(method_getNumberOfArguments(method)),
                @"isClassMethod": @(classMethods),
                @"implementationImagePath": FLEXingAIImagePathForAddress((const void *)implementation)
            }];
        }
    }
    free(methods);
    [rows sortUsingComparator:^NSComparisonResult(NSDictionary *left, NSDictionary *right) {
        return [left[@"selector"] compare:right[@"selector"]];
    }];
    return rows;
}

static NSArray<NSDictionary *> *FLEXingAIPropertyRows(Class cls) {
    unsigned int count = 0;
    objc_property_t *properties = class_copyPropertyList(cls, &count);
    NSMutableArray<NSDictionary *> *rows = [NSMutableArray arrayWithCapacity:count];
    for (unsigned int index = 0; index < count; index++) {
        objc_property_t property = properties[index];
        const char *name = property_getName(property);
        const char *attributes = property_getAttributes(property);
        [rows addObject:@{
            @"name": name ? ([NSString stringWithUTF8String:name] ?: @"") : @"",
            @"attributes": attributes ? ([NSString stringWithUTF8String:attributes] ?: @"") : @""
        }];
    }
    free(properties);
    [rows sortUsingComparator:^NSComparisonResult(NSDictionary *left, NSDictionary *right) {
        return [left[@"name"] compare:right[@"name"]];
    }];
    return rows;
}

static NSArray<NSDictionary *> *FLEXingAIIvarMetadataRows(Class cls) {
    unsigned int count = 0;
    Ivar *ivars = class_copyIvarList(cls, &count);
    NSMutableArray<NSDictionary *> *rows = [NSMutableArray arrayWithCapacity:count];
    for (unsigned int index = 0; index < count; index++) {
        Ivar ivar = ivars[index];
        const char *name = ivar_getName(ivar);
        const char *encoding = ivar_getTypeEncoding(ivar);
        [rows addObject:@{
            @"name": name ? ([NSString stringWithUTF8String:name] ?: @"") : @"",
            @"typeEncoding": encoding ? ([NSString stringWithUTF8String:encoding] ?: @"") : @"",
            @"offset": @(ivar_getOffset(ivar))
        }];
    }
    free(ivars);
    [rows sortUsingComparator:^NSComparisonResult(NSDictionary *left, NSDictionary *right) {
        return [left[@"name"] compare:right[@"name"]];
    }];
    return rows;
}

static NSArray<NSString *> *FLEXingAIProtocolNames(Class cls) {
    unsigned int count = 0;
    Protocol *__unsafe_unretained *protocols = class_copyProtocolList(cls, &count);
    NSMutableArray<NSString *> *names = [NSMutableArray arrayWithCapacity:count];
    for (unsigned int index = 0; index < count; index++) {
        const char *name = protocol_getName(protocols[index]);
        if (name) [names addObject:[NSString stringWithUTF8String:name] ?: @""];
    }
    free(protocols);
    [names sortUsingSelector:@selector(compare:)];
    return names;
}

static NSDictionary *FLEXingAIClassDetails(Class cls, NSUInteger *methodCount) {
    NSArray *instanceMethods = FLEXingAIMethodRows(cls, NO);
    NSArray *classMethods = FLEXingAIMethodRows(cls, YES);
    if (methodCount) *methodCount += instanceMethods.count + classMethods.count;
    NSString *imagePath = FLEXingAIClassImagePath(cls);
    Class superclass = class_getSuperclass(cls);
    return @{
        @"className": NSStringFromClass(cls) ?: @"",
        @"superclassName": superclass ? (NSStringFromClass(superclass) ?: @"") : @"",
        @"superclassChain": FLEXingAISuperclassChain(cls),
        @"imagePath": imagePath,
        @"isSystemImage": @(FLEXingAIIsSystemImage(imagePath)),
        @"instanceSize": @(class_getInstanceSize(cls)),
        @"isView": @([cls isSubclassOfClass:UIView.class]),
        @"isViewController": @([cls isSubclassOfClass:UIViewController.class]),
        @"instanceMethods": instanceMethods,
        @"classMethods": classMethods,
        @"properties": FLEXingAIPropertyRows(cls),
        @"classProperties": FLEXingAIPropertyRows(object_getClass(cls)),
        @"ivars": FLEXingAIIvarMetadataRows(cls),
        @"protocols": FLEXingAIProtocolNames(cls)
    };
}

static NSArray<NSDictionary *> *FLEXingAIConstraintRows(UIView *view, NSMutableSet<NSString *> *referencedClasses) {
    NSMutableArray<NSDictionary *> *rows = [NSMutableArray arrayWithCapacity:view.constraints.count];
    for (NSLayoutConstraint *constraint in view.constraints) {
        id firstItem = constraint.firstItem;
        id secondItem = constraint.secondItem;
        if (firstItem) FLEXingAIAddClassChain(object_getClass(firstItem), referencedClasses);
        if (secondItem) FLEXingAIAddClassChain(object_getClass(secondItem), referencedClasses);
        [rows addObject:@{
            @"identifier": constraint.identifier ?: @"",
            @"active": @(constraint.active),
            @"relation": @(constraint.relation),
            @"firstAttribute": @(constraint.firstAttribute),
            @"secondAttribute": @(constraint.secondAttribute),
            @"multiplier": FLEXingAINumber(constraint.multiplier),
            @"constant": FLEXingAINumber(constraint.constant),
            @"priority": FLEXingAINumber(constraint.priority),
            @"firstItem": firstItem ? @{@"className": NSStringFromClass(object_getClass(firstItem)) ?: @"", @"pointer": FLEXingAIPointer(firstItem)} : [NSNull null],
            @"secondItem": secondItem ? @{@"className": NSStringFromClass(object_getClass(secondItem)) ?: @"", @"pointer": FLEXingAIPointer(secondItem)} : [NSNull null]
        }];
    }
    return rows;
}

static NSArray<NSDictionary *> *FLEXingAIGestureRows(UIView *view, NSMutableSet<NSString *> *referencedClasses) {
    NSMutableArray<NSDictionary *> *rows = [NSMutableArray arrayWithCapacity:view.gestureRecognizers.count];
    for (UIGestureRecognizer *recognizer in view.gestureRecognizers) {
        FLEXingAIAddClassChain(recognizer.class, referencedClasses);
        [rows addObject:@{
            @"className": NSStringFromClass(recognizer.class) ?: @"",
            @"pointer": FLEXingAIPointer(recognizer),
            @"name": recognizer.name ?: @"",
            @"state": @(recognizer.state),
            @"enabled": @(recognizer.enabled),
            @"cancelsTouchesInView": @(recognizer.cancelsTouchesInView)
        }];
    }
    return rows;
}

static NSDictionary *FLEXingAIControllerDetails(UIViewController *controller,
                                                BOOL redact,
                                                NSMutableSet<NSString *> *referencedClasses) {
    FLEXingAIAddClassChain(controller.class, referencedClasses);
    NSMutableArray *children = [NSMutableArray array];
    for (UIViewController *child in controller.childViewControllers) {
        FLEXingAIAddClassChain(child.class, referencedClasses);
        [children addObject:@{@"className": NSStringFromClass(child.class) ?: @"", @"pointer": FLEXingAIPointer(child), @"title": child.title ?: @""}];
    }
    return @{
        @"className": NSStringFromClass(controller.class) ?: @"",
        @"pointer": FLEXingAIPointer(controller),
        @"title": controller.title ?: @"",
        @"isViewLoaded": @(controller.isViewLoaded),
        @"view": controller.view ? @{@"className": NSStringFromClass(controller.view.class) ?: @"", @"pointer": FLEXingAIPointer(controller.view)} : [NSNull null],
        @"parentViewController": controller.parentViewController ? @{@"className": NSStringFromClass(controller.parentViewController.class) ?: @"", @"pointer": FLEXingAIPointer(controller.parentViewController)} : [NSNull null],
        @"presentedViewController": controller.presentedViewController ? @{@"className": NSStringFromClass(controller.presentedViewController.class) ?: @"", @"pointer": FLEXingAIPointer(controller.presentedViewController)} : [NSNull null],
        @"presentingViewController": controller.presentingViewController ? @{@"className": NSStringFromClass(controller.presentingViewController.class) ?: @"", @"pointer": FLEXingAIPointer(controller.presentingViewController)} : [NSNull null],
        @"navigationController": controller.navigationController ? @{@"className": NSStringFromClass(controller.navigationController.class) ?: @"", @"pointer": FLEXingAIPointer(controller.navigationController)} : [NSNull null],
        @"tabBarController": controller.tabBarController ? @{@"className": NSStringFromClass(controller.tabBarController.class) ?: @"", @"pointer": FLEXingAIPointer(controller.tabBarController)} : [NSNull null],
        @"children": children,
        @"ivarValues": FLEXingAIIvarValueRows(controller, redact, referencedClasses)
    };
}

static NSArray<NSDictionary *> *FLEXingAIResponderChain(UIView *view, NSMutableSet<NSString *> *referencedClasses) {
    NSMutableArray<NSDictionary *> *rows = [NSMutableArray array];
    UIResponder *responder = view.nextResponder;
    NSInteger depth = 0;
    while (responder && depth < 64) {
        FLEXingAIAddClassChain(object_getClass(responder), referencedClasses);
        [rows addObject:@{
            @"className": NSStringFromClass(object_getClass(responder)) ?: @"",
            @"pointer": FLEXingAIPointer(responder),
            @"isView": @([responder isKindOfClass:UIView.class]),
            @"isViewController": @([responder isKindOfClass:UIViewController.class])
        }];
        responder = responder.nextResponder;
        depth++;
    }
    return rows;
}

static NSDictionary *FLEXingAIViewNode(UIView *view,
                                       NSString *parentNodeId,
                                       NSString *windowClass,
                                       NSUInteger depth,
                                       NSUInteger indexInParent,
                                       BOOL redact,
                                       NSMutableSet<NSString *> *referencedClasses,
                                       NSMutableArray<NSDictionary *> *controllers,
                                       NSMutableSet<NSString *> *controllerPointers,
                                       NSUInteger *nodeCounter) {
    NSString *nodeId = [NSString stringWithFormat:@"v%lu", (unsigned long)(++(*nodeCounter))];
    Class cls = view.class;
    FLEXingAIAddClassChain(cls, referencedClasses);

    UIResponder *responder = view.nextResponder;
    NSInteger responderDepth = 0;
    while (responder && responderDepth < 64) {
        if ([responder isKindOfClass:UIViewController.class]) {
            NSString *pointer = FLEXingAIPointer(responder);
            if (![controllerPointers containsObject:pointer]) {
                [controllerPointers addObject:pointer];
                [controllers addObject:FLEXingAIControllerDetails((UIViewController *)responder, redact, referencedClasses)];
            }
            break;
        }
        responder = responder.nextResponder;
        responderDepth++;
    }

    NSMutableArray<NSDictionary *> *children = [NSMutableArray arrayWithCapacity:view.subviews.count];
    NSUInteger childIndex = 0;
    for (UIView *subview in view.subviews) {
        @autoreleasepool {
            if (!FLEXingAIIsOwnView(subview)) {
                [children addObject:FLEXingAIViewNode(subview,
                                                       nodeId,
                                                       windowClass,
                                                       depth + 1,
                                                       childIndex,
                                                       redact,
                                                       referencedClasses,
                                                       controllers,
                                                       controllerPointers,
                                                       nodeCounter)];
            }
            childIndex++;
        }
    }

    CALayer *layer = view.layer;
    NSMutableDictionary *node = [@{
        @"nodeId": nodeId,
        @"parentNodeId": parentNodeId ?: @"",
        @"depth": @(depth),
        @"indexInParent": @(indexInParent),
        @"pointer": FLEXingAIPointer(view),
        @"className": NSStringFromClass(cls) ?: @"",
        @"superclassChain": FLEXingAISuperclassChain(cls),
        @"frame": FLEXingAIRectDictionary(view.frame),
        @"bounds": FLEXingAIRectDictionary(view.bounds),
        @"center": @{@"x": FLEXingAINumber(view.center.x), @"y": FLEXingAINumber(view.center.y)},
        @"hidden": @(view.hidden),
        @"alpha": FLEXingAINumber(view.alpha),
        @"opaque": @(view.opaque),
        @"clipsToBounds": @(view.clipsToBounds),
        @"userInteractionEnabled": @(view.userInteractionEnabled),
        @"tag": @(view.tag),
        @"backgroundColor": FLEXingAIColorString(view.backgroundColor),
        @"accessibilityIdentifier": view.accessibilityIdentifier ?: @"",
        @"accessibilityLabel": FLEXingAIRedactedText(view.accessibilityLabel, redact),
        @"texts": FLEXingAITextsForView(view, redact),
        @"layer": @{
            @"className": NSStringFromClass(layer.class) ?: @"",
            @"frame": FLEXingAIRectDictionary(layer.frame),
            @"bounds": FLEXingAIRectDictionary(layer.bounds),
            @"zPosition": FLEXingAINumber(layer.zPosition),
            @"cornerRadius": FLEXingAINumber(layer.cornerRadius),
            @"masksToBounds": @(layer.masksToBounds),
            @"opacity": FLEXingAINumber(layer.opacity),
            @"backgroundColor": layer.backgroundColor ? FLEXingAIColorString([UIColor colorWithCGColor:layer.backgroundColor]) : @""
        },
        @"constraints": FLEXingAIConstraintRows(view, referencedClasses),
        @"gestureRecognizers": FLEXingAIGestureRows(view, referencedClasses),
        @"responderChain": FLEXingAIResponderChain(view, referencedClasses),
        @"ivarValues": FLEXingAIIvarValueRows(view, redact, referencedClasses),
        @"targeting": @{
            @"ancestorSignature": FLEXingAIAncestorSignature(view),
            @"windowClass": windowClass ?: @"",
            @"sameClassIndex": @(FLEXingAISameClassIndex(view)),
            @"siblingIndexTargeting": @YES,
            @"preciseTargeting": @YES
        },
        @"children": children
    } mutableCopy];
    return node;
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
    for (NSNumber *quality in @[@0.6, @0.5, @0.4]) {
        if (result.length <= 800 * 1024) break;
        result = UIImageJPEGRepresentation(image, quality.doubleValue);
    }
    return result;
}

@implementation FLEXingAIContextBundle
@end

@implementation FLEXingAIContextBuilder

+ (FLEXingAIContextBundle *)buildBundleWithIntent:(FLEXingAICaptureIntent *)intent {
    NSAssert([NSThread isMainThread], @"FLEXingAIContextBuilder 必须在主线程采集 UIKit 视图树");
    intent = intent ?: [FLEXingAICaptureIntent new];
    FLEXingAIContextBundle *bundle = [FLEXingAIContextBundle new];

    NSDateFormatter *dateFormatter = [[NSDateFormatter alloc] init];
    dateFormatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    dateFormatter.dateFormat = @"yyyyMMdd-HHmmss";
    NSDateFormatter *isoFormatter = [[NSDateFormatter alloc] init];
    isoFormatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    isoFormatter.dateFormat = @"yyyy-MM-dd'T'HH:mm:ssZ";
    bundle.captureId = [NSString stringWithFormat:@"cap-%@-%@", [dateFormatter stringFromDate:[NSDate date]],
                        [[[[NSUUID UUID] UUIDString] substringToIndex:4] uppercaseString]];

    NSArray<UIWindow *> *windows = FLEXingAIAppWindows();
    gFLEXingAIObjectQueue = [NSMutableArray array];
    gFLEXingAIQueuedObjectPointers = [NSMutableSet set];
    gFLEXingAIObjectRows = [NSMutableArray array];
    NSMutableSet<NSString *> *referencedClasses = [NSMutableSet set];
    NSMutableArray<NSDictionary *> *controllers = [NSMutableArray array];
    NSMutableSet<NSString *> *controllerPointers = [NSMutableSet set];
    NSMutableArray<NSDictionary *> *windowNodes = [NSMutableArray arrayWithCapacity:windows.count];
    NSUInteger nodeCounter = 0;
    for (UIWindow *window in windows) {
        @autoreleasepool {
            FLEXingAIAddClassChain(window.class, referencedClasses);
            [windowNodes addObject:FLEXingAIViewNode(window,
                                                     @"",
                                                     NSStringFromClass(window.class) ?: @"",
                                                     0,
                                                     0,
                                                     intent.privacyRedact,
                                                     referencedClasses,
                                                     controllers,
                                                     controllerPointers,
                                                     &nodeCounter)];
        }
    }

    // 展开从视图/VC ivar 与集合元素可达的 App/Framework 对象；每个指针只展开一次，避免环。
    NSUInteger objectHead = 0;
    while (objectHead < gFLEXingAIObjectQueue.count) {
        @autoreleasepool {
            id object = gFLEXingAIObjectQueue[objectHead++];
            Class cls = object_getClass(object);
            FLEXingAIAddClassChain(cls, referencedClasses);
            [gFLEXingAIObjectRows addObject:@{
                @"objectId": FLEXingAIPointer(object),
                @"className": NSStringFromClass(cls) ?: @"",
                @"pointer": FLEXingAIPointer(object),
                @"imagePath": FLEXingAIClassImagePath(cls),
                @"ivarValues": FLEXingAIIvarValueRows(object, intent.privacyRedact, referencedClasses)
            }];
        }
    }

    unsigned int loadedClassCount = 0;
    Class *loadedClasses = objc_copyClassList(&loadedClassCount);
    NSMutableArray<NSMutableDictionary *> *loadedClassIndex = [NSMutableArray arrayWithCapacity:loadedClassCount];
    NSMutableDictionary<NSString *, NSValue *> *classObjects = [NSMutableDictionary dictionary];
    for (unsigned int index = 0; index < loadedClassCount; index++) {
        @autoreleasepool {
            Class cls = loadedClasses[index];
            NSString *className = NSStringFromClass(cls);
            if (className.length == 0) continue;
            NSString *imagePath = FLEXingAIClassImagePath(cls);
            Class superclass = class_getSuperclass(cls);
            classObjects[className] = [NSValue valueWithPointer:(__bridge const void *)cls];
            NSMutableDictionary *entry = [@{
                @"className": className,
                @"superclassName": superclass ? (NSStringFromClass(superclass) ?: @"") : @"",
                @"imagePath": imagePath,
                @"isSystemImage": @(FLEXingAIIsSystemImage(imagePath))
            } mutableCopy];
            [loadedClassIndex addObject:entry];
        }
    }
    free(loadedClasses);
    [loadedClassIndex sortUsingComparator:^NSComparisonResult(NSDictionary *left, NSDictionary *right) {
        return [left[@"className"] compare:right[@"className"]];
    }];

    NSMutableSet<NSString *> *detailedClassNames = [referencedClasses mutableCopy];
    for (NSDictionary *entry in loadedClassIndex) {
        if (![entry[@"isSystemImage"] boolValue]) [detailedClassNames addObject:entry[@"className"]];
    }
    NSArray<NSString *> *sortedDetailedNames = [detailedClassNames.allObjects sortedArrayUsingSelector:@selector(compare:)];
    for (NSMutableDictionary *entry in loadedClassIndex) {
        entry[@"hasDetailedMetadata"] = @([detailedClassNames containsObject:entry[@"className"]]);
    }
    NSMutableArray<NSDictionary *> *detailedClasses = [NSMutableArray arrayWithCapacity:sortedDetailedNames.count];
    NSUInteger methodCount = 0;
    for (NSString *className in sortedDetailedNames) {
        @autoreleasepool {
            NSValue *value = classObjects[className];
            Class cls = value ? (__bridge Class)[value pointerValue] : NSClassFromString(className);
            if (!cls) continue;
            [detailedClasses addObject:FLEXingAIClassDetails(cls, &methodCount)];
        }
    }

    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    NSArray<FLEXingRule *> *existingRules = [[FLEXingRuleStore sharedStore] localRulesForBundle:bundleID] ?: @[];
    NSMutableArray *existingRuleDictionaries = [NSMutableArray arrayWithCapacity:existingRules.count];
    for (FLEXingRule *rule in existingRules) [existingRuleDictionaries addObject:[rule toDictionary]];

    FLEXingAICaptureIntent *exportIntent = [intent copy];
    if (intent.privacyRedact) {
        exportIntent.freeText = FLEXingAIRedactedText(intent.freeText, YES);
        exportIntent.pageName = FLEXingAIRedactedText(intent.pageName, YES);
        exportIntent.timing = FLEXingAIRedactedText(intent.timing, YES);
        exportIntent.anchorText = FLEXingAIRedactedText(intent.anchorText, YES);
        NSMutableArray *visualCues = [NSMutableArray arrayWithCapacity:intent.visualCues.count];
        NSMutableArray *negativeCues = [NSMutableArray arrayWithCapacity:intent.negativeCues.count];
        NSMutableArray *classCues = [NSMutableArray arrayWithCapacity:intent.classCues.count];
        for (NSString *cue in intent.visualCues) [visualCues addObject:FLEXingAIRedactedText(cue, YES)];
        for (NSString *cue in intent.negativeCues) [negativeCues addObject:FLEXingAIRedactedText(cue, YES)];
        for (NSString *cue in intent.classCues) [classCues addObject:FLEXingAIRedactedText(cue, YES)];
        exportIntent.visualCues = visualCues;
        exportIntent.negativeCues = negativeCues;
        exportIntent.classCues = classCues;
    }

    struct utsname systemInfo;
    uname(&systemInfo);
    NSMutableDictionary *root = [NSMutableDictionary dictionary];
    root[@"format"] = @"FlexPatchAIAnalysisTree";
    root[@"schemaVersion"] = @2;
    root[@"capture"] = @{
        @"captureId": bundle.captureId,
        @"capturedAt": [isoFormatter stringFromDate:[NSDate date]],
        @"bundleId": bundleID,
        @"appVersion": NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] ?: @"",
        @"iosVersion": UIDevice.currentDevice.systemVersion ?: @"",
        @"deviceModel": [NSString stringWithUTF8String:systemInfo.machine] ?: @"",
        @"captureScope": @"all-foreground-app-windows",
        @"redaction": @{@"text": @(intent.privacyRedact), @"ivarStrings": @(intent.privacyRedact)}
    };
    root[@"intent"] = exportIntent.dictionaryRepresentation;
    root[@"viewTree"] = @{
        @"windowCount": @(windowNodes.count),
        @"nodeCount": @(nodeCounter),
        @"windows": windowNodes,
        @"viewControllers": controllers
    };
    root[@"objectGraph"] = @{
        @"objectCount": @(gFLEXingAIObjectRows.count),
        @"objects": gFLEXingAIObjectRows
    };
    root[@"runtime"] = @{
        @"loadedClassCount": @(loadedClassIndex.count),
        @"detailedClassCount": @(detailedClasses.count),
        @"methodCount": @(methodCount),
        @"loadedClasses": loadedClassIndex,
        @"detailedClasses": detailedClasses
    };
    root[@"existingRules"] = existingRuleDictionaries;
    root[@"ruleGuide"] = [FLEXingAIRuleSpec guideDictionary];
    if (intent.screenshot) {
        NSData *image = FLEXingAIScreenshot(windows);
        if (image) root[@"screenshot"] = @{@"mimeType": @"image/jpeg", @"base64": [image base64EncodedStringWithOptions:0]};
    }

    bundle.rootObject = root;
    bundle.nodeCount = nodeCounter;
    bundle.methodCount = methodCount;
    bundle.classCount = detailedClasses.count;
    bundle.loadedClassCount = loadedClassIndex.count;
    bundle.objectCount = gFLEXingAIObjectRows.count;
    gFLEXingAIObjectQueue = nil;
    gFLEXingAIQueuedObjectPointers = nil;
    gFLEXingAIObjectRows = nil;
    return bundle;
}

+ (NSData *)dataForBundle:(FLEXingAIContextBundle *)bundle {
    if (!bundle.rootObject) return [NSData data];
    NSData *data = FLEXingAIJSONData(bundle.rootObject);
    bundle.analysisData = data;
    bundle.estimatedTokens = (NSUInteger)(data.length / 4);
    return data;
}

@end
