//
//  FLEXingTypeEncoding.m
//  FlexPatch — 类型编码解析工具（无 hook 依赖，tweak 与 Manager App 共用）
//

#import "FLEXingTypeEncoding.h"
#import "FLEXingRuleModel.h"

// 阶段1支持的签名白名单
// 返回类型：v(void) @(id) B(BOOL) i(int) l(long) q(long long) I(uint) L(ulong) Q(ulonglong) c(char) s(short) f(float) d(double)
// 参数类型：@ B i l q I L Q c s（不含结构体 { 、变参、block ^?）

static BOOL isSupportedReturnType(char c) {
    // 允许: void, id, BOOL, 整型族, char, short, float/double
    // CGFloat 在 64 位上编码为 'd'，是去占位空间最常用的返回值类型。
    return (c == 'v' || c == '@' || c == 'B' || c == '#' ||
            c == 'i' || c == 'l' || c == 'q' ||
            c == 'I' || c == 'L' || c == 'Q' ||
            c == 'c' || c == 's' ||
            c == 'f' || c == 'd');
}

static BOOL isSupportedArgType(char c) {
    return (c == '@' || c == 'B' ||
            c == 'i' || c == 'l' || c == 'q' ||
            c == 'I' || c == 'L' || c == 'Q' ||
            c == 'c' || c == 's' ||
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
        @"c": @"char", @"s": @"short", @":": @"SEL", @"#": @"Class",
        @"f": @"float", @"d": @"double",
    };
    char ret = encoding.UTF8String[0];
    NSString *retStr = nil;
    if (ret == '{' && FLEXingRuleTypeEncodingIsCGRect(encoding)) retStr = @"CGRect";
    if (!retStr) retStr = map[[NSString stringWithFormat:@"%c", ret]] ?: [NSString stringWithFormat:@"'%c'", ret];
    return [NSString stringWithFormat:@"(%@)方法", retStr];
}

@end
