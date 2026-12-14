//
//  FLEXingTypeEncoding.m
//  FlexPatch — 类型编码解析工具（无 hook 依赖，tweak 与 Manager App 共用）
//

#import "FLEXingTypeEncoding.h"
#import "FLEXingRuleModel.h"
#import <UIKit/UIKit.h>
#import <string.h>

const NSInteger FLEXingReturnGroupCount = 8;

// 阶段1支持的签名白名单
// 返回类型：v(void) @(id) B(BOOL) i(int) l(long) q(long long) I(uint) L(ulong) Q(ulonglong) c(char) s(short) f(float) d(double)
// 参数类型：@ B i l q I L Q c s（不含结构体 { 、变参、block ^?）

static BOOL isSupportedReturnType(char c) {
    // 允许: void, id, BOOL, 整型族, char, short, float/double
    // CGFloat 在 64 位上编码为 'd'，是去占位空间最常用的返回值类型。
    return (c == 'v' || c == '@' || c == 'B' || c == '#' ||
            c == 'i' || c == 'l' || c == 'q' ||
            c == 'I' || c == 'L' || c == 'Q' ||
            c == 'c' || c == 'C' || c == 's' || c == 'S' ||
            c == 'f' || c == 'd');
}

static BOOL isSupportedArgType(char c) {
    // 'f'/'d' 也放行：typed IMP 的 skip / 改返回值不读参数，改参数则由
    // _makeSetArgumentIMPForRule 按实际类型生成（拼不出时自动改走转发引擎）。
    return (c == '@' || c == 'B' ||
            c == 'i' || c == 'l' || c == 'q' ||
            c == 'I' || c == 'L' || c == 'Q' ||
            c == 'c' || c == 'C' || c == 's' || c == 'S' ||
            c == 'f' || c == 'd' ||
            c == ':');  // SEL 也允许
}

/// 返回类型编码占用长度：结构体需要整段跳过，否则 {CGRect=...} 里的 '{' '=' 会被
/// 误当成参数类型，把刚放行的 CGRect 又判成「结构体参数」。
static NSUInteger FLEXingAIReturnTypeLength(const char *enc) {
    NSUInteger i = 0;
    while (enc[i] != '\0') {
        if (enc[i] == '{' || enc[i] == '(') {
            int depth = 0;
            while (enc[i] != '\0') {
                if (enc[i] == '{' || enc[i] == '(') depth++;
                if (enc[i] == '}' || enc[i] == ')') depth--;
                i++;
                if (depth == 0) break;
            }
            break;
        }
        i++;
    }
    return i;
}

@implementation FLEXingTypeEncoding

+ (nullable NSString *)unsupportedReasonForTypeEncoding:(NSString *)encoding {
    if (encoding.length == 0) return @"typeEncoding 为空";
    const char *enc = encoding.UTF8String;
    char retType = enc[0];

    // 只对精确 CGRect 开口子：任意 struct 返回仍拒绝，避免 ABI 猜错。
    if (retType == '{') {
        if (FLEXingRuleTypeEncodingIsCGRect(encoding)) return nil;
        return @"不支持结构体返回值（仅精确 CGRect 可用）";
    }
    if (retType == '(') return @"不支持联合体返回值";
    if (retType == 'b') return @"不支持位域返回值";
    if (retType == '^') return @"不支持指针返回值（阶段2实现）";
    if (!isSupportedReturnType(retType)) return [NSString stringWithFormat:@"不支持的返回类型 '%c'", retType];

    // 解析参数（跳过数字偏移，逐字符检查类型）
    // 格式：return_type [offset] self_type(_cmd_type) [arg_type [offset]]*
    NSInteger argCount = 0;
    BOOL parsingOffset = NO;
    for (NSInteger i = (NSInteger)FLEXingAIReturnTypeLength(enc); enc[i] != '\0'; i++) {
        char c = enc[i];
        if (c >= '0' && c <= '9') { parsingOffset = YES; continue; }
        parsingOffset = NO;
        if (c == '^') { return @"不支持指针类型参数（阶段2实现）"; }
        if (c == '{') { return @"不支持结构体类型参数（阶段2实现）"; }
        if (c == '[') { return @"不支持数组类型参数"; }
        if (c == '?' || c == 'D') { return @"不支持变参/long double 参数"; }
        if (!isSupportedArgType(c)) {
            return [NSString stringWithFormat:@"不支持的参数类型 '%c'", c];
        }
        argCount++;
        if (argCount > 4) return @"阶段1最多支持2个用户参数（self+_cmd 外）";
    }
    return nil; // 支持
}

+ (NSString *)readableDescriptionForTypeEncoding:(NSString *)encoding {
    if (encoding.length == 0) return @"(unknown)";
    NSDictionary *map = @{
        @"v": @"void", @"@": @"id", @"B": @"BOOL",
        @"i": @"int",  @"l": @"long", @"q": @"long long",
        @"I": @"unsigned int", @"L": @"unsigned long", @"Q": @"unsigned long long",
        @"c": @"char", @"C": @"unsigned char", @"s": @"short", @"S": @"unsigned short",
        @":": @"SEL", @"#": @"Class",
        @"f": @"float", @"d": @"double",
    };
    char ret = encoding.UTF8String[0];
    NSString *retStr = nil;
    if (ret == '{' && FLEXingRuleTypeEncodingIsCGRect(encoding)) retStr = @"CGRect";
    if (!retStr) retStr = map[[NSString stringWithFormat:@"%c", ret]] ?: [NSString stringWithFormat:@"'%c'", ret];
    return [NSString stringWithFormat:@"(%@)方法", retStr];
}

// ─── 类型 token 切分 / 消息转发兜底判定 ─────────────────────────────────────

/// 跳过一个完整类型，返回其后的位置（不含偏移数字）。
static const char *FLEXingSkipOneType(const char *p) {
    if (!p || !*p) return p;
    switch (*p) {
        case '@':
            p++;
            if (*p == '?') return p + 1;                     // block：@?
            if (*p == '"') {                                 // 带类名：@"NSString"
                const char *end = strchr(p + 1, '"');
                return end ? end + 1 : p + strlen(p);
            }
            return p;
        case '^':                                            // 指针：^ 后面跟一个完整类型
            return FLEXingSkipOneType(p + 1);
        case 'b':                                            // 位域：b + 位数
            p++;
            while (*p >= '0' && *p <= '9') p++;
            return p;
        case '{': case '(': case '[': {
            char open = *p;
            char close = (open == '{') ? '}' : (open == '(') ? ')' : ']';
            int depth = 0;
            do {
                if (*p == open) depth++;
                else if (*p == close) depth--;
                p++;
            } while (*p && depth > 0);
            return p;
        }
        default:
            return p + 1;
    }
}

+ (NSArray<NSString *> *)typeTokensForTypeEncoding:(NSString *)encoding {
    NSMutableArray<NSString *> *tokens = [NSMutableArray array];
    const char *p = encoding.UTF8String;
    while (p && *p) {
        while (*p && strchr("rnNoORVA", *p)) p++;           // 类型限定符（含 atomic 的 A）
        if (!*p) break;
        const char *start = p;
        p = FLEXingSkipOneType(p);
        if (p <= start) p = start + 1;                       // 防御：至少前进一个字符
        NSString *token = [[NSString alloc] initWithBytes:start length:(NSUInteger)(p - start)
                                                 encoding:NSUTF8StringEncoding];
        [tokens addObject:token ?: @"?"];
        while (*p == '-' || (*p >= '0' && *p <= '9')) p++;  // 偏移数字
    }
    return tokens;
}

+ (NSString *)forwardUnsupportedReasonForTypeEncoding:(NSString *)encoding action:(NSInteger)action {
    return [self forwardUnsupportedReasonForTypeEncoding:encoding action:action valueType:-1
                                                   value:nil argumentIndex:0];
}

+ (BOOL)literalIsZeroForValueType:(NSInteger)valueType value:(NSString *)value {
    if (valueType == FLEXingRuleValueTypeNull || valueType == FLEXingRuleValueTypeVoid) return YES;
    NSString *lower = value.lowercaseString ?: @"";
    return value.length == 0 || [value isEqualToString:@"0"] ||
           [lower isEqualToString:@"nil"] || [lower isEqualToString:@"null"] ||
           [value isEqualToString:@"(FLNULL)"];
}

+ (NSString *)forwardUnsupportedReasonForTypeEncoding:(NSString *)encoding
                                               action:(NSInteger)action
                                            valueType:(NSInteger)valueType
                                                value:(NSString *)value {
    return [self forwardUnsupportedReasonForTypeEncoding:encoding action:action valueType:valueType
                                                   value:value argumentIndex:0];
}

+ (NSString *)forwardUnsupportedReasonForTypeEncoding:(NSString *)encoding
                                               action:(NSInteger)action
                                            valueType:(NSInteger)valueType
                                                value:(NSString *)value
                                        argumentIndex:(NSInteger)argumentIndex {
    if (encoding.length == 0) return @"typeEncoding 为空";
    if (action != FLEXingRuleActionSkip &&
        action != FLEXingRuleActionReturnValue &&
        action != FLEXingRuleActionCallOrigThenOverride &&
        action != FLEXingRuleActionSetArgument) {
        return @"转发兜底只支持「跳过」「改返回值」「原方法后改返回值」「改参数」";
    }

    NSArray<NSString *> *tokens = [self typeTokensForTypeEncoding:encoding];
    if (tokens.count < 3) return @"typeEncoding 不完整";

    unichar ret = [tokens[0] characterAtIndex:0];
    if (ret == '(') return @"返回联合体，转发也接不了";
    if (ret == 'b') return @"返回位域，转发也接不了";
    if (ret == '[') return @"返回 C 数组，转发也接不了";
    if (ret == '?') return @"返回类型未知，转发也接不了";
#if !(defined(__arm64__) || defined(__aarch64__))
    // x86_64 模拟器的大结构体返回走 _stret 入口，P0 只探测普通 _objc_msgForward。
    if (ret == '{') return @"非 arm64 环境不支持结构体返回的转发";
#endif

    for (NSUInteger i = 3; i < tokens.count; i++) {
        unichar c = [tokens[i] characterAtIndex:0];
        if (c == '[') return [NSString stringWithFormat:@"参数 #%lu 是 C 数组，转发也接不了", (unsigned long)(i - 2)];
        if (c == '(') return [NSString stringWithFormat:@"参数 #%lu 是联合体，转发也接不了", (unsigned long)(i - 2)];
        if (c == 'b') return [NSString stringWithFormat:@"参数 #%lu 是位域，转发也接不了", (unsigned long)(i - 2)];
        if (c == '?') return [NSString stringWithFormat:@"参数 #%lu 类型未知，转发也接不了", (unsigned long)(i - 2)];
        if (c == 'D') return [NSString stringWithFormat:@"参数 #%lu 是 long double，转发也接不了", (unsigned long)(i - 2)];
    }

    if (action == FLEXingRuleActionCallOrigThenOverride && ret == 'v') {
        return @"void 方法没有返回值可改，请改用「跳过」";
    }
    // 指针 / C 字符串 / SEL / 结构体：只允许整块置零，写别的值会造野指针或写坏返回缓冲区（R9 / R10）
    if (valueType >= 0 &&
        (action == FLEXingRuleActionReturnValue || action == FLEXingRuleActionCallOrigThenOverride) &&
        (ret == '^' || ret == '*' || ret == ':' || ret == '{')) {
        if (![self literalIsZeroForValueType:valueType value:value]) {
            return @"返回指针 / C 字符串 / SEL / 结构体的方法只能置空（nil / 0）";
        }
    }

    // P2：改参数
    if (action == FLEXingRuleActionSetArgument) {
        NSUInteger userArgs = tokens.count - 3;
        NSInteger index = argumentIndex > 0 ? argumentIndex : 1;
        if (userArgs == 0) return @"这个方法没有参数，改不了";
        if ((NSUInteger)index > userArgs) {
            return [NSString stringWithFormat:@"参数 #%ld 不存在：这个方法只有 %lu 个参数",
                    (long)index, (unsigned long)userArgs];
        }
        NSString *argToken = tokens[2 + (NSUInteger)index];
        unichar a = [argToken characterAtIndex:0];
        if (a == '{') {
            return [NSString stringWithFormat:@"参数 #%ld 是结构体，改不了（会写坏调用栈）", (long)index];
        }
        BOOL pointerLike = (a == '^' || a == '*' || a == ':' || [argToken isEqualToString:@"@?"]);
        if (pointerLike && valueType >= 0 && ![self literalIsZeroForValueType:valueType value:value]) {
            return [NSString stringWithFormat:@"参数 #%ld 是指针 / C 字符串 / SEL / Block，只能改成 nil / 0",
                    (long)index];
        }
    }
    return nil;
}

// ─── 返回类型分组 ────────────────────────────────────────────────────────

/// 跳过类型限定符（const / in / inout / out / bycopy / byref / oneway），取第一个真正的类型字符。
static unichar FLEXingFirstTypeChar(NSString *encoding) {
    NSUInteger length = encoding.length;
    for (NSUInteger i = 0; i < length; i++) {
        unichar c = [encoding characterAtIndex:i];
        if (c == 'r' || c == 'n' || c == 'N' || c == 'o' ||
            c == 'O' || c == 'R' || c == 'V') continue;
        return c;
    }
    return 0;
}

+ (FLEXingReturnGroup)returnGroupForTypeEncoding:(NSString *)encoding {
    if (encoding.length == 0) return FLEXingReturnGroupUnknown;
    switch (FLEXingFirstTypeChar(encoding)) {
        case 'B': case 'c': case 'C':
            return FLEXingReturnGroupBool;
        case 'i': case 'l': case 'q': case 's':
        case 'I': case 'L': case 'Q': case 'S':
            return FLEXingReturnGroupInteger;
        case 'f': case 'd':
            return FLEXingReturnGroupFloat;
        case '@':
            return FLEXingReturnGroupObject;
        case 'v':
            return FLEXingReturnGroupVoid;
        case '#': case ':': case '*': case '^':
            return FLEXingReturnGroupPointer;
        case '{': case '(': case '[':
            return FLEXingReturnGroupStruct;
        default:
            return FLEXingReturnGroupUnknown;
    }
}

+ (UIColor *)colorForReturnGroup:(FLEXingReturnGroup)group {
    switch (group) {
        case FLEXingReturnGroupBool:    return UIColor.systemGreenColor;
        case FLEXingReturnGroupInteger: return UIColor.systemBlueColor;
        case FLEXingReturnGroupFloat:   return UIColor.systemTealColor;
        case FLEXingReturnGroupObject:  return UIColor.systemPurpleColor;
        case FLEXingReturnGroupVoid:    return UIColor.systemGrayColor;
        case FLEXingReturnGroupPointer: return UIColor.systemOrangeColor;
        case FLEXingReturnGroupStruct:  return UIColor.systemRedColor;
        default:                        return UIColor.tertiaryLabelColor;
    }
}

+ (NSString *)titleForReturnGroup:(FLEXingReturnGroup)group {
    switch (group) {
        case FLEXingReturnGroupBool:    return @"BOOL";
        case FLEXingReturnGroupInteger: return @"整数";
        case FLEXingReturnGroupFloat:   return @"小数";
        case FLEXingReturnGroupObject:  return @"对象";
        case FLEXingReturnGroupVoid:    return @"void";
        case FLEXingReturnGroupPointer: return @"指针 / Class / SEL";
        case FLEXingReturnGroupStruct:  return @"结构体";
        default:                        return @"其它";
    }
}

static UIImage *FLEXingTemplateSymbol(NSString *name) {
    UIImageSymbolConfiguration *config =
        [UIImageSymbolConfiguration configurationWithPointSize:10 weight:UIImageSymbolWeightBold];
    UIImage *image = [UIImage systemImageNamed:name withConfiguration:config];
    return [image imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}

+ (UIImage *)returnGroupDotImage {
    static UIImage *image;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ image = FLEXingTemplateSymbol(@"circle.fill"); });
    return image;
}

+ (UIImage *)keyMethodDotImage {
    static UIImage *image;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ image = FLEXingTemplateSymbol(@"star.circle.fill"); });
    return image;
}

// ─── 关键方法提示 ────────────────────────────────────────────────────────

/// 把 selector 按驼峰 / 下划线 / 冒号拆成小写单词：isVIPUser → is, vip, user。
static NSArray<NSString *> *FLEXingSelectorWords(NSString *selector) {
    NSMutableArray<NSString *> *words = [NSMutableArray array];
    NSMutableString *current = [NSMutableString string];
    NSUInteger length = selector.length;
    NSCharacterSet *upper = NSCharacterSet.uppercaseLetterCharacterSet;
    NSCharacterSet *lower = NSCharacterSet.lowercaseLetterCharacterSet;
    NSCharacterSet *digit = NSCharacterSet.decimalDigitCharacterSet;

    for (NSUInteger i = 0; i < length; i++) {
        unichar c = [selector characterAtIndex:i];
        BOOL isUpper = [upper characterIsMember:c];
        BOOL isLower = [lower characterIsMember:c];
        BOOL isDigit = [digit characterIsMember:c];
        if (!isUpper && !isLower && !isDigit) {
            if (current.length) { [words addObject:current.lowercaseString]; [current setString:@""]; }
            continue;
        }
        if (isUpper && current.length > 0) {
            unichar prev = [selector characterAtIndex:i - 1];
            BOOL prevUpper = [upper characterIsMember:prev];
            BOOL nextLower = (i + 1 < length) && [lower characterIsMember:[selector characterAtIndex:i + 1]];
            // aB → 断开；ABc 里的 B → 断开（VIPUser 的 U）
            if (!prevUpper || nextLower) {
                [words addObject:current.lowercaseString];
                [current setString:@""];
            }
        }
        [current appendFormat:@"%C", c];
    }
    if (current.length) [words addObject:current.lowercaseString];
    return words;
}

+ (NSString *)keyMethodHintForSelector:(NSString *)selector typeEncoding:(NSString *)encoding {
    if (selector.length == 0) return nil;
    FLEXingReturnGroup group = [self returnGroupForTypeEncoding:encoding];
    BOOL switchLike = (group == FLEXingReturnGroupBool ||
                       group == FLEXingReturnGroupInteger ||
                       group == FLEXingReturnGroupFloat);
    BOOL voidReturn = (group == FLEXingReturnGroupVoid);
    if (!switchLike && !voidReturn) return nil;

    static NSSet<NSString *> *payWords, *adWords;
    static NSArray<NSString *> *payPrefixes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        payWords = [NSSet setWithArray:@[
            @"vip", @"svip", @"premium", @"pro", @"member", @"membership", @"paid",
            @"purchase", @"purchased", @"unlock", @"unlocked", @"trial",
            @"license", @"licensed", @"expired", @"expire", @"vipuser",
        ]];
        payPrefixes = @[@"subscri", @"entitle", @"purchas", @"premium", @"expir"];
        adWords = [NSSet setWithArray:@[
            @"ad", @"ads", @"advert", @"adverts", @"advertising", @"advertisement",
            @"banner", @"splash", @"interstitial", @"rewarded", @"admob",
        ]];
    });

    for (NSString *word in FLEXingSelectorWords(selector)) {
        if ([adWords containsObject:word]) return word;
        if (!switchLike) continue;   // void 只认广告词（showAd / loadSplashAd）
        if ([payWords containsObject:word]) return word;
        for (NSString *prefix in payPrefixes) {
            if ([word hasPrefix:prefix]) return word;
        }
    }
    return nil;
}

@end
