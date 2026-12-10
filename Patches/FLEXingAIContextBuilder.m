//
//  FLEXingAIContextBuilder.m
//  FlexPatch — 完整当前界面树 + 运行时类目录（分阶段安全采集）
//
//  设计要点（针对 1.3.x 的卡死 / SIGBUS 闪退）：
//  1. 绝不对任意 ivar 的对象值解引用。旧实现用 object_getIvar 把裸内存当作 id，
//     再 NSStringFromClass(object_getClass(...)) 触发野指针崩溃（崩溃地址落在
//     未映射的 GPU Carveout 区）。现在只按 typeEncoding 做「声明式」读取：
//     对象值仅输出声明类名 + 指针地址，基本类型才读取数值。
//  2. 删除对 NSArray/NSSet/NSDictionary 的无界递归展开（旧栈中同一函数连续出现
//     两次即递归帧），从根上消除组合爆炸与 pmap_enter 资源耗尽。
//  3. 视图树改为显式栈迭代 + 分批让出主线程，节点 / 深度 / 子节点均有硬上限。
//  4. 详细类只对「关注类 + 视图树引用类 + 主程序类」导出，系统类仅给方法证据；
//     类方法不再逐 IMP 调用 dladdr（旧实现几万次符号查找）。
//  5. JSON 使用紧凑序列化，不再 PrettyPrinted + SortedKeys。
//

#import "FLEXingAIContextBuilder.h"
#import "FLEXingAIRuleSpec.h"
#import "FLEXingRuleStore.h"
#import "Shared/FLEXingExternalAdLexicon.h"
#import <objc/runtime.h>
#import <dlfcn.h>
#import <math.h>
#import <sys/utsname.h>
#import <ctype.h>
#import <string.h>

#pragma mark - 采集预算（集中定义，便于按机型调整）

static const NSUInteger kFLEXingAIMaxViewNodes          = 2500;
static const NSUInteger kFLEXingAIMaxViewDepth          = 30;
static const NSUInteger kFLEXingAIMaxChildrenPerNode    = 200;
static const NSUInteger kFLEXingAIMaxConstraintRows     = 20;
static const NSUInteger kFLEXingAIMaxGestureRows        = 12;
static const NSUInteger kFLEXingAIMaxResponderRows      = 16;
static const NSUInteger kFLEXingAIMaxIvarRows           = 40;
static const NSUInteger kFLEXingAIMaxStringLength       = 500;
static const NSUInteger kFLEXingAIMaxObjects            = 300;
// 详细类上限：广告链路类（信息流广告的整族样式视图 + 自营广告 SDK 模块）动辄四五百个，
// 400 会把它们全部挤出去，导出包里只剩「当前页采样到的那几个视图类」，数据层
// （ViewModel / SectionController / Adapter）一个都拿不到，等于无法定位广告插入点。
static const NSUInteger kFLEXingAIMaxDetailedClasses    = 900;
static const NSUInteger kFLEXingAIMaxSystemEvidence     = 120;
static const NSUInteger kFLEXingAIMaxMethodRows         = 2000;
static const NSUInteger kFLEXingAIMaxPropertyRows       = 120;
static const NSUInteger kFLEXingAIMaxIvarMetaRows       = 120;
static const NSUInteger kFLEXingAIMaxProtocolRows       = 60;
static const NSUInteger kFLEXingAIViewBatchSize         = 40;
static const NSUInteger kFLEXingAIClassBatchSize        = 20;
/// 单个「广告模块」最多补多少个类：自营广告 SDK 的模块体量通常 300~600 个类
/// （虎扑 HCADManager 是 459 个），留这个上限只防极端 App 把整个模块塞进来。
static const NSUInteger kFLEXingAIMaxAdChainClasses     = 600;

// 可选阶段：类引用图。只扫非系统类，硬预算 + 每批 10 类让出主线程；
// 目标是补「持有广告 SDK 对象但类名不像广告」的宿主类，不是全类表穷举。
static const NSUInteger kFLEXingAIMaxRefTargets         = 24;
static const NSUInteger kFLEXingAIMaxRefScanClasses     = 800;
static const NSUInteger kFLEXingAIRefBatchSize          = 10;
static const NSUInteger kFLEXingAIMaxRefRows            = 120;
static const NSUInteger kFLEXingAIMaxRefTypeRows        = 30;

/// 定义在文件后部（自诊断一节），这里先声明，供类索引阶段挑选广告链路类使用。
static BOOL FLEXingAILooksLikeAdClass(NSString *name);

#pragma mark - 基础工具

static NSData *FLEXingAIJSONData(id object) {
    @try {
        NSData *data = [NSJSONSerialization dataWithJSONObject:object options:0 error:NULL];
        return data ?: [NSData data];
    } @catch (NSException *exception) {
        return [NSData data];
    }
}

static NSNumber *FLEXingAINumber(double value) {
    return isfinite(value) ? @(value) : @0;
}

/// 仅用于已知有效的对象（UIView / UIViewController / UIGestureRecognizer 等）。
static NSString *FLEXingAIPointer(id object) {
    return object ? [NSString stringWithFormat:@"%p", object] : @"0x0";
}

/// 仅输出裸指针地址，绝不解引用。用于 ivar 中的对象值。
static NSString *FLEXingAIRawPointer(void *raw) {
    return [NSString stringWithFormat:@"%p", raw];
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

static BOOL FLEXingAIIsOwnView(UIView *view) {
    NSString *name = NSStringFromClass(view.class) ?: @"";
    return [name hasPrefix:@"FLEX"] || [name hasPrefix:@"FlexPatch"];
}

static NSArray<UIWindow *> *FLEXingAIAppWindows(void) {
    NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
    @try {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes.allObjects) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            if (scene.activationState != UISceneActivationStateForegroundActive) continue;
            for (UIWindow *window in ((UIWindowScene *)scene).windows) {
                if (![window isKindOfClass:UIWindow.class]) continue;
                if (window.hidden || window.alpha <= 0.01 || FLEXingAIIsOwnView(window)) continue;
                [windows addObject:window];
            }
        }
    } @catch (NSException *exception) {
    }
    if (windows.count == 0) {
        @try {
            for (UIWindow *window in UIApplication.sharedApplication.windows) {
                if (!window.hidden && window.alpha > 0.01 && !FLEXingAIIsOwnView(window)) [windows addObject:window];
            }
        } @catch (NSException *exception) {
        }
    }
    return windows;
}

static NSString *FLEXingAIRedactedText(NSString *text, BOOL redact) {
    if (text.length == 0) return @"";
    NSString *value = text;
    if (value.length > 20000) value = [value substringToIndex:20000];
    if (!redact) {
        return value.length > kFLEXingAIMaxStringLength ? [value substringToIndex:kFLEXingAIMaxStringLength] : value;
    }
    @try {
        static NSRegularExpression *email, *phone, *digits, *identifier;
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{
            email = [NSRegularExpression regularExpressionWithPattern:@"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}" options:0 error:NULL];
            phone = [NSRegularExpression regularExpressionWithPattern:@"(?<!\\d)(?:\\+?86[ -]?)?1[3-9]\\d{9}(?!\\d)" options:0 error:NULL];
            digits = [NSRegularExpression regularExpressionWithPattern:@"(?<!\\d)\\d{12,}(?!\\d)" options:0 error:NULL];
            identifier = [NSRegularExpression regularExpressionWithPattern:@"(?<!\\d)\\d{17}[0-9Xx](?!\\d)" options:0 error:NULL];
        });
        NSString *result = [identifier stringByReplacingMatchesInString:value options:0 range:NSMakeRange(0, value.length) withTemplate:@"***"];
        result = [email stringByReplacingMatchesInString:result options:0 range:NSMakeRange(0, result.length) withTemplate:@"***"];
        result = [phone stringByReplacingMatchesInString:result options:0 range:NSMakeRange(0, result.length) withTemplate:@"***"];
        result = [digits stringByReplacingMatchesInString:result options:0 range:NSMakeRange(0, result.length) withTemplate:@"***"];
        value = result;
    } @catch (NSException *exception) {
    }
    return value.length > kFLEXingAIMaxStringLength ? [value substringToIndex:kFLEXingAIMaxStringLength] : value;
}

static NSString *FLEXingAIColorString(UIColor *color) {
    if (!color) return @"";
    @try {
        CGFloat red = 0, green = 0, blue = 0, alpha = 0;
        if ([color getRed:&red green:&green blue:&blue alpha:&alpha]) {
            return [NSString stringWithFormat:@"rgba(%.3f,%.3f,%.3f,%.3f)", red, green, blue, alpha];
        }
        CGFloat white = 0;
        if ([color getWhite:&white alpha:&alpha]) {
            return [NSString stringWithFormat:@"rgba(%.3f,%.3f,%.3f,%.3f)", white, white, white, alpha];
        }
        return NSStringFromClass(color.class) ?: @"";
    } @catch (NSException *exception) {
        return @"";
    }
}

static NSDictionary *FLEXingAIRectDictionary(CGRect rect) {
    return @{@"x": FLEXingAINumber(rect.origin.x), @"y": FLEXingAINumber(rect.origin.y),
             @"width": FLEXingAINumber(rect.size.width), @"height": FLEXingAINumber(rect.size.height)};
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
        [parts addObject:NSStringFromClass(current.class) ?: @""];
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

/// 按已知 UIKit 类型安全读取文本，不再对任意 UIView 盲目 valueForKey:
/// （旧实现每个节点抛多次 NSUnknownKeyException，是主线程 CPU 热点之一）。
static NSArray<NSString *> *FLEXingAITextsForView(UIView *view, BOOL redact) {
    NSMutableOrderedSet<NSString *> *texts = [NSMutableOrderedSet orderedSet];
    void (^add)(id) = ^(id value) {
        if ([value isKindOfClass:NSAttributedString.class]) value = [(NSAttributedString *)value string];
        if ([value isKindOfClass:NSString.class] && [(NSString *)value length] > 0) {
            NSString *text = FLEXingAIRedactedText(value, redact);
            [texts addObject:text];
        }
    };
    @try {
        if ([view isKindOfClass:UILabel.class]) {
            add([(UILabel *)view text]);
            add([(UILabel *)view attributedText]);
        } else if ([view isKindOfClass:UITextField.class]) {
            add([(UITextField *)view text]);
            add([(UITextField *)view attributedText]);
            add([(UITextField *)view placeholder]);
        } else if ([view isKindOfClass:UITextView.class]) {
            add([(UITextView *)view text]);
            add([(UITextView *)view attributedText]);
        } else if ([view isKindOfClass:UIButton.class]) {
            add([(UIButton *)view currentTitle]);
            add([[(UIButton *)view titleLabel] text]);
        }
        add(view.accessibilityLabel);
        add(view.accessibilityValue);
    } @catch (NSException *exception) {
    }
    return texts.array;
}

/// 从 ivar 的类型编码里取声明类名：@"UILabel" / @"<NSCopying>" / @? / @
/// 只做字符串解析，不接触对象内存。
/// 截图是可选耗时项，默认关闭；失败时安全返回 nil。
static NSData *FLEXingAIScreenshot(NSArray<UIWindow *> *windows) {
    if (windows.count == 0) return nil;
    @try {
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
        NSData *result = UIImageJPEGRepresentation(image, 0.6);
        return result.length <= 800 * 1024 ? result : nil;
    } @catch (NSException *exception) {
        return nil;
    }
}

/// 类型编码里是否精确提到某个类名（前后必须是非标识符字符）。
/// 直接用 containsString 会把 AD 命中 Adapter/Address，污染整个引用图。
static BOOL FLEXingAIEncodingMentionsClass(const char *encoding, NSString *className) {
    if (encoding == NULL || className.length == 0) return NO;
    const char *needle = className.UTF8String;
    size_t length = strlen(needle);
    const char *cursor = encoding;
    while ((cursor = strstr(cursor, needle)) != NULL) {
        char before = (cursor > encoding) ? cursor[-1] : '\0';
        char after = cursor[length];
        BOOL leftOK = !(isalnum((unsigned char)before) || before == '_');
        BOOL rightOK = !(isalnum((unsigned char)after) || after == '_');
        if (leftOK && rightOK) return YES;
        cursor += length;
    }
    return NO;
}

static NSString *FLEXingAIDeclaredClassFromEncoding(NSString *encoding) {
    if (encoding.length < 2 || ![encoding hasPrefix:@"@"]) return @"";
    NSString *inner = [encoding substringFromIndex:1];
    inner = [inner stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"\"<>"]];
    if (inner.length == 0 || [inner isEqualToString:@"?"]) return @"";
    return inner;
}

/// 安全的 ivar 值读取：对象类型只输出声明类名与裸指针地址，绝不解引用；
/// 基本类型从对象自身内存读取数值（对象本身有效，故安全）。
static NSDictionary *FLEXingAIIvarValueDictionary(id object, Ivar ivar) {
    NSString *encoding = [NSString stringWithUTF8String:ivar_getTypeEncoding(ivar)] ?: @"@";
    NSMutableDictionary *result = [@{@"declaredClassName": FLEXingAIDeclaredClassFromEncoding(encoding)} mutableCopy];
    const char *c = encoding.UTF8String;
    if (!c || c[0] == '\0') {
        result[@"kind"] = @"unknown";
        return result;
    }
    @try {
        void *base = (__bridge void *)object;
        void *slot = (void *)((uint8_t *)base + ivar_getOffset(ivar));
        switch (c[0]) {
            case '@': {
                void *raw = *(void **)slot;
                result[@"kind"] = @"object";
                result[@"pointer"] = FLEXingAIRawPointer(raw);
                result[@"isNil"] = @(raw == NULL);
                break;
            }
            case '#': {
                void *raw = *(void **)slot;
                result[@"kind"] = @"class";
                result[@"pointer"] = FLEXingAIRawPointer(raw);
                break;
            }
            case ':': {
                void *raw = *(void **)slot;
                result[@"kind"] = @"selector";
                result[@"pointer"] = FLEXingAIRawPointer(raw);
                break;
            }
            case '*': {
                void *raw = *(void **)slot;
                result[@"kind"] = @"cString";
                result[@"pointer"] = FLEXingAIRawPointer(raw);
                break;
            }
            case '^': {
                void *raw = *(void **)slot;
                result[@"kind"] = @"pointer";
                result[@"pointer"] = FLEXingAIRawPointer(raw);
                break;
            }
            case 'c': result[@"kind"] = @"number"; result[@"value"] = @(*(char *)slot); break;
            case 'C': result[@"kind"] = @"number"; result[@"value"] = @(*(unsigned char *)slot); break;
            case 'B': result[@"kind"] = @"number"; result[@"value"] = @(*(bool *)slot); break;
            case 's': result[@"kind"] = @"number"; result[@"value"] = @(*(short *)slot); break;
            case 'S': result[@"kind"] = @"number"; result[@"value"] = @(*(unsigned short *)slot); break;
            case 'i': result[@"kind"] = @"number"; result[@"value"] = @(*(int *)slot); break;
            case 'I': result[@"kind"] = @"number"; result[@"value"] = @(*(unsigned int *)slot); break;
            case 'l': result[@"kind"] = @"number"; result[@"value"] = @(*(long *)slot); break;
            case 'L': result[@"kind"] = @"number"; result[@"value"] = @(*(unsigned long *)slot); break;
            case 'q': result[@"kind"] = @"number"; result[@"value"] = @(*(long long *)slot); break;
            case 'Q': result[@"kind"] = @"number"; result[@"value"] = @(*(unsigned long long *)slot); break;
            case 'f': result[@"kind"] = @"number"; result[@"value"] = FLEXingAINumber(*(float *)slot); break;
            case 'd': result[@"kind"] = @"number"; result[@"value"] = FLEXingAINumber(*(double *)slot); break;
            default:
                result[@"kind"] = @"notExpanded";
                result[@"typeEncoding"] = encoding;
                break;
        }
    } @catch (NSException *exception) {
        result[@"kind"] = @"unreadable";
    }
    return result;
}

#pragma mark - 活跃会话持有（避免 block 循环引用导致提前释放）

static NSMutableSet *gFLEXingAIActiveSessions;

#pragma mark - 采集会话

@interface FLEXingAICaptureSession : NSObject

@property (nonatomic, strong) FLEXingAICaptureIntent *intent;
@property (nonatomic, copy) FLEXingAICaptureProgressBlock progress;
@property (nonatomic, copy) FLEXingAICaptureCancelBlock cancelCheck;
@property (nonatomic, copy) FLEXingAICaptureCompletionBlock completion;

@property (nonatomic, strong) FLEXingAIContextBundle *bundle;
@property (nonatomic, strong) NSDate *startDate;
@property (nonatomic) FLEXingAICapturePhase phase;
@property (nonatomic) BOOL cancelRequested;
@property (nonatomic) BOOL finished;
@property (nonatomic) NSMutableArray<NSString *> *limitNotes;

@property (nonatomic, copy) NSArray<UIWindow *> *windows;
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *windowNodes;
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *viewStack;
@property (nonatomic) NSUInteger nodeCounter;
@property (nonatomic) NSUInteger viewTotalEstimate;
@property (nonatomic, strong) NSMutableSet<NSString *> *referencedClasses;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *controllers;
@property (nonatomic, strong) NSMutableSet<NSString *> *controllerPointers;

@property (nonatomic, strong) NSMutableArray<NSDictionary *> *objectRows;
@property (nonatomic, strong) NSMutableSet<NSString *> *objectPointers;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *focusNodes;

@property (nonatomic, strong) NSMutableArray<NSDictionary *> *loadedClassIndex;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSValue *> *classObjects;
@property (nonatomic, copy) NSArray<NSString *> *detailedNames;
@property (nonatomic, copy) NSArray<NSString *> *adChainNames;
@property (nonatomic, copy) NSArray<NSString *> *systemEvidenceNames;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *detailedClasses;
@property (nonatomic) NSUInteger detailedHead;
@property (nonatomic) NSUInteger methodCount;

// 可选阶段：类引用图
@property (nonatomic, copy) NSArray<NSString *> *refTargets;
@property (nonatomic, copy) NSArray<NSString *> *refScanNames;
@property (nonatomic) NSUInteger refHead;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *refByTarget;

@property (nonatomic, strong) NSDateFormatter *dateFormatter;
@property (nonatomic, strong) NSDateFormatter *isoFormatter;

- (instancetype)initWithIntent:(FLEXingAICaptureIntent *)intent
                      progress:(FLEXingAICaptureProgressBlock)progress
                   cancelCheck:(FLEXingAICaptureCancelBlock)cancelCheck
                    completion:(FLEXingAICaptureCompletionBlock)completion;
- (void)start;

@end

@implementation FLEXingAICaptureSession

- (instancetype)initWithIntent:(FLEXingAICaptureIntent *)intent
                      progress:(FLEXingAICaptureProgressBlock)progress
                   cancelCheck:(FLEXingAICaptureCancelBlock)cancelCheck
                    completion:(FLEXingAICaptureCompletionBlock)completion {
    self = [super init];
    if (self) {
        _intent = intent ?: [FLEXingAICaptureIntent new];
        _progress = [progress copy];
        _cancelCheck = [cancelCheck copy];
        _completion = [completion copy];
        _startDate = [NSDate date];
        _phase = FLEXingAICapturePhasePreparing;
        _limitNotes = [NSMutableArray array];

        _windowNodes = [NSMutableArray array];
        _viewStack = [NSMutableArray array];
        _referencedClasses = [NSMutableSet set];
        _controllers = [NSMutableArray array];
        _controllerPointers = [NSMutableSet set];
        _objectRows = [NSMutableArray array];
        _objectPointers = [NSMutableSet set];
        _focusNodes = [NSMutableArray array];
        _loadedClassIndex = [NSMutableArray array];
        _classObjects = [NSMutableDictionary dictionary];
        _detailedClasses = [NSMutableArray array];
        _detailedNames = @[];
        _adChainNames = @[];
        _systemEvidenceNames = @[];
        _refTargets = @[];
        _refScanNames = @[];
        _refByTarget = [NSMutableDictionary dictionary];

        _dateFormatter = [[NSDateFormatter alloc] init];
        _dateFormatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        _dateFormatter.dateFormat = @"yyyyMMdd-HHmmss";
        _isoFormatter = [[NSDateFormatter alloc] init];
        _isoFormatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        _isoFormatter.dateFormat = @"yyyy-MM-dd'T'HH:mm:ssZ";
    }
    return self;
}

- (void)start {
    self.bundle = [FLEXingAIContextBundle new];
    self.bundle.captureId = [NSString stringWithFormat:@"cap-%@-%@",
                             [self.dateFormatter stringFromDate:[NSDate date]],
                             [[[[NSUUID UUID] UUIDString] substringToIndex:4] uppercaseString]];
    self.windows = FLEXingAIAppWindows();
    self.phase = FLEXingAICapturePhasePreparing;
    [self step];
}

- (void)markTruncated:(NSString *)note {
    self.bundle.truncated = YES;
    if (note.length > 0 && ![self.limitNotes containsObject:note]) [self.limitNotes addObject:note];
}

- (void)reportDone:(NSUInteger)done total:(NSUInteger)total message:(NSString *)message {
    if (self.progress) self.progress(self.phase, done, total, message ?: @"");
}

- (void)scheduleNext {
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        [weakSelf step];
    });
}

- (void)step {
    if (self.finished) return;
    if (self.cancelCheck && self.cancelCheck()) {
        self.cancelRequested = YES;
        self.bundle.cancelled = YES;
        [self markTruncated:@"用户取消，仅保留已采集部分"];
        [self finish];
        return;
    }

    switch (self.phase) {
        case FLEXingAICapturePhasePreparing:
            [self prepareViewTree];
            break;
        case FLEXingAICapturePhaseViewTree:
            [self collectViewTreeBatch];
            break;
        case FLEXingAICapturePhaseObjectGraph:
            [self finishObjectGraph];
            break;
        case FLEXingAICapturePhaseClassIndex:
            [self buildClassIndex];
            break;
        case FLEXingAICapturePhaseClassDetails:
            [self collectClassDetailsBatch];
            break;
        case FLEXingAICapturePhaseClassReferences:
            [self collectClassReferencesBatch];
            break;
        case FLEXingAICapturePhaseFinalizing:
            [self finish];
            return;
    }
    [self scheduleNext];
}

#pragma mark - 阶段 1：视图树（显式栈 + 分批）

- (void)prepareViewTree {
    self.phase = FLEXingAICapturePhasePreparing;
    NSUInteger windowCount = self.windows.count;
    self.viewTotalEstimate = MAX(windowCount * 60, 60);
    NSUInteger windowIndex = 0;
    for (UIWindow *window in self.windows) {
        @autoreleasepool {
            FLEXingAIAddClassChain(window.class, self.referencedClasses);
            NSMutableDictionary *entry = [NSMutableDictionary dictionary];
            entry[@"view"] = window;
            entry[@"parentNodeId"] = @"";
            entry[@"parentChildren"] = self.windowNodes;
            entry[@"depth"] = @0;
            entry[@"indexInParent"] = @(windowIndex);
            entry[@"windowClass"] = NSStringFromClass(window.class) ?: @"";
            [self.viewStack addObject:entry];
            windowIndex++;
        }
    }
    self.phase = FLEXingAICapturePhaseViewTree;
    [self reportDone:0 total:self.viewTotalEstimate message:@"正在采集当前页面视图树…"];
}

- (void)collectViewTreeBatch {
    NSUInteger processed = 0;
    while (processed < kFLEXingAIViewBatchSize && self.viewStack.count > 0) {
        @autoreleasepool {
            if (self.nodeCounter >= kFLEXingAIMaxViewNodes) {
                [self markTruncated:[NSString stringWithFormat:@"视图节点超过 %lu 个，已停止继续展开", (unsigned long)kFLEXingAIMaxViewNodes]];
                [self.viewStack removeAllObjects];
                break;
            }
            NSMutableDictionary *entry = [self.viewStack lastObject];
            [self.viewStack removeLastObject];
            processed++;

            UIView *view = entry[@"view"];
            if (![view isKindOfClass:UIView.class]) continue;
            NSString *parentNodeId = entry[@"parentNodeId"] ?: @"";
            NSMutableArray *parentChildren = entry[@"parentChildren"];
            NSUInteger depth = [entry[@"depth"] unsignedIntegerValue];
            NSUInteger indexInParent = [entry[@"indexInParent"] unsignedIntegerValue];
            NSString *windowClass = entry[@"windowClass"] ?: @"";

            NSMutableDictionary *node = [self nodeForView:view
                                             parentNodeId:parentNodeId
                                              windowClass:windowClass
                                                    depth:depth
                                           indexInParent:indexInParent];
            NSMutableArray *children = node[@"children"];
            if (parentChildren) [parentChildren addObject:node];

            if (depth >= kFLEXingAIMaxViewDepth) {
                node[@"childrenTruncated"] = @YES;
                [self markTruncated:[NSString stringWithFormat:@"视图深度超过 %lu 层", (unsigned long)kFLEXingAIMaxViewDepth]];
                continue;
            }

            NSArray<UIView *> *subviews = nil;
            @try { subviews = view.subviews; } @catch (NSException *exception) { subviews = @[]; }
            NSUInteger childCount = subviews.count;
            NSUInteger limit = MIN(childCount, kFLEXingAIMaxChildrenPerNode);
            if (childCount > limit) {
                node[@"childrenTruncated"] = @YES;
                [self markTruncated:@"单个视图子视图过多，已限制展开数量"];
            }
            // 倒序压栈，保证 children 顺序与 subviews 一致。
            for (NSInteger i = (NSInteger)limit - 1; i >= 0; i--) {
                UIView *subview = subviews[(NSUInteger)i];
                if (FLEXingAIIsOwnView(subview)) continue;
                NSMutableDictionary *childEntry = [NSMutableDictionary dictionary];
                childEntry[@"view"] = subview;
                childEntry[@"parentNodeId"] = node[@"nodeId"] ?: @"";
                childEntry[@"parentChildren"] = children;
                childEntry[@"depth"] = @(depth + 1);
                childEntry[@"indexInParent"] = @(i);
                childEntry[@"windowClass"] = windowClass;
                [self.viewStack addObject:childEntry];
            }
        }
    }

    NSUInteger total = MAX(self.viewTotalEstimate, self.nodeCounter + self.viewStack.count);
    [self reportDone:self.nodeCounter total:total
             message:[NSString stringWithFormat:@"视图树：%lu 个节点", (unsigned long)self.nodeCounter]];

    if (self.viewStack.count == 0) {
        self.phase = FLEXingAICapturePhaseObjectGraph;
    }
}

- (NSMutableDictionary *)nodeForView:(UIView *)view
                        parentNodeId:(NSString *)parentNodeId
                         windowClass:(NSString *)windowClass
                               depth:(NSUInteger)depth
                      indexInParent:(NSUInteger)indexInParent {
    NSUInteger nextNodeNumber = self.nodeCounter + 1;
    self.nodeCounter = nextNodeNumber;
    NSString *nodeId = [NSString stringWithFormat:@"v%lu", (unsigned long)nextNodeNumber];
    Class cls = view.class;
    FLEXingAIAddClassChain(cls, self.referencedClasses);

    // 响应链上的 ViewController 去重后单独导出（含声明式 ivar 列表）。
    @try {
        UIResponder *responder = view.nextResponder;
        NSInteger responderDepth = 0;
        while (responder && responderDepth < 64) {
            if ([responder isKindOfClass:UIViewController.class]) {
                NSString *pointer = FLEXingAIPointer(responder);
                if (![self.controllerPointers containsObject:pointer]) {
                    [self.controllerPointers addObject:pointer];
                    [self.controllers addObject:[self controllerDetails:(UIViewController *)responder]];
                }
                break;
            }
            responder = responder.nextResponder;
            responderDepth++;
        }
    } @catch (NSException *exception) {
    }

    CALayer *layer = nil;
    @try { layer = view.layer; } @catch (NSException *exception) { }

    NSMutableDictionary *node = [NSMutableDictionary dictionary];
    node[@"nodeId"] = nodeId;
    node[@"parentNodeId"] = parentNodeId ?: @"";
    node[@"depth"] = @(depth);
    node[@"indexInParent"] = @(indexInParent);
    node[@"pointer"] = FLEXingAIPointer(view);
    node[@"className"] = NSStringFromClass(cls) ?: @"";
    node[@"superclassChain"] = FLEXingAISuperclassChain(cls);

    @try {
        node[@"frame"] = FLEXingAIRectDictionary(view.frame);
        node[@"bounds"] = FLEXingAIRectDictionary(view.bounds);
        node[@"center"] = @{@"x": FLEXingAINumber(view.center.x), @"y": FLEXingAINumber(view.center.y)};
        node[@"hidden"] = @(view.hidden);
        node[@"alpha"] = FLEXingAINumber(view.alpha);
        node[@"opaque"] = @(view.opaque);
        node[@"clipsToBounds"] = @(view.clipsToBounds);
        node[@"userInteractionEnabled"] = @(view.userInteractionEnabled);
        node[@"tag"] = @(view.tag);
        node[@"backgroundColor"] = FLEXingAIColorString(view.backgroundColor);
        node[@"accessibilityIdentifier"] = view.accessibilityIdentifier ?: @"";
        node[@"accessibilityLabel"] = FLEXingAIRedactedText(view.accessibilityLabel, self.intent.privacyRedact);
    } @catch (NSException *exception) {
    }
    node[@"texts"] = FLEXingAITextsForView(view, self.intent.privacyRedact);

    if (layer) {
        @try {
            node[@"layer"] = @{
                @"className": NSStringFromClass(layer.class) ?: @"",
                @"frame": FLEXingAIRectDictionary(layer.frame),
                @"bounds": FLEXingAIRectDictionary(layer.bounds),
                @"zPosition": FLEXingAINumber(layer.zPosition),
                @"cornerRadius": FLEXingAINumber(layer.cornerRadius),
                @"masksToBounds": @(layer.masksToBounds),
                @"opacity": FLEXingAINumber(layer.opacity),
                @"backgroundColor": layer.backgroundColor ? FLEXingAIColorString([UIColor colorWithCGColor:layer.backgroundColor]) : @""
            };
        } @catch (NSException *exception) {
        }
    } else {
        node[@"layer"] = @{};
    }

    node[@"constraints"] = [self constraintRowsForView:view nodeId:nodeId];
    node[@"gestureRecognizers"] = [self gestureRowsForView:view nodeId:nodeId];
    node[@"responderChain"] = [self responderRowsForView:view];
    // 视图节点不再展开 ivar 内容：仅为「关注类」命中节点输出声明式 ivar 列表。
    NSString *viewClassName = NSStringFromClass(cls) ?: @"";
    BOOL isFocus = [self.intent.focusClassNames containsObject:viewClassName];
    node[@"ivarValues"] = isFocus ? [self ivarRowsForObject:view] : @[];
    if (isFocus && self.focusNodes.count < 100) {
        [self.focusNodes addObject:@{
            @"nodeId": nodeId,
            @"pointer": FLEXingAIPointer(view),
            @"className": viewClassName,
            @"frame": node[@"frame"] ?: [NSNull null],
            @"ancestorSignature": FLEXingAIAncestorSignature(view)
        }];
    }
    node[@"targeting"] = @{
        @"ancestorSignature": FLEXingAIAncestorSignature(view),
        @"windowClass": windowClass ?: @"",
        @"sameClassIndex": @(FLEXingAISameClassIndex(view)),
        @"siblingIndexTargeting": @YES,
        @"preciseTargeting": @YES
    };
    node[@"children"] = [NSMutableArray array];
    return node;
}

- (NSArray<NSDictionary *> *)constraintRowsForView:(UIView *)view nodeId:(NSString *)nodeId {
    NSMutableArray<NSDictionary *> *rows = [NSMutableArray array];
    @try {
        NSArray<NSLayoutConstraint *> *constraints = view.constraints;
        NSUInteger limit = MIN(constraints.count, kFLEXingAIMaxConstraintRows);
        for (NSUInteger i = 0; i < limit; i++) {
            NSLayoutConstraint *constraint = constraints[i];
            id firstItem = constraint.firstItem;
            id secondItem = constraint.secondItem;
            if (firstItem) {
                FLEXingAIAddClassChain(object_getClass(firstItem), self.referencedClasses);
                [self recordObject:firstItem kind:@"layoutItem" extra:@{@"viewNodeId": nodeId ?: @""}];
            }
            if (secondItem) {
                FLEXingAIAddClassChain(object_getClass(secondItem), self.referencedClasses);
                [self recordObject:secondItem kind:@"layoutItem" extra:@{@"viewNodeId": nodeId ?: @""}];
            }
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
        if (constraints.count > limit) {
            [self markTruncated:@"约束数量较多，单个视图仅导出前若干条"];
        }
    } @catch (NSException *exception) {
    }
    return rows;
}

- (NSArray<NSDictionary *> *)gestureRowsForView:(UIView *)view nodeId:(NSString *)nodeId {
    NSMutableArray<NSDictionary *> *rows = [NSMutableArray array];
    @try {
        NSArray<UIGestureRecognizer *> *recognizers = view.gestureRecognizers;
        NSUInteger limit = MIN(recognizers.count, kFLEXingAIMaxGestureRows);
        for (NSUInteger i = 0; i < limit; i++) {
            UIGestureRecognizer *recognizer = recognizers[i];
            FLEXingAIAddClassChain(recognizer.class, self.referencedClasses);
            NSDictionary *row = @{
                @"className": NSStringFromClass(recognizer.class) ?: @"",
                @"pointer": FLEXingAIPointer(recognizer),
                @"name": recognizer.name ?: @"",
                @"state": @(recognizer.state),
                @"enabled": @(recognizer.enabled),
                @"cancelsTouchesInView": @(recognizer.cancelsTouchesInView)
            };
            [rows addObject:row];
            [self recordObject:recognizer kind:@"gesture" extra:@{@"viewNodeId": nodeId ?: @"", @"name": recognizer.name ?: @""}];
        }
    } @catch (NSException *exception) {
    }
    return rows;
}

- (NSArray<NSDictionary *> *)responderRowsForView:(UIView *)view {
    NSMutableArray<NSDictionary *> *rows = [NSMutableArray array];
    @try {
        UIResponder *responder = view.nextResponder;
        NSInteger depth = 0;
        while (responder && depth < 64 && rows.count < kFLEXingAIMaxResponderRows) {
            FLEXingAIAddClassChain(object_getClass(responder), self.referencedClasses);
            [rows addObject:@{
                @"className": NSStringFromClass(object_getClass(responder)) ?: @"",
                @"pointer": FLEXingAIPointer(responder),
                @"isView": @([responder isKindOfClass:UIView.class]),
                @"isViewController": @([responder isKindOfClass:UIViewController.class])
            }];
            if (![responder isKindOfClass:UIView.class] && ![responder isKindOfClass:UIViewController.class]) {
                [self recordObject:responder kind:@"responder" extra:@{}];
            }
            responder = responder.nextResponder;
            depth++;
        }
    } @catch (NSException *exception) {
    }
    return rows;
}

- (NSDictionary *)controllerDetails:(UIViewController *)controller {
    FLEXingAIAddClassChain(controller.class, self.referencedClasses);
    NSMutableArray *children = [NSMutableArray array];
    @try {
        for (UIViewController *child in controller.childViewControllers) {
            FLEXingAIAddClassChain(child.class, self.referencedClasses);
            [children addObject:@{@"className": NSStringFromClass(child.class) ?: @"", @"pointer": FLEXingAIPointer(child), @"title": child.title ?: @""}];
            [self recordObject:child kind:@"viewController" extra:@{}];
        }
    } @catch (NSException *exception) {
    }

    NSMutableDictionary *result = [@{
        @"className": NSStringFromClass(controller.class) ?: @"",
        @"pointer": FLEXingAIPointer(controller),
        @"title": controller.title ?: @"",
        @"isViewLoaded": @(controller.isViewLoaded),
        @"children": children,
        @"ivarValues": [self ivarRowsForObject:controller]
    } mutableCopy];

    @try {
        UIView *controllerView = controller.isViewLoaded ? controller.view : nil;
        result[@"view"] = controllerView ? @{@"className": NSStringFromClass(controllerView.class) ?: @"", @"pointer": FLEXingAIPointer(controllerView)} : [NSNull null];
    } @catch (NSException *exception) {
        result[@"view"] = [NSNull null];
    }
    @try {
        UIViewController *parent = controller.parentViewController;
        result[@"parentViewController"] = parent ? @{@"className": NSStringFromClass(parent.class) ?: @"", @"pointer": FLEXingAIPointer(parent)} : [NSNull null];
        UIViewController *presented = controller.presentedViewController;
        result[@"presentedViewController"] = presented ? @{@"className": NSStringFromClass(presented.class) ?: @"", @"pointer": FLEXingAIPointer(presented)} : [NSNull null];
        UIViewController *presenting = controller.presentingViewController;
        result[@"presentingViewController"] = presenting ? @{@"className": NSStringFromClass(presenting.class) ?: @"", @"pointer": FLEXingAIPointer(presenting)} : [NSNull null];
        UIViewController *nav = controller.navigationController;
        result[@"navigationController"] = nav ? @{@"className": NSStringFromClass(nav.class) ?: @"", @"pointer": FLEXingAIPointer(nav)} : [NSNull null];
        UIViewController *tab = controller.tabBarController;
        result[@"tabBarController"] = tab ? @{@"className": NSStringFromClass(tab.class) ?: @"", @"pointer": FLEXingAIPointer(tab)} : [NSNull null];
    } @catch (NSException *exception) {
    }
    return result;
}

/// 声明式 ivar 列表：只列字段名 / 类型 / 指针，不解引用对象内容。
- (NSArray<NSDictionary *> *)ivarRowsForObject:(id)object {
    NSMutableArray<NSDictionary *> *rows = [NSMutableArray array];
    Class cls = object_getClass(object);
    NSUInteger depth = 0;
    while (cls && depth < 24 && rows.count < kFLEXingAIMaxIvarRows) {
        unsigned int count = 0;
        Ivar *ivars = class_copyIvarList(cls, &count);
        for (unsigned int index = 0; index < count && rows.count < kFLEXingAIMaxIvarRows; index++) {
            @autoreleasepool {
                @try {
                    Ivar ivar = ivars[index];
                    NSString *name = [NSString stringWithUTF8String:ivar_getName(ivar)] ?: @"";
                    NSString *typeEncoding = [NSString stringWithUTF8String:ivar_getTypeEncoding(ivar)] ?: @"";
                    [rows addObject:@{
                        @"ownerClassName": NSStringFromClass(cls) ?: @"",
                        @"name": name,
                        @"typeEncoding": typeEncoding,
                        @"offset": @(ivar_getOffset(ivar)),
                        @"value": FLEXingAIIvarValueDictionary(object, ivar)
                    }];
                } @catch (NSException *exception) {
                }
            }
        }
        free(ivars);
        cls = class_getSuperclass(cls);
        depth++;
    }
    return rows;
}

/// 安全对象图：只收录来自 UIKit 安全 API 的有效对象（gesture / responder / layoutItem / VC），
/// 不递归展开其 ivar，不再有任何集合递归。
- (void)recordObject:(id)object kind:(NSString *)kind extra:(NSDictionary *)extra {
    if (!object || self.objectRows.count >= kFLEXingAIMaxObjects) return;
    @try {
        Class cls = object_getClass(object);
        if (FLEXingAIIsSystemImage(FLEXingAIClassImagePath(cls))) return;
        NSString *pointer = FLEXingAIPointer(object);
        if ([self.objectPointers containsObject:pointer]) return;
        [self.objectPointers addObject:pointer];
        FLEXingAIAddClassChain(cls, self.referencedClasses);
        NSMutableDictionary *row = [@{
            @"objectId": pointer,
            @"className": NSStringFromClass(cls) ?: @"",
            @"pointer": pointer,
            @"imagePath": FLEXingAIClassImagePath(cls),
            @"kind": kind ?: @"object"
        } mutableCopy];
        for (NSString *key in extra) row[key] = extra[key];
        [self.objectRows addObject:row];
    } @catch (NSException *exception) {
    }
}

- (void)finishObjectGraph {
    if (self.objectRows.count >= kFLEXingAIMaxObjects) {
        [self markTruncated:[NSString stringWithFormat:@"可达对象超过 %lu 个", (unsigned long)kFLEXingAIMaxObjects]];
    }
    [self reportDone:self.objectRows.count total:MAX(self.objectRows.count, 1)
             message:[NSString stringWithFormat:@"对象图：%lu 个对象", (unsigned long)self.objectRows.count]];
    self.phase = FLEXingAICapturePhaseClassIndex;
}

#pragma mark - 阶段 2：运行时类索引

/// 广告链路类：一条信息流广告横跨「请求 → ViewModel → SectionController → 视图样式子类」。
/// 只导出「关注类」的话，包里往往只有当下采样到的那一种样式视图，族里其它样式和数据层
/// 一个都没有，于是既改不了插入点、也覆盖不了换素材后冒出来的同族类。这里按两条线索补齐：
///   1) 族：从关注类向上爬到「仍带广告语义」的最高祖先，再把它全部后代纳入
///      （HCMainListADBaseView 一族的所有样式子类，大小图 / 视频 / 图集 / 各渠道）；
///   2) 模块：关注类所在的广告模块（名字本身带广告语义，如 HCADManager）整体纳入，
///      自营广告 SDK 的 ViewModel / SectionController / Adapter / Presenter 都在这里。
static NSArray<NSString *> *FLEXingAIAdChainClassNames(NSArray<NSDictionary *> *index,
                                                       NSArray<NSString *> *focusNames,
                                                       NSUInteger limit) {
    if (index.count == 0 || focusNames.count == 0 || limit == 0) return @[];

    NSMutableDictionary<NSString *, NSString *> *superByName =
        [NSMutableDictionary dictionaryWithCapacity:index.count];
    NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *childrenByParent =
        [NSMutableDictionary dictionary];
    for (NSDictionary *entry in index) {
        if (![entry isKindOfClass:NSDictionary.class]) continue;
        NSString *name = entry[@"className"];
        if (name.length == 0) continue;
        NSString *parent = entry[@"superclassName"];
        superByName[name] = parent ?: @"";
        if (parent.length == 0) continue;
        NSMutableArray<NSString *> *children = childrenByParent[parent];
        if (!children) {
            children = [NSMutableArray array];
            childrenByParent[parent] = children;
        }
        [children addObject:name];
    }

    NSMutableOrderedSet<NSString *> *result = [NSMutableOrderedSet orderedSet];
    NSMutableSet<NSString *> *adModules = [NSMutableSet set];

    for (NSString *focus in focusNames) {
        if (![focus isKindOfClass:NSString.class] || focus.length == 0) continue;
        NSRange dot = [focus rangeOfString:@"."];
        if (dot.location != NSNotFound) {
            NSString *module = [focus substringToIndex:dot.location];
            if (module.length > 0 && FLEXingAILooksLikeAdClass(module)) {
                [adModules addObject:module];
            }
        }
        if (!FLEXingAILooksLikeAdClass(focus)) continue;

        // 族根：向上找仍然带广告语义的最高祖先。
        NSString *root = focus;
        NSString *cursor = superByName[focus];
        NSInteger guard = 0;
        while (cursor.length > 0 && guard++ < 16) {
            if (!FLEXingAILooksLikeAdClass(cursor)) break;
            root = cursor;
            cursor = superByName[cursor];
        }

        // 整族广度优先展开（含族根本身）。
        NSMutableArray<NSString *> *queue = [NSMutableArray arrayWithObject:root];
        NSUInteger head = 0;
        while (head < queue.count && result.count < limit) {
            NSString *name = queue[head++];
            if (name.length == 0 || [result containsObject:name]) continue;
            [result addObject:name];
            for (NSString *child in childrenByParent[name] ?: @[]) {
                if (![result containsObject:child]) [queue addObject:child];
            }
        }
    }

    // 兜底：一个广告类都没采到时（广告已被规则 / 兜底隐藏藏掉，页面上根本看不到
    // 广告视图，关注目标也只能点到空白占位），按「模块广告密度」找自营广告模块：
    // 模块内「类名带广告语义」的类占比 ≥ 50%、且模块类数 ≥ 8，按密度与规模排序取前 2 个。
    // 虎扑的 HCADManager 是 459/459 全命中，一眼就能挑出来；业务模块（HPSquare 14/523）
    // 密度太低不会误入。
    if (adModules.count == 0) {
        NSMutableDictionary<NSString *, NSNumber *> *moduleTotals = [NSMutableDictionary dictionary];
        NSMutableDictionary<NSString *, NSNumber *> *moduleAds = [NSMutableDictionary dictionary];
        for (NSDictionary *entry in index) {
            if (![entry isKindOfClass:NSDictionary.class]) continue;
            if ([entry[@"isSystemImage"] boolValue]) continue;
            NSString *name = entry[@"className"];
            if (name.length == 0) continue;
            NSRange dot = [name rangeOfString:@"."];
            if (dot.location == NSNotFound) continue;
            NSString *module = [name substringToIndex:dot.location];
            moduleTotals[module] = @([moduleTotals[module] integerValue] + 1);
            if (FLEXingAILooksLikeAdClass(name)) {
                moduleAds[module] = @([moduleAds[module] integerValue] + 1);
            }
        }
        NSMutableArray<NSString *> *ranked = [NSMutableArray array];
        for (NSString *module in moduleAds) {
            NSUInteger total = [moduleTotals[module] unsignedIntegerValue];
            NSUInteger ads = [moduleAds[module] unsignedIntegerValue];
            if (total < 8 || ads * 2 < total) continue;   // 密度门槛 50%
            [ranked addObject:module];
        }
        [ranked sortUsingComparator:^NSComparisonResult(NSString *left, NSString *right) {
            NSUInteger leftAds = [moduleAds[left] unsignedIntegerValue];
            NSUInteger rightAds = [moduleAds[right] unsignedIntegerValue];
            if (leftAds != rightAds) return leftAds > rightAds ? NSOrderedAscending : NSOrderedDescending;
            return [left compare:right];
        }];
        NSUInteger picked = 0;
        for (NSString *module in ranked) {
            if (picked >= 2 || result.count >= limit) break;
            [adModules addObject:module];
            picked++;
        }
    }

    // 模块补全：广告模块整体纳入，按类名顺序（loadedClassIndex 已排序）截断。
    if (adModules.count > 0) {
        NSUInteger moduleQuota = MIN(kFLEXingAIMaxAdChainClasses,
                                     limit > result.count ? limit - result.count : 0);
        for (NSDictionary *entry in index) {
            if (moduleQuota == 0 || result.count >= limit) break;
            if (![entry isKindOfClass:NSDictionary.class]) continue;
            NSString *name = entry[@"className"];
            if (name.length == 0) continue;
            NSRange dot = [name rangeOfString:@"."];
            if (dot.location == NSNotFound) continue;
            if (![adModules containsObject:[name substringToIndex:dot.location]]) continue;
            if ([result containsObject:name]) continue;
            [result addObject:name];
            moduleQuota--;
        }
    }
    return result.array;
}

- (void)buildClassIndex {
    unsigned int loadedClassCount = 0;
    Class *loadedClasses = objc_copyClassList(&loadedClassCount);
    NSString *mainExecutable = NSBundle.mainBundle.executablePath ?: @"";
    for (unsigned int index = 0; index < loadedClassCount; index++) {
        @autoreleasepool {
            Class cls = loadedClasses[index];
            NSString *className = NSStringFromClass(cls);
            if (className.length == 0) continue;
            NSString *imagePath = FLEXingAIClassImagePath(cls);
            Class superclass = class_getSuperclass(cls);
            [self.classObjects setObject:[NSValue valueWithPointer:(__bridge const void *)cls] forKey:className];
            NSMutableDictionary *entry = [@{
                @"className": className,
                @"superclassName": superclass ? (NSStringFromClass(superclass) ?: @"") : @"",
                @"imagePath": imagePath,
                @"isSystemImage": @(FLEXingAIIsSystemImage(imagePath))
            } mutableCopy];
            [self.loadedClassIndex addObject:entry];
        }
    }
    free(loadedClasses);
    [self.loadedClassIndex sortUsingComparator:^NSComparisonResult(NSDictionary *left, NSDictionary *right) {
        return [left[@"className"] compare:right[@"className"]];
    }];

    // 详细类集合：关注类优先，其次视图树引用的非系统类，再补主程序类；有硬上限。
    NSMutableOrderedSet<NSString *> *names = [NSMutableOrderedSet orderedSet];
    for (NSString *name in self.intent.focusClassNames) {
        if (name.length > 0) [names addObject:name];
    }
    // 广告链路类：关注类的整族样式视图 + 自营广告模块的数据层类。
    // 这些类不一定会出现在当前视图树里（换素材类型才用得上），但一旦缺失，
    // 导出包就无法回答「广告是在哪一层被插进列表的」。
    // 种子 = 关注类 + 视图树里带广告语义的类（页面上的广告视图哪怕没被选成关注目标，
    // 它所属的广告族 / 广告模块也应该整包导出，否则换素材就缺证据）。
    NSMutableArray<NSString *> *adSeeds = [NSMutableArray array];
    for (NSString *name in self.intent.focusClassNames) {
        if (name.length > 0) [adSeeds addObject:name];
    }
    for (NSString *name in self.referencedClasses) {
        if (adSeeds.count >= 120) break;
        if (name.length == 0 || [adSeeds containsObject:name]) continue;
        if (!FLEXingAILooksLikeAdClass(name)) continue;
        Class cls = NSClassFromString(name);
        if (!cls || FLEXingAIIsSystemImage(FLEXingAIClassImagePath(cls))) continue;
        [adSeeds addObject:name];
    }
    // 外部情报词库里的 App 广告类：即使当前页面没引用，也作为种子。
    // 红果这类 App 的插入广告在数据层（BDAD / SS*Ad*），视图树里看不到；
    // 不把它们拉进 detailedClasses，智能识别和规则校验就永远找不到关键点。
    NSString *intelBundle = NSBundle.mainBundle.bundleIdentifier ?: @"";
    for (NSString *name in FLEXingExternalLexiconAdClassesForBundle(intelBundle)) {
        if (adSeeds.count >= 240) break;
        if (name.length == 0 || [adSeeds containsObject:name]) continue;
        Class cls = NSClassFromString(name);
        if (!cls || FLEXingAIIsSystemImage(FLEXingAIClassImagePath(cls))) continue;
        [adSeeds addObject:name];
    }
    // 已有规则引用过的广告类：历史探索/用户已经证明它们在场，
    // 哪怕当前页面没出现，也要保留在详细类里，避免 900 上限把它们裁掉。
    for (FLEXingRule *rule in [[FLEXingRuleStore sharedStore] localRulesForBundle:intelBundle]) {
        if (adSeeds.count >= 300) break;
        NSString *name = rule.className;
        if (name.length == 0 || [adSeeds containsObject:name]) continue;
        if (!FLEXingAILooksLikeAdClass(name)) continue;
        Class cls = NSClassFromString(name);
        if (!cls || FLEXingAIIsSystemImage(FLEXingAIClassImagePath(cls))) continue;
        [adSeeds addObject:name];
    }
    NSArray<NSString *> *adChain =
        FLEXingAIAdChainClassNames(self.loadedClassIndex,
                                   adSeeds,
                                   MIN(kFLEXingAIMaxDetailedClasses, names.count + kFLEXingAIMaxAdChainClasses));
    for (NSString *name in adChain) {
        if (names.count >= kFLEXingAIMaxDetailedClasses) break;
        [names addObject:name];
    }
    self.adChainNames = adChain;
    NSArray<NSString *> *sortedReferenced = [self.referencedClasses.allObjects sortedArrayUsingSelector:@selector(compare:)];
    for (NSString *name in sortedReferenced) {
        if (names.count >= kFLEXingAIMaxDetailedClasses) break;
        Class cls = NSClassFromString(name);
        if (!cls || FLEXingAIIsSystemImage(FLEXingAIClassImagePath(cls))) continue;
        [names addObject:name];
    }
    for (NSDictionary *entry in self.loadedClassIndex) {
        if (names.count >= kFLEXingAIMaxDetailedClasses) break;
        if ([entry[@"isSystemImage"] boolValue]) continue;
        NSString *path = entry[@"imagePath"] ?: @"";
        if (mainExecutable.length > 0 && [path isEqualToString:mainExecutable]) [names addObject:entry[@"className"]];
    }
    if (names.count >= kFLEXingAIMaxDetailedClasses) {
        [self markTruncated:[NSString stringWithFormat:@"详细类元数据超过 %lu 个，已按优先级收窄", (unsigned long)kFLEXingAIMaxDetailedClasses]];
    }
    self.detailedNames = names.array;

    // 系统类仅提供精简方法证据，保证规则校验器仍能验证继承链上的 selector / typeEncoding。
    NSMutableArray<NSString *> *systemNames = [NSMutableArray array];
    for (NSString *name in sortedReferenced) {
        if (systemNames.count >= kFLEXingAIMaxSystemEvidence) break;
        Class cls = NSClassFromString(name);
        if (cls && FLEXingAIIsSystemImage(FLEXingAIClassImagePath(cls))) [systemNames addObject:name];
    }
    self.systemEvidenceNames = systemNames;

    for (NSMutableDictionary *entry in self.loadedClassIndex) {
        entry[@"hasDetailedMetadata"] = @([names containsObject:entry[@"className"]]);
    }
    // 只给广告链路类打稀疏标记：让分析方一眼看出「这批类是为了追广告链路补进来的」，
    // 也方便核对整族 / 整模块是否真的导全了。其余类不加字段，避免类索引膨胀。
    if (self.adChainNames.count > 0) {
        NSSet<NSString *> *adSet = [NSSet setWithArray:self.adChainNames];
        for (NSMutableDictionary *entry in self.loadedClassIndex) {
            NSString *name = entry[@"className"];
            if (name.length > 0 && [adSet containsObject:name]) entry[@"inAdChain"] = @YES;
        }
    }
    [self reportDone:self.loadedClassIndex.count total:MAX(self.loadedClassIndex.count, 1)
             message:[NSString stringWithFormat:@"类索引：%lu 个已加载类", (unsigned long)self.loadedClassIndex.count]];
    self.phase = FLEXingAICapturePhaseClassDetails;
}

#pragma mark - 阶段 3：详细类元数据（分批，无 dladdr）

- (NSArray<NSDictionary *> *)methodRowsForClass:(Class)cls classMethods:(BOOL)classMethods imagePath:(NSString *)imagePath {
    Class target = classMethods ? object_getClass(cls) : cls;
    unsigned int count = 0;
    Method *methods = target ? class_copyMethodList(target, &count) : NULL;
    NSUInteger limit = MIN((NSUInteger)count, kFLEXingAIMaxMethodRows);
    NSMutableArray<NSDictionary *> *rows = [NSMutableArray arrayWithCapacity:limit];
    for (unsigned int index = 0; index < limit; index++) {
        @autoreleasepool {
            @try {
                Method method = methods[index];
                SEL selector = method_getName(method);
                const char *encoding = method_getTypeEncoding(method);
                [rows addObject:@{
                    @"selector": NSStringFromSelector(selector) ?: @"",
                    @"typeEncoding": encoding ? ([NSString stringWithUTF8String:encoding] ?: @"") : @"",
                    @"argumentCount": @(method_getNumberOfArguments(method)),
                    @"isClassMethod": @(classMethods),
                    // 类级镜像路径，不再对每个 IMP 调用 dladdr。
                    @"implementationImagePath": imagePath ?: @""
                }];
            } @catch (NSException *exception) {
            }
        }
    }
    free(methods);
    [rows sortUsingComparator:^NSComparisonResult(NSDictionary *left, NSDictionary *right) {
        return [left[@"selector"] compare:right[@"selector"]];
    }];
    return rows;
}

- (NSArray<NSDictionary *> *)propertyRowsForClass:(Class)cls {
    unsigned int count = 0;
    objc_property_t *properties = class_copyPropertyList(cls, &count);
    NSUInteger limit = MIN((NSUInteger)count, kFLEXingAIMaxPropertyRows);
    NSMutableArray<NSDictionary *> *rows = [NSMutableArray arrayWithCapacity:limit];
    for (unsigned int index = 0; index < limit; index++) {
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

- (NSArray<NSDictionary *> *)ivarMetadataRowsForClass:(Class)cls {
    unsigned int count = 0;
    Ivar *ivars = class_copyIvarList(cls, &count);
    NSUInteger limit = MIN((NSUInteger)count, kFLEXingAIMaxIvarMetaRows);
    NSMutableArray<NSDictionary *> *rows = [NSMutableArray arrayWithCapacity:limit];
    for (unsigned int index = 0; index < limit; index++) {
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

- (NSArray<NSString *> *)protocolNamesForClass:(Class)cls {
    unsigned int count = 0;
    Protocol *__unsafe_unretained *protocols = class_copyProtocolList(cls, &count);
    NSUInteger limit = MIN((NSUInteger)count, kFLEXingAIMaxProtocolRows);
    NSMutableArray<NSString *> *names = [NSMutableArray arrayWithCapacity:limit];
    for (unsigned int index = 0; index < limit; index++) {
        const char *name = protocol_getName(protocols[index]);
        if (name) [names addObject:[NSString stringWithUTF8String:name] ?: @""];
    }
    free(protocols);
    [names sortUsingSelector:@selector(compare:)];
    return names;
}

- (NSDictionary *)classDetailsForClass:(Class)cls full:(BOOL)full {
    NSString *imagePath = FLEXingAIClassImagePath(cls);
    NSArray<NSDictionary *> *instanceMethods = [self methodRowsForClass:cls classMethods:NO imagePath:imagePath];
    NSArray<NSDictionary *> *classMethods = [self methodRowsForClass:cls classMethods:YES imagePath:imagePath];
    self.methodCount = self.methodCount + instanceMethods.count + classMethods.count;
    Class superclass = class_getSuperclass(cls);
    NSMutableDictionary *details = [@{
        @"className": NSStringFromClass(cls) ?: @"",
        @"superclassName": superclass ? (NSStringFromClass(superclass) ?: @"") : @"",
        @"superclassChain": FLEXingAISuperclassChain(cls),
        @"instanceMethods": instanceMethods,
        @"classMethods": classMethods
    } mutableCopy];
    if (full) {
        details[@"imagePath"] = imagePath;
        details[@"isSystemImage"] = @(FLEXingAIIsSystemImage(imagePath));
        details[@"instanceSize"] = @(class_getInstanceSize(cls));
        details[@"isView"] = @([cls isSubclassOfClass:UIView.class]);
        details[@"isViewController"] = @([cls isSubclassOfClass:UIViewController.class]);
        details[@"properties"] = [self propertyRowsForClass:cls];
        details[@"classProperties"] = [self propertyRowsForClass:object_getClass(cls)];
        details[@"ivars"] = [self ivarMetadataRowsForClass:cls];
        details[@"protocols"] = [self protocolNamesForClass:cls];
    } else {
        details[@"metadataMode"] = @"methodEvidenceOnly";
    }
    return details;
}

- (void)collectClassDetailsBatch {
    NSUInteger totalNames = self.detailedNames.count + self.systemEvidenceNames.count;
    NSUInteger processed = 0;
    while (processed < kFLEXingAIClassBatchSize && self.detailedHead < totalNames) {
        @autoreleasepool {
            NSUInteger index = self.detailedHead;
            self.detailedHead = index + 1;
            processed++;
            BOOL full = index < self.detailedNames.count;
            NSString *className = full ? self.detailedNames[index] : self.systemEvidenceNames[index - self.detailedNames.count];
            NSValue *value = self.classObjects[className];
            Class cls = value ? (__bridge Class)[value pointerValue] : NSClassFromString(className);
            if (!cls) continue;
            @try {
                [self.detailedClasses addObject:[self classDetailsForClass:cls full:full]];
            } @catch (NSException *exception) {
            }
        }
    }
    [self reportDone:self.detailedHead total:MAX(totalNames, 1)
             message:[NSString stringWithFormat:@"类元数据：%lu / %lu", (unsigned long)self.detailedHead, (unsigned long)totalNames]];
    if (self.detailedHead >= totalNames) {
        // 可选阶段：类引用图。prepare 内部会在无目标 / 已超预算时直接转 Finalizing。
        [self prepareClassReferences];
    }
}

#pragma mark - 可选阶段：类引用图（谁持有广告类对象）

/// 只从已证实在场的广告类里挑目标；扫描范围限定非系统类，避免把 UIKit 全量扫一遍。
- (void)prepareClassReferences {
    if (!self.intent.includeClassReferences) {
        self.phase = FLEXingAICapturePhaseFinalizing;
        return;
    }

    NSMutableOrderedSet<NSString *> *targets = [NSMutableOrderedSet orderedSet];
    // 目标必须是「非系统类且当前在场」。若把 UIView 之类放进目标，全 App 类都会命中，
    // 120 条行预算会被无意义结果占满，真正的广告宿主类反而看不到。
    BOOL (^isPresentAppClass)(NSString *) = ^BOOL(NSString *name) {
        if (name.length == 0 || !self.classObjects[name]) return NO;
        Class cls = NSClassFromString(name);
        return cls && !FLEXingAIIsSystemImage(FLEXingAIClassImagePath(cls));
    };
    for (NSString *name in self.adChainNames) {
        if (targets.count >= kFLEXingAIMaxRefTargets) break;
        if (isPresentAppClass(name)) [targets addObject:name];
    }
    for (NSString *name in self.intent.focusClassNames) {
        if (targets.count >= kFLEXingAIMaxRefTargets) break;
        if (isPresentAppClass(name) &&
            (FLEXingAILooksLikeAdClass(name) || [self.adChainNames containsObject:name])) {
            [targets addObject:name];
        }
    }
    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    for (NSString *name in FLEXingExternalLexiconAdClassesForBundle(bundleID)) {
        if (targets.count >= kFLEXingAIMaxRefTargets) break;
        NSString *bare = [name hasPrefix:@"+"] ? [name substringFromIndex:1] : name;
        if (isPresentAppClass(bare)) [targets addObject:bare];
    }
    self.refTargets = targets.array;

    // loadedClassIndex 已按类名排序；只扫第三方类（isSystemImage=NO）。
    NSMutableArray<NSString *> *scan = [NSMutableArray arrayWithCapacity:kFLEXingAIMaxRefScanClasses];
    for (NSDictionary *entry in self.loadedClassIndex) {
        if (scan.count >= kFLEXingAIMaxRefScanClasses) break;
        if ([entry[@"isSystemImage"] boolValue]) continue;
        NSString *name = entry[@"className"];
        if (name.length > 0) [scan addObject:name];
    }
    if (scan.count > kFLEXingAIMaxRefScanClasses) {
        [self markTruncated:[NSString stringWithFormat:@"类引用扫描上限 %lu 个第三方类",
                             (unsigned long)kFLEXingAIMaxRefScanClasses]];
    }
    self.refScanNames = scan.copy;
    self.refHead = 0;
    self.refByTarget = [NSMutableDictionary dictionary];

    if (self.refTargets.count == 0 || self.refScanNames.count == 0) {
        self.phase = FLEXingAICapturePhaseFinalizing;
        return;
    }
    self.phase = FLEXingAICapturePhaseClassReferences;
}

/// 记录一条引用：按目标类名聚合来源类与通道（ivar / property / method）。
- (void)noteClassReferenceFrom:(NSString *)sourceClass
                      encoding:(const char *)encoding
                       channel:(NSString *)channel {
    for (NSString *target in self.refTargets) {
        if (!FLEXingAIEncodingMentionsClass(encoding, target)) continue;
        NSMutableArray<NSString *> *channels = self.refByTarget[target];
        if (!channels) {
            channels = [NSMutableArray array];
            self.refByTarget[target] = channels;
        }
        // 同一来源类只记一次，但允许多个通道。
        NSString *entry = [NSString stringWithFormat:@"%@|%@", sourceClass, channel];
        if (![channels containsObject:entry]) [channels addObject:entry];
        if (channels.count >= kFLEXingAIMaxRefRows) break;
    }
}

/// 每批 10 个类，主线程执行；step 顶部的 cancelCheck 在每批之间生效。
/// class_copyIvarList / class_copyPropertyList / class_copyMethodList 不会触发
/// resolveInstanceMethod: / +initialize，符合后台扫描的安全替代口径。
- (void)collectClassReferencesBatch {
    NSUInteger processed = 0;
    while (processed < kFLEXingAIRefBatchSize && self.refHead < self.refScanNames.count) {
        @autoreleasepool {
            NSString *name = self.refScanNames[self.refHead++];
            processed++;
            NSValue *value = self.classObjects[name];
            Class cls = value ? (__bridge Class)[value pointerValue] : NSClassFromString(name);
            if (!cls || cls == NSObject.class) continue;

            unsigned int ivarCount = 0;
            Ivar *ivars = class_copyIvarList(cls, &ivarCount);
            for (unsigned int i = 0; i < ivarCount && i < kFLEXingAIMaxRefTypeRows; i++) {
                [self noteClassReferenceFrom:name
                                    encoding:ivar_getTypeEncoding(ivars[i])
                                     channel:@"ivar"];
            }
            free(ivars);

            unsigned int propertyCount = 0;
            objc_property_t *properties = class_copyPropertyList(cls, &propertyCount);
            for (unsigned int i = 0; i < propertyCount && i < kFLEXingAIMaxRefTypeRows; i++) {
                [self noteClassReferenceFrom:name
                                    encoding:property_getAttributes(properties[i])
                                     channel:@"property"];
            }
            free(properties);

            unsigned int methodCount = 0;
            Method *methods = class_copyMethodList(cls, &methodCount);
            for (unsigned int i = 0; i < methodCount && i < kFLEXingAIMaxRefTypeRows; i++) {
                [self noteClassReferenceFrom:name
                                    encoding:method_getTypeEncoding(methods[i])
                                     channel:@"method"];
            }
            free(methods);
        }
    }
    [self reportDone:self.refHead total:MAX(self.refScanNames.count, 1)
             message:[NSString stringWithFormat:@"类引用图：%lu / %lu",
                      (unsigned long)self.refHead, (unsigned long)self.refScanNames.count]];

    BOOL hitRowLimit = NO;
    for (NSArray *channels in self.refByTarget.allValues) {
        if (channels.count >= kFLEXingAIMaxRefRows) { hitRowLimit = YES; break; }
    }
    if (hitRowLimit) {
        [self markTruncated:[NSString stringWithFormat:@"类引用图每目标上限 %lu 条，已提前停止",
                             (unsigned long)kFLEXingAIMaxRefRows]];
        self.refHead = self.refScanNames.count;
    }
    if (self.refHead >= self.refScanNames.count) {
        self.phase = FLEXingAICapturePhaseFinalizing;
    }
}

#pragma mark - 完成组装

/// 把内存聚合结果转成可导出的 referencedBy 数组；纯内存归纳，不访问运行时对象。
static NSArray<NSDictionary *> *FLEXingAIClassReferenceRows(NSDictionary<NSString *, NSArray<NSString *> *> *byTarget) {
    NSMutableArray<NSDictionary *> *rows = [NSMutableArray array];
    for (NSString *target in byTarget) {
        NSArray<NSString *> *entries = byTarget[target];
        if (entries.count == 0) continue;
        NSMutableArray<NSDictionary *> *sources = [NSMutableArray arrayWithCapacity:entries.count];
        for (NSString *entry in entries) {
            NSRange sep = [entry rangeOfString:@"|" options:NSBackwardsSearch];
            if (sep.location == NSNotFound) continue;
            NSString *source = [entry substringToIndex:sep.location];
            NSString *channel = [entry substringFromIndex:sep.location + 1];
            [sources addObject:@{@"className": source, @"channel": channel}];
        }
        if (sources.count == 0) continue;
        [rows addObject:@{
            @"className": target,
            @"referencedByCount": @(sources.count),
            @"referencedBy": sources.copy
        }];
    }
    [rows sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSInteger left = [a[@"referencedByCount"] integerValue];
        NSInteger right = [b[@"referencedByCount"] integerValue];
        if (left != right) return left > right ? NSOrderedAscending : NSOrderedDescending;
        return [a[@"className"] compare:b[@"className"]];
    }];
    if (rows.count > kFLEXingAIMaxRefRows) {
        return [rows subarrayWithRange:NSMakeRange(0, kFLEXingAIMaxRefRows)];
    }
    return rows.copy;
}

// ─── 导出包自诊断（批次 4）──────────────────────────────────────────────
// 全部基于「已经采集到内存里的数据」做纯计算：不访问运行时对象、不解引用 ivar、
// 不 dladdr、不递归展开任意集合，因此不增加采集阶段硬预算，也不会重新引入
// 1.3.1 的野指针崩溃路径。视图树遍历有独立的深度与条数上限。
// 目的：让分析包自己说清「关注类是否覆盖、证据是否够用、已有规则怎么分布」，
// 避免 AI 在缺少证据时编造 selector/className 被校验器拒绝。

static void FLEXingAICollectNodeRows(NSArray *nodes, NSUInteger depth, NSUInteger maxDepth,
                                     NSMutableArray *out, NSUInteger limit) {
    if (depth > maxDepth || out.count >= limit) return;
    for (id item in nodes ?: @[]) {
        if (out.count >= limit) return;
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *node = item;
        [out addObject:node];
        id children = node[@"children"];
        if ([children isKindOfClass:NSArray.class]) {
            FLEXingAICollectNodeRows(children, depth + 1, maxDepth, out, limit);
        }
    }
}

/// 广告类名的保守判定：优先强关键词，再认 Swift 模块/驼峰里的 AD 边界。
static BOOL FLEXingAILooksLikeAdClass(NSString *name) {
    if (name.length == 0) return NO;
    NSString *lower = name.lowercaseString;
    NSArray<NSString *> *strongWords = @[@"advert", @"banner", @"splash", @"poster", @"gdt", @"buad",
                                         @"pangolin", @"csj", @"noahad", @"admanager", @"adview",
                                         @"adcell", @"adbanner", @"adbase", @"adcontainer",
                                         @"adsplash", @"adfeed", @"adidentity", @"adslot",
                                         @"adlabel", @"adimage", @"adrecommend"];
    for (NSString *word in strongWords) {
        if ([lower containsString:word]) return YES;
    }
    NSString *leaf = [name componentsSeparatedByString:@"."].lastObject ?: name;
    if ([leaf hasPrefix:@"AD"] || [leaf hasPrefix:@"HCAD"] || [leaf hasPrefix:@"GDT"] ||
        [leaf hasPrefix:@"BUAD"] || [leaf hasPrefix:@"ABU"]) return YES;
    NSRange range = [leaf rangeOfString:@"AD"];
    if (range.location != NSNotFound) {
        NSUInteger next = NSMaxRange(range);
        if (next >= leaf.length) return YES;
        if ([[NSCharacterSet uppercaseLetterCharacterSet]
                characterIsMember:[leaf characterAtIndex:next]]) return YES;
    }
    return NO;
}

/// 当前页面疑似广告位节点索引（只读快照，不修改视图树本身）。
static NSArray<NSDictionary *> *FLEXingAIAdCandidateRows(NSArray *windowNodes, NSUInteger limit) {
    NSMutableArray *flat = [NSMutableArray array];
    FLEXingAICollectNodeRows(windowNodes, 0, kFLEXingAIMaxViewDepth, flat, kFLEXingAIMaxViewNodes);
    NSMutableArray *rows = [NSMutableArray array];
    for (NSDictionary *node in flat) {
        if (rows.count >= limit) break;
        NSString *className = node[@"className"] ?: @"";
        if (!FLEXingAILooksLikeAdClass(className)) continue;
        NSDictionary *targeting = [node[@"targeting"] isKindOfClass:NSDictionary.class] ? node[@"targeting"] : @{};
        [rows addObject:@{
            @"nodeId": node[@"nodeId"] ?: @"",
            @"className": className,
            @"depth": node[@"depth"] ?: @0,
            @"frame": node[@"frame"] ?: [NSNull null],
            @"hidden": node[@"hidden"] ?: @NO,
            @"ancestorSignature": targeting[@"ancestorSignature"] ?: @"",
            @"windowClass": targeting[@"windowClass"] ?: @""
        }];
    }
    return rows;
}

/// 子树里有没有广告文案。模板广告的素材容器常叫 NANativeTemplateView /
/// CSJInterView 之类，类名不带 ad 词，但文案里几乎总会有「广告来源：xxx」、
/// 「立即查看」这类硬标识。用它把整棵素材子树归回广告分支，否则会被误算成
/// 「这一页还有正文」，和整页广告位的结论自相矛盾。
/// 只读已采集的 texts，最深 6 层，导出时一次性执行。
static BOOL FLEXingAINodeSubtreeHasAdText(NSDictionary *node, NSUInteger depth) {
    if (depth > 6) return NO;
    NSArray *texts = [node[@"texts"] isKindOfClass:NSArray.class] ? node[@"texts"] : nil;
    NSArray<NSString *> *marks = @[@"广告来源", @"广告", @"推广", @"赞助", @"Sponsored",
                                   @"立即查看", @"立即下载", @"立即安装", @"查看详情", @"穿山甲"];
    for (id raw in texts ?: @[]) {
        NSString *s = [raw isKindOfClass:NSString.class] ? raw : nil;
        if (s.length == 0) continue;
        for (NSString *mark in marks) {
            if ([s containsString:mark]) return YES;
        }
    }
    NSArray *kids = [node[@"children"] isKindOfClass:NSArray.class] ? node[@"children"] : @[];
    for (NSDictionary *kid in kids) {
        if (FLEXingAINodeSubtreeHasAdText(kid, depth + 1)) return YES;
    }
    return NO;
}

/// 在单个页容器里找「铺满整页的广告覆盖视图」。只按类名 + 尺寸走窄口径，
/// 不把「子树含广告文案」向下传播 —— 否则页容器会先把整页标成广告分支，
/// 真正的覆盖视图反而被吞掉。写成静态 C 函数，避免递归 block 自捕获的循环引用。
static void FLEXingAIScanPageForOverlays(NSDictionary *node, BOOL inAdSubtree, NSUInteger depth,
                                         CGFloat pageW, CGFloat pageH,
                                         NSMutableArray *overlays) {
    if (depth > 8) return;
    NSString *cn = node[@"className"] ?: @"";
    BOOL nameAd = FLEXingAILooksLikeAdClass(cn);
    NSDictionary *f = [node[@"frame"] isKindOfClass:NSDictionary.class] ? node[@"frame"] : nil;
    CGFloat w = (CGFloat)[f[@"width"] doubleValue], h = (CGFloat)[f[@"height"] doubleValue];
    // 1.7.26：广告视图被「置 0 / Hidden」类规则压成 0 高之后，原来「铺满整页」
    // 的尺寸门槛会把整页广告位整个漏掉 —— fullPageAdSlots 变空、规则检查反过来
    // 给空白背书（UC 小说 1527 包就是这种情况）。放宽为「整页宽」+
    // （铺满整页 或 高度已被归零），并把 collapsed 标进节点供诊断区分。
    // 仍要求整页宽：页内的小 banner / 角标广告不会被当成整页覆盖视图。
    BOOL pageWide = (w >= pageW * 0.8);
    BOOL fullPage = (h >= pageH * 0.7);
    BOOL zeroed = (h <= 1.0);
    if (!inAdSubtree && nameAd && pageWide && (fullPage || zeroed)) {
        NSMutableDictionary *row = [node mutableCopy];
        row[@"collapsedByRules"] = @(!fullPage);
        [overlays addObject:row];
    }
    NSArray *kids = [node[@"children"] isKindOfClass:NSArray.class] ? node[@"children"] : @[];
    for (NSDictionary *kid in kids) {
        FLEXingAIScanPageForOverlays(kid, inAdSubtree || nameAd, depth + 1, pageW, pageH, overlays);
    }
}

/// 整页广告位索引：UC 小说 / 漫画 / 图集这类 App 会把广告做成翻页器里
/// 独占的一「页」，不是列表里的一行。视图层 hidden 只会让这一页变空白，
/// 页槽位仍由 pageDataSource 决定 —— F6 只收 cell 行高，对页完全无效。
/// 这里从已采集节点纯归纳出这种结构，让分析包自己给出结论，
/// 不必每次靠人工翻视图树才发现「去掉广告还是整页空白」。
/// 只读快照：不访问运行时视图对象、不改任何视图。
static NSArray<NSDictionary *> *FLEXingAIFullPageAdSlotRows(NSArray *windowNodes, NSUInteger limit) {
    NSMutableArray *flat = [NSMutableArray array];
    FLEXingAICollectNodeRows(windowNodes, 0, kFLEXingAIMaxViewDepth, flat, kFLEXingAIMaxViewNodes);

    // 用顶层 window 的 frame 近似屏幕尺寸，不新增 UIScreen 运行时访问。
    CGFloat screenW = 390, screenH = 844;
    for (NSDictionary *node in flat) {
        if ([node[@"depth"] integerValue] != 0) continue;
        NSDictionary *f = [node[@"frame"] isKindOfClass:NSDictionary.class] ? node[@"frame"] : nil;
        CGFloat w = (CGFloat)[f[@"width"] doubleValue], h = (CGFloat)[f[@"height"] doubleValue];
        if (w > 0 && h > 0) { screenW = w; screenH = h; break; }
    }

    Class scrollClass = NSClassFromString(@"UIScrollView");
    if (!scrollClass) return @[];
    NSMutableArray *rows = [NSMutableArray array];

    for (NSDictionary *node in flat) {
        if (rows.count >= limit) break;
        NSString *scrollName = node[@"className"] ?: @"";
        Class cls = NSClassFromString(scrollName);
        if (!cls || ![cls isSubclassOfClass:scrollClass]) continue;
        // UITableView / UICollectionView 有自己的 cell 行高通道（F6），别当翻页器。
        if ([scrollName containsString:@"TableView"] || [scrollName containsString:@"CollectionView"]) continue;
        NSDictionary *sf = [node[@"frame"] isKindOfClass:NSDictionary.class] ? node[@"frame"] : nil;
        CGFloat sw = (CGFloat)[sf[@"width"] doubleValue], sh = (CGFloat)[sf[@"height"] doubleValue];
        if (sw < screenW * 0.8 || sh < screenH * 0.5) continue;

        NSArray *children = [node[@"children"] isKindOfClass:NSArray.class] ? node[@"children"] : @[];
        NSMutableArray *pages = [NSMutableArray array];
        NSMutableSet<NSString *> *pageXs = [NSMutableSet set];
        for (NSDictionary *child in children) {
            if (![child isKindOfClass:NSDictionary.class]) continue;
            NSDictionary *cf = [child[@"frame"] isKindOfClass:NSDictionary.class] ? child[@"frame"] : nil;
            CGFloat cw = (CGFloat)[cf[@"width"] doubleValue], ch = (CGFloat)[cf[@"height"] doubleValue];
            // 页容器与滚动容器等宽、近等高，按绝对 x 依次排开（UC 用 ~60000pt
            // 的超宽 contentSize + 3 个复用页容器模拟无限翻页）。
            if (cw < sw * 0.8 || cw > sw * 1.2 || ch < sh * 0.7 || ch > sh * 1.25) continue;
            [pages addObject:child];
            [pageXs addObject:[NSString stringWithFormat:@"%.0f", [cf[@"x"] doubleValue]]];
        }
        if (pages.count < 2 || pageXs.count < 2) continue;

        for (NSDictionary *page in pages) {
            if (rows.count >= limit) break;
            NSDictionary *pf = [page[@"frame"] isKindOfClass:NSDictionary.class] ? page[@"frame"] : nil;
            CGFloat pw = (CGFloat)[pf[@"width"] doubleValue], ph = (CGFloat)[pf[@"height"] doubleValue];
            if (pw <= 0 || ph <= 0) continue;

            // 找铺满整页的广告覆盖视图。只按「类名 + 尺寸 + 不在广告子树内」
            // 走窄口径，绝不把「子树含广告文案」向下传播 —— 否则页容器会先把
            // 整页标成广告分支，真正的覆盖视图反而被吞掉，一个 slot 都找不到。
            NSMutableArray *overlays = [NSMutableArray array];
            FLEXingAIScanPageForOverlays(page, NO, 0, pw, ph, overlays);

            // 正文容器：页容器直接子视图里「不是广告类、子树没有广告文案、
            // 且自己还有内容」的节点。UC 的广告页只有空的 UIView 正文容器 +
            // 模板广告素材，所以这里是 0 —— 正好佐证「这页本来就没有正文」。
            NSUInteger bodyCount = 0;
            NSMutableArray *bodyClasses = [NSMutableArray array];
            for (NSDictionary *child in ([page[@"children"] isKindOfClass:NSArray.class] ? page[@"children"] : @[])) {
                NSString *cn = child[@"className"] ?: @"";
                if (FLEXingAILooksLikeAdClass(cn)) continue;
                if (FLEXingAINodeSubtreeHasAdText(child, 0)) continue;
                NSArray *kids = [child[@"children"] isKindOfClass:NSArray.class] ? child[@"children"] : @[];
                if (kids.count == 0) continue;
                bodyCount++;
                if (bodyClasses.count < 6 && ![bodyClasses containsObject:cn]) [bodyClasses addObject:cn];
            }

            if (overlays.count == 0) continue;
            NSMutableArray *overlayIds = [NSMutableArray array], *overlayNames = [NSMutableArray array];
            NSUInteger hiddenOverlays = 0, collapsedOverlays = 0;
            for (NSDictionary *ov in overlays) {
                [overlayIds addObject:ov[@"nodeId"] ?: @""];
                NSString *on = ov[@"className"] ?: @"";
                if (![overlayNames containsObject:on]) [overlayNames addObject:on];
                if ([ov[@"hidden"] boolValue]) hiddenOverlays++;
                if ([ov[@"collapsedByRules"] boolValue]) collapsedOverlays++;
            }
            // 1.7.26：广告视图被压成 0 高 / hidden 之后，空白页槽位依旧在 ——
            // 这时候诊断必须明确说「规则已经生效，但方向错了」，而不是沉默。
            BOOL alreadyCleared = (collapsedOverlays + hiddenOverlays) > 0;
            NSString *diagnosis = alreadyCleared
                ? @"整页广告位：广告覆盖视图已经被规则隐藏 / 归零，但页槽位仍由 pageDataSource 占位、页内没有正文 —— 这正是「广告去掉了，整页还是空白」。视图层已经做到头，再加隐藏 / 归零 / F6 都不会让页数减少。"
                : @"整页广告位：广告视图独占翻页器的一页，页内没有对应正文；隐藏广告后页槽位仍由数据源占位，必然留下整页空白。";
            NSDictionary *targeting = [page[@"targeting"] isKindOfClass:NSDictionary.class] ? page[@"targeting"] : @{};
            [rows addObject:@{
                @"nodeId": page[@"nodeId"] ?: @"",
                @"className": page[@"className"] ?: @"",
                @"frame": pf ?: [NSNull null],
                @"scrollViewNodeId": node[@"nodeId"] ?: @"",
                @"scrollViewClass": scrollName,
                @"siblingPageCount": @(pages.count),
                @"adOverlayNodeIds": overlayIds,
                @"adOverlayClasses": overlayNames,
                @"adOverlayHiddenCount": @(hiddenOverlays),
                @"adOverlayCollapsedCount": @(collapsedOverlays),
                @"bodyContainerCount": @(bodyCount),
                @"bodyContainerClasses": bodyClasses,
                @"ancestorSignature": targeting[@"ancestorSignature"] ?: @"",
                @"diagnosis": diagnosis,
                @"f6Applicable": @NO,
                @"remedy": @"这是结构性留白：页槽位由 pageDataSource 决定，视图层 Hidden / 归零 / F6 行高坍陷都改不了页数，FilterAdItems 挂在 pageDataSource 上也是空转（返回单个对象而非数组）。插件不提供通用的整页跳过能力，可行方向只有两类：① 针对该 App 的页序列方法做定向数据层剔除（不通用，需逐 App 单独分析）；② 停用「隐藏该整页广告视图」的规则，让广告正常渲染 —— 至少不会翻到整页空白。"
            }];
        }
    }
    return rows;
}

/// WebView 内容索引：视图树只能看到 WKCompositingView 这一层合成视图，
/// 其下的 DOM 元素由 WebCore 渲染、不是 UIView，FLEX 视图选择器与原生视图树都无法选择。
/// 这里只对已采集节点做纯归纳：不访问 WKWebView 运行时对象、不执行 JS、不读 ivar。
static NSDictionary *FLEXingAIWebContentRows(NSArray *windowNodes,
                                             NSArray *rules,
                                             NSArray *viewControllers,
                                             NSUInteger limit) {
    NSMutableArray *flat = [NSMutableArray array];
    FLEXingAICollectNodeRows(windowNodes, 0, kFLEXingAIMaxViewDepth, flat, kFLEXingAIMaxViewNodes);

    NSMutableDictionary<NSString *, NSDictionary *> *byId = [NSMutableDictionary dictionary];
    for (NSDictionary *node in flat) {
        NSString *nid = node[@"nodeId"];
        if ([nid isKindOfClass:NSString.class] && nid.length > 0) byId[nid] = node;
    }

    // 用顶层 window 节点的 frame 近似屏幕矩形，避免新增 UIScreen 运行时访问。
    CGRect screenRect = CGRectZero;
    for (NSDictionary *node in flat) {
        if ([node[@"depth"] integerValue] != 0) continue;
        NSDictionary *f = node[@"frame"];
        if (![f isKindOfClass:NSDictionary.class]) continue;
        CGFloat w = (CGFloat)[f[@"width"] doubleValue], h = (CGFloat)[f[@"height"] doubleValue];
        if (w > 0 && h > 0) { screenRect = CGRectMake(0, 0, w, h); break; }
    }
    if (CGRectIsEmpty(screenRect)) screenRect = CGRectMake(0, 0, 390, 844);

    NSMutableDictionary<NSString *, NSMutableDictionary *> *rowMap = [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *order = [NSMutableArray array];
    for (NSDictionary *node in flat) {
        if (order.count >= limit) break;
        NSString *cn = node[@"className"] ?: @"";
        NSString *nid = node[@"nodeId"] ?: @"";
        if (nid.length == 0) continue;
        // 虎扑内容页用的是 WKWebView 子类 HoopCommonWebView（导出名带模块前缀），
        // 只匹配字面 "WKWebView" 会漏掉真正在屏的 WebView，误报「目标页面未被采集」。
        Class wkClass = NSClassFromString(@"WKWebView");
        Class nodeClass = NSClassFromString(cn);
        BOOL isWKWebView = (wkClass && nodeClass && [nodeClass isSubclassOfClass:wkClass]);
        if (!isWKWebView) {
            // 导出名可能不可被 NSClassFromString 解析；用「类名含 WebView 且
            // 子树直接挂 WKScrollView/WKContentView」兜底，仍然不访问运行时对象。
            if ([cn rangeOfString:@"WebView"].location == NSNotFound) continue;
            __block BOOL hasWKChild = NO;
            for (NSDictionary *child in flat) {
                NSString *pid = child[@"parentNodeId"];
                if (![pid isKindOfClass:NSString.class] || ![pid isEqualToString:nid]) continue;
                NSString *cc = child[@"className"] ?: @"";
                if ([cc isEqualToString:@"WKScrollView"] || [cc isEqualToString:@"WKContentView"]) {
                    hasWKChild = YES;
                    break;
                }
            }
            if (!hasWKChild) continue;
        }
        NSDictionary *f = [node[@"frame"] isKindOfClass:NSDictionary.class] ? node[@"frame"] : nil;
        CGFloat x = (CGFloat)[f[@"x"] doubleValue], y = (CGFloat)[f[@"y"] doubleValue];
        CGFloat w = (CGFloat)[f[@"width"] doubleValue], h = (CGFloat)[f[@"height"] doubleValue];
        CGRect r = CGRectMake(x, y, w, h);
        BOOL tiny = (w < 44.0 || h < 44.0);
        BOOL offscreen = (x < -1.0 || y < -1.0 || !CGRectIntersectsRect(r, screenRect));
        NSDictionary *targeting = [node[@"targeting"] isKindOfClass:NSDictionary.class] ? node[@"targeting"] : @{};
        NSMutableDictionary *row = [NSMutableDictionary dictionary];
        row[@"nodeId"] = nid;
        row[@"className"] = cn;
        row[@"depth"] = node[@"depth"] ?: @0;
        row[@"frame"] = node[@"frame"] ?: [NSNull null];
        row[@"windowClass"] = targeting[@"windowClass"] ?: @"";
        row[@"ancestorSignature"] = targeting[@"ancestorSignature"] ?: @"";
        row[@"onScreen"] = @(!tiny && !offscreen);
        row[@"offscreenPreload"] = @(tiny && offscreen);
        row[@"compositingViewCount"] = @0;
        row[@"contentType"] = @"webContent";
        row[@"nativeSelectableBelowCompositingLayer"] = @NO;
        row[@"recommendedAction"] = @20;
        row[@"recommendedActionName"] = @"HideWebAd";
        row[@"hint"] = (tiny && offscreen)
            ? @"离屏/极小尺寸 WKWebView，通常是预加载或 JS 桥，不代表用户看到的广告位；本包没有采集到目标广告所在的 WebView，请在该广告真实显示的页面重新导出。"
            : @"WKCompositingView 及以下是 WebCore 合成层，DOM 元素不是 UIView，FLEX 视图选择器与原生视图树都无法选择具体广告元素；不要生成 L2 视图规则，请用插件内「探测网页广告 → 存为规则」生成 action=20 HideWebAd 规则（CSS 隐藏，不拦域名）。";
        rowMap[nid] = row;
        [order addObject:nid];
    }

    // 一次回溯统计每个 WKWebView 子树下的 WKCompositingView 层数（有界 12 跳）。
    for (NSDictionary *node in flat) {
        NSString *cn = node[@"className"] ?: @"";
        if (![cn isEqualToString:@"WKCompositingView"]) continue;
        NSString *pid = node[@"parentNodeId"] ?: @"";
        NSUInteger hop = 0;
        while (pid.length > 0 && hop < 12) {
            NSMutableDictionary *row = rowMap[pid];
            if (row) {
                row[@"compositingViewCount"] = @([row[@"compositingViewCount"] integerValue] + 1);
                break;
            }
            pid = [byId[pid][@"parentNodeId"] isKindOfClass:NSString.class]
                ? byId[pid][@"parentNodeId"] : @"";
            hop++;
        }
    }

    NSMutableArray *items = [NSMutableArray array];
    NSUInteger visible = 0, off = 0;
    for (NSString *nid in order) {
        NSDictionary *row = rowMap[nid];
        if ([row[@"onScreen"] boolValue]) visible++; else off++;
        [items addObject:row];
    }

    BOOL blockEnabled = NO;   // action=16 域名拦截（仅网络层，与 DOM 广告无关）
    BOOL webAdRuleEnabled = NO; // action=20 网页广告 CSS 隐藏
    for (NSDictionary *rule in rules) {
        NSInteger act = [rule[@"action"] integerValue];
        if (![rule[@"enabled"] boolValue]) continue;
        if (act == 16) blockEnabled = YES;
        if (act == 20 && [rule[@"adFilterKeys"] isKindOfClass:NSString.class] &&
            [rule[@"adFilterKeys"] length] > 0) webAdRuleEnabled = YES;
    }

    NSMutableArray *warnings = [NSMutableArray array];
    [warnings addObject:@"WKCompositingView 以下的广告是 DOM 元素，不是 UIView：FLEX 视图选择器最多只能选到这一层，原生视图树也无法再向下展开。此类广告不能生成 L2/L3 视图规则，只能用插件内「探测网页广告 → 存为规则」生成 action=20 HideWebAd 规则（按精确 CSS 选择器隐藏），或输出 []；action=16 域名拦截不解决 DOM 广告且有误拦风险。"];
    if (!webAdRuleEnabled) {
        [warnings addObject:@"existingRules 中没有已启用且带 adFilterKeys 的 action=20 HideWebAd 规则：WKWebView 的 DOM 广告 CSS 注入当前没有生效。请在插件内长按任意视图 → 「探测网页广告 → 存为规则」，把精确选择器写成一条可见规则；不要为此开启 action=16 域名拦截。"];
    }
    if (visible == 0 && items.count > 0) {
        [warnings addObject:[NSString stringWithFormat:
            @"本次采集到的 %lu 个 WKWebView 全部是离屏/极小尺寸（预加载或 JS 桥），没有一个是当前屏幕上真实展示内容的 WebView；目标广告所在的页面未被采集。请打开该广告真实显示的页面（如主贴内容页）后重新导出，并在采集前确认广告已渲染出来。",
            (unsigned long)off]];
    }

    NSMutableArray *businessVCs = [NSMutableArray array];
    for (id item in viewControllers ?: @[]) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSString *name = item[@"className"] ?: @"";
        if (name.length == 0) continue;
        if ([name hasPrefix:@"UI"] || [name hasPrefix:@"_UI"] || [name hasPrefix:@"FLEX"]) continue;
        if (businessVCs.count < 12) [businessVCs addObject:name];
    }

    return @{
        @"count": @(items.count),
        @"visibleWebContentCount": @(visible),
        @"offscreenCount": @(off),
        @"blockAdHostsEnabled": @(blockEnabled),
        @"webAdRuleEnabled": @(webAdRuleEnabled),
        @"nativeViewTreeLimitation": @"WKCompositingView / WKContentView 之下没有 UIView 子节点，DOM 由 WebCore 合成渲染；视图隐藏、frame 归零、约束回收等 L2/L3 动作在这里都无效。",
        @"recommendedAction": @{
            @"action": @20,
            @"name": @"HideWebAd",
            @"reason": @"唯一能触达 WKWebView 内广告的现有动作：把精确 CSS 选择器写进规则，由 WKWebView userScript 隐藏广告元素；只隐藏 DOM，不拦截任何域名",
            @"configHint": @"规则的 adFilterKeys 存精确 CSS 选择器（逗号分隔），由插件探测后自动写入；留空则不注入",
            @"aiRuleChannel": @"unsupported",
            @"aiRuleChannelReason": @"FLEXingAIRuleValidator 要求 L1 规则的 className/selector/typeEncoding 必须存在于 runtime.detailedClasses；该动作使用虚拟类 FLEXingWebAdHider，无法通过 AI 导入校验，因此不要输出 action=20 的 AI 规则。",
            @"manualSteps": @"在插件里先在广告位置点一下（FLEX 会选中 WKCompositingView）→ 点「＋ 添加到规则」→「探测网页广告 → 存为规则」→ 选隐藏层级；插件会自动创建并启用一条 action=20 可见规则，可在测试台规则列表里改选择器/禁用，或随规则 JSON 导出。网页广告规则只在 WKWebView 内注入 CSS，不会拦截网络请求。"
        },
        @"businessViewControllers": businessVCs,
        @"items": items,
        @"warnings": warnings
    };
}

/// 广告身份/标记 selector 判定：明确词直接命中；ad 前缀方法再要求跟随标记类词。
/// 避免 aditem / adtype 这类子串把 preloadItems、threadType、addSubview 误判成广告 getter。
static BOOL FLEXingAIIsAdFlagSelector(NSString *lower) {
    static NSArray<NSString *> *exactWords;
    static NSArray<NSString *> *suffixWords;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        exactWords = @[@"adidentity", @"adlabel", @"adtag", @"adslot",
                       @"adflag", @"isadvert", @"advertisement", @"adinfo", @"isad"];
        suffixWords = @[@"type", @"model", @"item", @"content", @"source", @"banner", @"mark"];
    });
    for (NSString *word in exactWords) {
        if ([lower containsString:word]) return YES;
    }
    if ([lower hasPrefix:@"ad"] || [lower hasPrefix:@"setad"] || [lower hasPrefix:@"isad"]) {
        for (NSString *word in suffixWords) {
            if ([lower containsString:word]) return YES;
        }
    }
    return NO;
}

/// 从详细类元数据里挑出「结束/跳过 selector」与「广告标记 getter」候选。
/// methodRowsForClass 已写出 argumentCount（method_getNumberOfArguments，含 self/_cmd），
/// 因此 0 参数 void 可直接判定，正好对应 action=18 的硬门禁证据。
static NSArray<NSDictionary *> *FLEXingAICandidateSelectorRows(NSArray *detailedClasses,
                                                                NSArray *rules,
                                                                NSUInteger limit) {
    // 给 existingRules 里的结束 selector 留出固定名额，避免被海量的类方法候选挤掉。
    NSUInteger methodLimit = limit > 60 ? limit - 60 : limit;
    NSArray<NSString *> *finishWords = @[@"finish", @"enter", @"skip", @"jump", @"close", @"dismiss",
                                         @"clear", @"end", @"complete", @"timeout", @"over",
                                         @"cancel", @"stop"];
    // 广告身份判定统一走 FLEXingAIIsAdFlagSelector，详细类与已有规则共用一套词表。
    NSMutableArray *rows = [NSMutableArray array];
    for (NSDictionary *cls in detailedClasses) {
        if (rows.count >= methodLimit) break;
        NSString *className = cls[@"className"] ?: @"";
        NSArray *methods = cls[@"instanceMethods"];
        if (![methods isKindOfClass:NSArray.class]) continue;
        for (NSDictionary *method in methods) {
            if (rows.count >= methodLimit) break;
            NSString *selector = method[@"selector"] ?: @"";
            NSString *encoding = method[@"typeEncoding"] ?: @"";
            NSInteger argc = [method[@"argumentCount"] integerValue];
            NSString *lower = selector.lowercaseString;
            BOOL finishLike = NO, adFlagLike = NO;
            for (NSString *word in finishWords) {
                if ([lower containsString:word]) { finishLike = YES; break; }
            }
            adFlagLike = FLEXingAIIsAdFlagSelector(lower);
            if (!finishLike && !adFlagLike) continue;
            BOOL zeroArgVoid = (argc <= 2 && [encoding hasPrefix:@"v"] && ![selector containsString:@":"]);
            BOOL isSetter = [selector hasPrefix:@"set"] && [selector hasSuffix:@":"];
            [rows addObject:@{
                @"className": className,
                @"selector": selector,
                @"typeEncoding": encoding,
                @"argumentCount": @(argc),
                @"kind": adFlagLike ? (isSetter ? @"adFlagSetter" : @"adFlagGetter")
                                    : (zeroArgVoid ? @"finishCandidate" : @"relatedMethod"),
                @"usableForInvokeAdFinish": @(finishLike && zeroArgVoid),
                @"source": @"runtime.detailedClasses",
                @"suggestedAdFilterKey": adFlagLike ? selector : @"",
                @"hint": adFlagLike
                    ? (isSetter
                        ? @"广告身份/标记 setter：只 Skip 写入不会让广告条目消失，需在数据源/插入点用 action=13/17"
                        : @"广告身份/标记 getter：可作为 adFilterKeys 键名候选或 action=0 的证据；只隐藏标签不会移除广告条目")
                    : (zeroArgVoid ? @"可作为 action=18 的 value（须与规则 className 一致）"
                                   : @"仅作流程线索，签名不满足 InvokeAdFinish 硬门禁")
            }];
        }
    }

    // 目标类被裁剪出 detailedClasses 时，「结束/跳过 selector」往往还留在已有规则里
    // （例如 HCADLaunchViewControllerV2 的 enterApp / jumpOverAction）。把它们一并列出，
    // 并标出原有 action 与启用状态，AI 才能看出「结束路径被 Skip 堵死」这类根因。
    for (NSDictionary *rule in rules) {
        if (rows.count >= limit) break;
        NSString *selector = rule[@"selector"] ?: @"";
        NSString *encoding = rule[@"typeEncoding"] ?: @"";
        NSString *lower = selector.lowercaseString;
        BOOL finishLike = NO, adFlagLike = NO;
        for (NSString *word in finishWords) {
            if ([lower containsString:word]) { finishLike = YES; break; }
        }
        adFlagLike = FLEXingAIIsAdFlagSelector(lower);
        if (!finishLike && !adFlagLike) continue;
        BOOL zeroArgVoid = ([encoding hasPrefix:@"v"] && ![selector containsString:@":"]);
        [rows addObject:@{
            @"className": rule[@"className"] ?: @"",
            @"selector": selector,
            @"typeEncoding": encoding,
            @"kind": adFlagLike ? @"adFlagRuleFromExistingRule"
                                : (zeroArgVoid ? @"finishCandidateFromExistingRule" : @"relatedMethodFromExistingRule"),
            @"usableForInvokeAdFinish": @(finishLike && zeroArgVoid),
            @"source": @"existingRules",
            @"ruleUUID": rule[@"ruleUUID"] ?: @"",
            @"existingAction": rule[@"action"] ?: @0,
            @"existingEnabled": rule[@"enabled"] ?: @NO,
            @"suggestedAdFilterKey": adFlagLike ? selector : @"",
            @"hint": adFlagLike
                ? @"已有规则只作用于广告身份 getter/setter：Skip 它不会让广告条目消失，需在数据源/插入点改用 action=13/17，并把该字段名写进 adFilterKeys"
                : (zeroArgVoid ? @"已有规则里的 0 参数 void 结束 selector；若它是 Skip 且启用会堵死结束路径，若是禁用则可作为 action=18 的 value"
                               : @"已有规则中的流程线索，签名不满足 InvokeAdFinish 硬门禁")
        }];
    }
    return rows;
}

static NSDictionary *FLEXingAIRuleSummary(NSArray *rules) {
    NSUInteger enabled = 0, disabled = 0;
    NSMutableDictionary<NSString *, NSNumber *> *byLayer = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSNumber *> *byAction = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSNumber *> *byAdType = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSNumber *> *countByClass = [NSMutableDictionary dictionary];
    for (NSDictionary *rule in rules) {
        if ([rule[@"enabled"] boolValue]) enabled++; else disabled++;
        NSString *layerKey = [NSString stringWithFormat:@"%ld", (long)[rule[@"layer"] integerValue]];
        NSString *actionKey = [NSString stringWithFormat:@"%ld", (long)[rule[@"action"] integerValue]];
        NSString *adTypeKey = [NSString stringWithFormat:@"%ld", (long)[rule[@"adType"] integerValue]];
        byLayer[layerKey] = @([byLayer[layerKey] integerValue] + 1);
        byAction[actionKey] = @([byAction[actionKey] integerValue] + 1);
        byAdType[adTypeKey] = @([byAdType[adTypeKey] integerValue] + 1);
        NSString *className = rule[@"className"] ?: @"";
        countByClass[className] = @([countByClass[className] integerValue] + 1);
    }
    // 高占比 Skip 是「广告隐藏但结束流程被堵死」的典型信号，直接写进包里，
    // 避免 AI 只看到单条规则而忽略整体策略失衡。
    NSUInteger skipCount = [byAction[@"1"] integerValue];
    NSMutableArray *warnings = [NSMutableArray array];
    if (rules.count > 0 && skipCount * 2 > rules.count) {
        [warnings addObject:[NSString stringWithFormat:
            @"现有规则中 action=1 Skip 共 %lu 条（占 %.0f%%）。跳过 viewDidLoad / dealloc / 清理与超时回调会堵死启动流程的结束出口，导致「广告已隐藏但倒计时仍在」；结束路径优先改用 action=18 InvokeAdFinish，并保留清理回调。",
            (unsigned long)skipCount, rules.count ? (100.0 * (double)skipCount / (double)rules.count) : 0.0]];
    }
    if (rules.count > 0 && disabled == 0) {
        [warnings addObject:@"当前没有禁用规则，无法做 A/B 对照；导入 AI 补丁时请保持默认禁用，逐条验证。"];
    }
    return @{
        @"count": @(rules.count),
        @"enabledCount": @(enabled),
        @"disabledCount": @(disabled),
        @"byLayer": byLayer,
        @"byAction": byAction,
        @"byAdType": byAdType,
        @"countByClassName": countByClass,
        @"warnings": warnings
    };
}

/// 取第一个业务 ViewController 类名（跳过 UI*/_UI*/FLEX* 系统控制器），
/// 用来给「采集页面对不对」提供线索。
static NSString *FLEXingAIBusinessPageHint(NSArray *viewControllers) {
    for (id item in viewControllers ?: @[]) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSString *name = item[@"className"] ?: @"";
        if (name.length == 0) continue;
        if ([name hasPrefix:@"UI"] || [name hasPrefix:@"_UI"] || [name hasPrefix:@"FLEX"]) continue;
        return name;
    }
    return viewControllers.count > 0 ? @"(仅系统控制器)" : @"(无)";
}

/// intent 与关注类的一致性提示：只给关键词级 warning，不阻断导出。
/// 这次的踩坑正是「描述写启动广告、关注类却选了首页 banner、采集页停在首页」——
/// 证据覆盖检查发现不了这个，需要单独提示。
static NSDictionary *FLEXingAIIntentAlignment(NSString *freeText, NSArray *focusNames,
                                               NSArray *viewControllers) {
    NSString *text = freeText.lowercaseString ?: @"";
    NSString *scenario = @"unknown";
    NSArray<NSString *> *expectedWords = @[];
    if ([text containsString:@"启动"] || [text containsString:@"开屏"] || [text containsString:@"闪屏"] ||
        [text containsString:@"倒计时"] || [text containsString:@"splash"] ||
        [text containsString:@"countdown"] || [text containsString:@"launch"]) {
        scenario = @"launch";
        expectedWords = @[@"launch", @"splash", @"countdown", @"openscreen", @"adlaunch"];
    } else if ([text containsString:@"信息流"] || [text containsString:@"首页"] ||
               [text containsString:@"推荐"] || [text containsString:@"feed"] ||
               [text containsString:@"banner"] || [text containsString:@"横幅"]) {
        scenario = @"feed";
        expectedWords = @[@"feed", @"home", @"banner", @"recommend", @"list"];
    } else if ([text containsString:@"主贴"] || [text containsString:@"帖子"] ||
               [text containsString:@"回复"] || [text containsString:@"详情"] ||
               [text containsString:@"底部"] || [text containsString:@"楼层"] ||
               [text containsString:@"reply"] || [text containsString:@"post"] ||
               [text containsString:@"thread"]) {
        scenario = @"post";
        expectedWords = @[@"reply", @"post", @"detail", @"thread", @"bottom", @"floor"];
    }

    BOOL aligned = YES;
    NSString *warning = @"";
    if (![scenario isEqualToString:@"unknown"] && focusNames.count > 0) {
        BOOL matched = NO;
        for (NSString *name in focusNames) {
            NSString *lower = name.lowercaseString;
            for (NSString *word in expectedWords) {
                if ([lower containsString:word]) { matched = YES; break; }
            }
            if (matched) break;
        }
        if (!matched) {
            aligned = NO;
            warning = [NSString stringWithFormat:
                @"intent 描述指向「%@」场景，但 focus.classNames（%@）里没有该场景的类名；当前页面业务控制器为 %@。很可能关注类选错或采集页面不对，请在该广告位真实显示时重新导出并改选关注类。",
                scenario, [focusNames componentsJoinedByString:@", "],
                FLEXingAIBusinessPageHint(viewControllers)];
        }
    }
    return @{
        @"detectedScenario": scenario,
        @"aligned": @(aligned),
        @"warning": warning,
        @"note": @"仅为关键词级提示，不阻断导出；证据是否够用仍以 coverage.summary 为准。"
    };
}

/// 关注类覆盖率：直接回答「这份包够不够产出合规规则」。
static NSDictionary *FLEXingAICoverage(NSArray *focusNames, NSArray *loadedClasses,
                                       NSArray *detailedClasses, NSArray *focusNodes,
                                       NSArray *rules, NSArray *windowNodes,
                                       NSString *freeText, NSArray *viewControllers) {
    NSMutableSet *loadedSet = [NSMutableSet set];
    for (NSDictionary *entry in loadedClasses) {
        if ([entry[@"className"] isKindOfClass:NSString.class]) [loadedSet addObject:entry[@"className"]];
    }
    NSMutableDictionary *detailedMap = [NSMutableDictionary dictionary];
    for (NSDictionary *cls in detailedClasses) {
        if ([cls[@"className"] isKindOfClass:NSString.class]) detailedMap[cls[@"className"]] = cls;
    }
    NSMutableArray *flat = [NSMutableArray array];
    FLEXingAICollectNodeRows(windowNodes, 0, kFLEXingAIMaxViewDepth, flat, kFLEXingAIMaxViewNodes);
    NSMutableDictionary<NSString *, NSNumber *> *viewCounts = [NSMutableDictionary dictionary];
    for (NSDictionary *node in flat) {
        NSString *className = node[@"className"] ?: @"";
        viewCounts[className] = @([viewCounts[className] integerValue] + 1);
    }
    NSMutableDictionary<NSString *, NSNumber *> *focusNodeCounts = [NSMutableDictionary dictionary];
    for (NSDictionary *node in focusNodes) {
        NSString *className = node[@"className"] ?: @"";
        focusNodeCounts[className] = @([focusNodeCounts[className] integerValue] + 1);
    }
    NSMutableDictionary<NSString *, NSNumber *> *ruleCounts = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSMutableArray *> *ruleUUIDs = [NSMutableDictionary dictionary];
    for (NSDictionary *rule in rules) {
        NSString *className = rule[@"className"] ?: @"";
        ruleCounts[className] = @([ruleCounts[className] integerValue] + 1);
        NSMutableArray *list = ruleUUIDs[className];
        if (!list) { list = [NSMutableArray array]; ruleUUIDs[className] = list; }
        if (list.count < 30) [list addObject:rule[@"ruleUUID"] ?: @""];
    }

    NSMutableArray *rows = [NSMutableArray array];
    NSUInteger inDetailed = 0, inViewTree = 0, missingDetailed = 0, missingViewTree = 0;
    for (NSString *name in focusNames) {
        if (name.length == 0) continue;
        NSDictionary *details = detailedMap[name];
        NSUInteger viewNodeCount = [viewCounts[name] integerValue];
        BOOL hasDetails = details != nil, hasViewNode = viewNodeCount > 0;
        if (hasDetails) inDetailed++; else missingDetailed++;
        if (hasViewNode) inViewTree++; else missingViewTree++;
        NSString *mode = @"absent";
        if (hasDetails) {
            mode = [details[@"metadataMode"] isKindOfClass:NSString.class] ? details[@"metadataMode"] : @"full";
        }
        [rows addObject:@{
            @"className": name,
            @"inLoadedClasses": @([loadedSet containsObject:name]),
            @"inDetailedClasses": @(hasDetails),
            @"metadataMode": mode,
            @"inViewTree": @(hasViewNode),
            @"viewNodeCount": @(viewNodeCount),
            @"focusViewNodeCount": @([focusNodeCounts[name] integerValue]),
            @"relatedRuleCount": @([ruleCounts[name] integerValue]),
            @"relatedRuleUUIDs": ruleUUIDs[name] ?: @[]
        }];
    }

    NSMutableArray *recommendations = [NSMutableArray array];
    if (focusNames.count == 0) {
        [recommendations addObject:@"未选择关注类：本次是「当前页面全量」快照。若要针对特定广告位产出合规规则，请在采集页用「关注目标（当前页面 UI / 搜索类）」指定目标类后重新导出。"];
    }
    if (missingViewTree > 0) {
        [recommendations addObject:[NSString stringWithFormat:
            @"%lu 个关注类未出现在当前视图树：L2/L3 规则的 className 必须通过 viewTree 校验，缺失时只能输出 []。请在该广告位真实显示的页面重新采集（启动广告需冷启动、开屏显示时；帖子内广告需打开主贴、广告出现时），并把关注类改选为对应类。",
            (unsigned long)missingViewTree]];
    }
    if (missingDetailed > 0) {
        [recommendations addObject:[NSString stringWithFormat:
            @"%lu 个关注类没有详细方法元数据：L1 规则的 selector/typeEncoding 无法取证。请确认类名拼写（Swift 类需带模块前缀），或在「搜索类」里重新选中该类后再导出。",
            (unsigned long)missingDetailed]];
    }
    if (focusNames.count > 0 && missingViewTree == 0 && missingDetailed == 0) {
        [recommendations addObject:@"关注类已同时具备详细元数据与视图树节点，可生成 L1/L2 规则；仍需在 note 中写明证据 ID/节点路径。"];
    }
    [recommendations addObject:@"existingRules 是当前 App 已有规则快照；先看 ruleSummary 与 coverage.classes[].relatedRuleUUIDs，避免重复造规则或把已生效规则改成 Skip。"];

    NSDictionary *alignment = FLEXingAIIntentAlignment(freeText, focusNames, viewControllers);
    if (![alignment[@"aligned"] boolValue]) {
        NSString *warning = alignment[@"warning"] ?: @"";
        if (warning.length > 0) [recommendations insertObject:warning atIndex:0];
    }

    return @{
        @"focusClassNames": focusNames ?: @[],
        @"classes": rows,
        @"summary": @{
            @"focusClassCount": @(rows.count),
            @"coveredInDetailedClasses": @(inDetailed),
            @"missingInDetailedClasses": @(missingDetailed),
            @"coveredInViewTree": @(inViewTree),
            @"missingInViewTree": @(missingViewTree),
            @"canProduceL1Rules": @(rows.count > 0 && missingDetailed == 0),
            @"canProduceL2Rules": @(rows.count > 0 && missingViewTree == 0)
        },
        @"intentAlignment": alignment,
        @"recommendations": recommendations
    };
}

static NSDictionary *FLEXingAITruncationInfo(BOOL truncated, NSArray *notes,
                                             NSUInteger loadedCount, NSUInteger detailedCount,
                                             NSUInteger nodeCount, NSUInteger objectCount,
                                             NSUInteger methodCount) {
    NSArray *observations = @[
        @{@"key": @"maxDetailedClasses", @"limit": @(kFLEXingAIMaxDetailedClasses),
          @"observed": @(detailedCount), @"scope": @"runtime.detailedClasses"},
        @{@"key": @"maxViewNodes", @"limit": @(kFLEXingAIMaxViewNodes),
          @"observed": @(nodeCount), @"scope": @"viewTree.windows"},
        @{@"key": @"maxObjects", @"limit": @(kFLEXingAIMaxObjects),
          @"observed": @(objectCount), @"scope": @"objectGraph.objects"},
        @{@"key": @"loadedClasses", @"limit": @0, @"observed": @(loadedCount),
          @"scope": @"runtime.loadedClasses", @"note": @"已加载类索引不裁剪，只影响详细元数据取样"},
        @{@"key": @"methodCount", @"limit": @(kFLEXingAIMaxMethodRows), @"observed": @(methodCount),
          @"scope": @"runtime.detailedClasses[].instanceMethods / classMethods", @"note": @"该上限按类计算"}
    ];
    return @{@"truncated": @(truncated), @"notes": notes ?: @[], @"observations": observations};
}

- (void)finish {
    if (self.finished) return;
    self.finished = YES;
    self.bundle.elapsedMilliseconds = (NSUInteger)([[NSDate date] timeIntervalSinceDate:self.startDate] * 1000.0);

    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    NSArray<FLEXingRule *> *existingRules = @[];
    @try {
        existingRules = [[FLEXingRuleStore sharedStore] localRulesForBundle:bundleID] ?: @[];
    } @catch (NSException *exception) {
    }
    NSMutableArray *existingRuleDictionaries = [NSMutableArray arrayWithCapacity:existingRules.count];
    for (FLEXingRule *rule in existingRules) {
        @autoreleasepool {
            @try { [existingRuleDictionaries addObject:[rule toDictionary]]; } @catch (NSException *exception) { }
        }
    }

    NSDictionary *ruleGuide = @{};
    @try { ruleGuide = [FLEXingAIRuleSpec guideDictionary] ?: @{}; } @catch (NSException *exception) { }

    FLEXingAICaptureIntent *exportIntent = [self.intent copy];
    exportIntent.freeText = FLEXingAIRedactedText(self.intent.freeText, self.intent.privacyRedact);

    // ── 批次 4：包自诊断。全部是对已采集数据的纯内存归纳，任何异常都降级为空，
    //    绝不让诊断逻辑影响主包导出。──
    NSDictionary *coverage = @{};
    NSDictionary *ruleSummary = @{};
    NSDictionary *webViews = @{};
    NSArray *candidateSelectors = @[];
    NSArray *adCandidates = @[];
    NSArray *fullPageAdSlots = @[];
    NSArray *classReferences = @[];
    NSDictionary *truncation = @{};
    @try {
        NSArray *focusNames = self.intent.focusClassNames ?: @[];
        coverage = FLEXingAICoverage(focusNames,
                                    self.loadedClassIndex ?: @[],
                                    self.detailedClasses ?: @[],
                                    self.focusNodes ?: @[],
                                    existingRuleDictionaries,
                                    self.windowNodes ?: @[],
                                    exportIntent.freeText ?: @"",
                                    self.controllers ?: @[]) ?: @{};
        ruleSummary = FLEXingAIRuleSummary(existingRuleDictionaries) ?: @{};
        webViews = FLEXingAIWebContentRows(self.windowNodes ?: @[],
                                          existingRuleDictionaries,
                                          self.controllers ?: @[], 40) ?: @{};
        candidateSelectors = FLEXingAICandidateSelectorRows(self.detailedClasses ?: @[],
                                                           existingRuleDictionaries, 200) ?: @[];
        adCandidates = FLEXingAIAdCandidateRows(self.windowNodes ?: @[], 120) ?: @[];
        fullPageAdSlots = FLEXingAIFullPageAdSlotRows(self.windowNodes ?: @[], 24) ?: @[];
        if (self.intent.includeClassReferences) {
            classReferences = FLEXingAIClassReferenceRows(self.refByTarget ?: @{}) ?: @[];
        }
        truncation = FLEXingAITruncationInfo(self.bundle.truncated, self.limitNotes ?: @[],
                                            self.loadedClassIndex.count, self.detailedClasses.count,
                                            self.nodeCounter, self.objectRows.count, self.methodCount) ?: @{};
        // WebView 盲区提示并入 coverage，让 AI 只读一处就能看到全部重采与动作建议。
        NSArray *webWarnings = webViews[@"warnings"] ?: @[];
        if (webWarnings.count > 0) {
            NSMutableDictionary *mutableCoverage = [coverage mutableCopy];
            NSArray *old = [mutableCoverage[@"recommendations"] isKindOfClass:NSArray.class]
                ? mutableCoverage[@"recommendations"] : @[];
            NSMutableArray *recs = [NSMutableArray arrayWithArray:old];
            [recs addObjectsFromArray:webWarnings];
            mutableCoverage[@"recommendations"] = recs;
            mutableCoverage[@"webContent"] = @{
                @"count": webViews[@"count"] ?: @0,
                @"visibleWebContentCount": webViews[@"visibleWebContentCount"] ?: @0,
                @"blockAdHostsEnabled": webViews[@"blockAdHostsEnabled"] ?: @NO,
                @"webAdRuleEnabled": webViews[@"webAdRuleEnabled"] ?: @NO
            };
            coverage = mutableCoverage;
        }
        // 整页广告位是「隐藏广告后仍整页空白」的结构性根因，直接写进 recommendations，
        // 免得看到空白又去加隐藏 / 归零规则（那些规则在这里不会有任何效果）。
        if (fullPageAdSlots.count > 0) {
            NSMutableDictionary *mutableCoverage = [coverage mutableCopy];
            NSArray *old = [mutableCoverage[@"recommendations"] isKindOfClass:NSArray.class]
                ? mutableCoverage[@"recommendations"] : @[];
            NSMutableArray *recs = [NSMutableArray arrayWithArray:old];
            [recs addObject:[NSString stringWithFormat:
                @"检测到 %lu 个「整页广告位」（fullPageAdSlots）：广告独占翻页器一页，隐藏 / 归零广告后页槽位仍由 pageDataSource 占位，必然整页空白。F6 只收 cell 行高、对页槽位无效；FilterAdItems 挂在 pageDataSource 上也是空转（返回的是单个数据源对象，不是数组）。插件没有通用的整页跳过能力，不要再为此加 Hidden / 归零规则：要么针对该 App 做定向数据层剔除，要么停用隐藏规则让广告正常显示，避免整页空白。",
                (unsigned long)fullPageAdSlots.count]];
            mutableCoverage[@"recommendations"] = recs;
            coverage = mutableCoverage;
        }
        // 类引用图补的是「类名不像广告、但持有广告对象」的宿主类：
        // 这些类通常才是插入点 / 数据源，单看类名和视图树会漏掉。
        if (classReferences.count > 0) {
            NSMutableDictionary *mutableCoverage = [coverage mutableCopy];
            NSArray *old = [mutableCoverage[@"recommendations"] isKindOfClass:NSArray.class]
                ? mutableCoverage[@"recommendations"] : @[];
            NSMutableArray *recs = [NSMutableArray arrayWithArray:old];
            [recs addObject:[NSString stringWithFormat:
                @"runtime.classReferences 给出 %lu 个广告类被哪些第三方类持有（ivar / property / 方法签名）。优先核对 referencedByCount 高的宿主类：它们往往才是广告插入点或数据源，类名本身不带广告语义，单看 detailedClasses 会漏。引用只是候选证据，安装前仍需按现有规则校验 typeEncoding 与 ABI。",
                (unsigned long)classReferences.count]];
            mutableCoverage[@"recommendations"] = recs;
            coverage = mutableCoverage;
        }
    } @catch (NSException *exception) { }

    struct utsname systemInfo;
    uname(&systemInfo);
    NSMutableDictionary *root = [NSMutableDictionary dictionary];
    root[@"format"] = @"FlexPatchAIAnalysisTree";
    root[@"schemaVersion"] = @2;
    root[@"generator"] = @{
        @"name": @"FlexPatch",
        @"component": @"FLEXingAIContextBuilder",
        @"treeSchemaVersion": @2,
        @"ruleSchemaVersion": @1,
        @"capabilities": @[@"focusCoverageDiagnostics", @"candidateSelectors",
                           @"structuredTruncation", @"ruleSummary", @"adCandidateIndex",
                           @"webContentIndex", @"adIdentityGetters", @"adChainClassIndex",
                           @"fullPageAdSlotIndex", @"classReferenceIndex"],
        @"hint": @"本包是只读运行时快照；所有结论必须基于 viewTree / runtime / existingRules 中的真实证据。"
    };
    root[@"capture"] = @{
        @"captureId": self.bundle.captureId ?: @"",
        @"capturedAt": [self.isoFormatter stringFromDate:[NSDate date]] ?: @"",
        @"bundleId": bundleID,
        @"appVersion": NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] ?: @"",
        @"iosVersion": UIDevice.currentDevice.systemVersion ?: @"",
        @"deviceModel": [NSString stringWithUTF8String:systemInfo.machine] ?: @"",
        @"captureScope": @"all-foreground-app-windows",
        @"redaction": @{@"text": @(self.intent.privacyRedact)},
        @"truncated": @(self.bundle.truncated),
        @"cancelled": @(self.bundle.cancelled),
        @"elapsedMilliseconds": @(self.bundle.elapsedMilliseconds),
        @"limits": @{
            @"maxViewNodes": @(kFLEXingAIMaxViewNodes),
            @"maxViewDepth": @(kFLEXingAIMaxViewDepth),
            @"maxIvarRows": @(kFLEXingAIMaxIvarRows),
            @"maxDetailedClasses": @(kFLEXingAIMaxDetailedClasses),
            @"maxClassReferenceTargets": @(kFLEXingAIMaxRefTargets),
            @"maxClassReferenceScanClasses": @(kFLEXingAIMaxRefScanClasses),
            @"classReferencesEnabled": @(self.intent.includeClassReferences),
            @"ivarValueMode": @"declared-only-no-dereference"
        },
        @"truncation": truncation,
        @"notes": self.limitNotes ?: @[]
    };
    root[@"intent"] = exportIntent.dictionaryRepresentation;
    root[@"focus"] = @{
        @"classNames": self.intent.focusClassNames ?: @[],
        @"viewNodes": self.focusNodes ?: @[],
        @"hint": @"focus.classNames 中的类在 runtime.detailedClasses 中优先获得完整方法、属性、ivar 与协议元数据；focus.viewNodes 是这些类在当前页面命中的视图节点。覆盖率与证据是否够用请看顶层 coverage。"
    };
    root[@"viewTree"] = @{
        @"windowCount": @(self.windowNodes.count),
        @"nodeCount": @(self.nodeCounter),
        @"truncated": @(self.bundle.truncated),
        @"windows": self.windowNodes ?: @[],
        @"viewControllers": self.controllers ?: @[]
    };
    root[@"objectGraph"] = @{
        @"objectCount": @(self.objectRows.count),
        @"objects": self.objectRows ?: @[]
    };
    root[@"runtime"] = @{
        @"loadedClassCount": @(self.loadedClassIndex.count),
        @"detailedClassCount": @(self.detailedClasses.count),
        @"methodCount": @(self.methodCount),
        @"loadedClasses": self.loadedClassIndex ?: @[],
        @"detailedClasses": self.detailedClasses ?: @[],
        @"classReferences": classReferences,
        @"classReferencesNote": @"广告类被哪些第三方类持有：通道 ivar=实例变量类型，property=属性声明，method=方法签名。引用只是候选证据，不等于该宿主一定参与展示；安装规则前仍需运行时复核。"
    };
    root[@"existingRules"] = existingRuleDictionaries;
    root[@"coverage"] = coverage;
    root[@"ruleSummary"] = ruleSummary;
    root[@"candidateSelectors"] = candidateSelectors;
    root[@"adCandidates"] = adCandidates;
    root[@"fullPageAdSlots"] = fullPageAdSlots;
    // 用户主动导入的可选外部情报先验（只读、精确类名）。
    {
        NSString *intelBundle = NSBundle.mainBundle.bundleIdentifier ?: @"";
        NSMutableArray *presentClasses = [NSMutableArray array];
        for (NSString *c in FLEXingExternalLexiconAdClassesForBundle(intelBundle)) {
            NSString *bare = [c hasPrefix:@"+"] ? [c substringFromIndex:1] : c;
            if (objc_getClass(bare.UTF8String) && presentClasses.count < 200) [presentClasses addObject:c];
        }
        NSMutableDictionary *intel = [FLEXingExternalLexiconDiagnostics(intelBundle) mutableCopy];
        intel[@"presentAdClasses"] = presentClasses;
        intel[@"splashEntries"] = FLEXingExternalLexiconRawSplashEntriesForBundle(intelBundle);
        intel[@"dataFilterTemplates"] = FLEXingExternalLexiconRawDataFilterTemplatesForBundle(intelBundle);
        intel[@"adConfigKeys"] = FLEXingExternalLexiconRawAdConfigKeysForBundle(intelBundle);
        intel[@"note"] = @"来自用户主动导入的可选外部情报库；kind 1=返回NO 2=返回YES 3=拦截加载 4=拦截展示。仅作先验，按当前版本运行时重校验。";
        root[@"externalIntel"] = intel;
    }
    root[@"webViews"] = webViews;
    root[@"ruleGuide"] = ruleGuide;
    if (self.intent.screenshot && !self.bundle.cancelled) {
        NSData *image = FLEXingAIScreenshot(self.windows);
        if (image) root[@"screenshot"] = @{@"mimeType": @"image/jpeg", @"base64": [image base64EncodedStringWithOptions:0] ?: @""};
    }

    self.bundle.rootObject = root;
    self.bundle.nodeCount = self.nodeCounter;
    self.bundle.methodCount = self.methodCount;
    self.bundle.classCount = self.detailedClasses.count;
    self.bundle.loadedClassCount = self.loadedClassIndex.count;
    self.bundle.objectCount = self.objectRows.count;
    self.bundle.limitNotes = [self.limitNotes copy];

    FLEXingAICaptureCompletionBlock completion = self.completion;
    FLEXingAIContextBundle *bundle = self.bundle;
    if (completion) completion(bundle);
    [gFLEXingAIActiveSessions removeObject:self];
}

@end

#pragma mark - FLEXingAIContextBundle / Builder

@implementation FLEXingAIContextBundle
@end

@implementation FLEXingAIContextBuilder

+ (void)buildBundleWithIntent:(FLEXingAICaptureIntent *)intent
                     progress:(FLEXingAICaptureProgressBlock)progress
                    cancelled:(FLEXingAICaptureCancelBlock)cancelled
                   completion:(FLEXingAICaptureCompletionBlock)completion {
    NSAssert([NSThread isMainThread], @"FLEXingAIContextBuilder 必须在主线程采集 UIKit 视图树");
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gFLEXingAIActiveSessions = [NSMutableSet set];
    });
    FLEXingAICaptureSession *session = [[FLEXingAICaptureSession alloc] initWithIntent:intent
                                                                             progress:progress
                                                                          cancelCheck:cancelled
                                                                           completion:completion];
    [gFLEXingAIActiveSessions addObject:session];
    [session start];
}

+ (NSData *)dataForBundle:(FLEXingAIContextBundle *)bundle {
    if (!bundle.rootObject) return [NSData data];
    NSData *data = FLEXingAIJSONData(bundle.rootObject);
    bundle.analysisData = data;
    bundle.estimatedTokens = (NSUInteger)(data.length / 4);
    return data;
}

@end
