//
//  FLEXingPathSearch.m
//  FlexPatch — 通用「跨行 / 层级」搜索匹配
//

#import "FLEXingPathSearch.h"
#import "../Patches/FLEXingRuleModel.h"

@implementation FLEXingPathSearch

#pragma mark - 分词

+ (NSArray<NSString *> *)tokensForQuery:(NSString *)query {
    if (query.length == 0) return @[];

    // 空格 / 换行 / 全角空格之外的 ">" 也算层级分隔符：
    // 用户可以直接粘贴 ancestorSignature 里的 "A>B>C" 来搜。
    // 必须 mutableCopy：+whitespaceAndNewlineCharacterSet 返回的是不可变实例，
    // 直接 addCharactersInString: 会在运行期抛异常。
    NSMutableCharacterSet *separators = [NSCharacterSet.whitespaceAndNewlineCharacterSet mutableCopy];
    [separators addCharactersInString:@">"];

    NSArray<NSString *> *pieces = [query componentsSeparatedByCharactersInSet:separators];
    NSMutableArray<NSString *> *tokens = [NSMutableArray arrayWithCapacity:pieces.count];
    for (NSString *piece in pieces) {
        NSString *token = [piece stringByTrimmingCharactersInSet:
                           NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (token.length > 0) [tokens addObject:token];
    }
    return tokens;
}

+ (BOOL)isEmptyQuery:(NSString *)query {
    return [self tokensForQuery:query].count == 0;
}

#pragma mark - 层级匹配

+ (BOOL)matchesQuery:(NSString *)query levels:(NSArray<NSString *> *)levels {
    return [self matchesTokens:[self tokensForQuery:query] levels:levels];
}

+ (BOOL)matchesTokens:(NSArray<NSString *> *)tokens levels:(NSArray<NSString *> *)levels {
    if (tokens.count == 0) return YES;
    if (levels.count == 0) return NO;

    // levelIndex 只前进不后退；scanLocation 记录当前层内已经消费到的位置，
    // 保证「同一层里连续命中多个词」时也遵循出现顺序。
    NSUInteger levelIndex = 0;
    NSUInteger scanLocation = 0;

    for (NSString *token in tokens) {
        if (token.length == 0) continue;
        BOOL found = NO;

        while (levelIndex < levels.count) {
            id rawLevel = levels[levelIndex];
            NSString *level = [rawLevel isKindOfClass:NSString.class] ? (NSString *)rawLevel : @"";
            NSUInteger length = level.length;
            NSUInteger start = scanLocation < length ? scanLocation : length;

            NSRange range = NSMakeRange(NSNotFound, 0);
            if (start < length) {
                range = [level rangeOfString:token
                                    options:NSCaseInsensitiveSearch
                                      range:NSMakeRange(start, length - start)];
            }
            if (range.location != NSNotFound) {
                // 命中当前层：下一个词先在本层剩余部分找，找不到再跳到下一层。
                scanLocation = NSMaxRange(range);
                found = YES;
                break;
            }

            // 本层（剩余部分）没有这个词 → 进入下一层，从行首重新扫描。
            // 这就是「允许跳级」：a 在很外层、b 在很里层也能匹配。
            levelIndex += 1;
            scanLocation = 0;
        }

        if (!found) return NO;
    }
    return YES;
}

#pragma mark - 并列字段兜底

+ (BOOL)matchesQueryAnyOrder:(NSString *)query levels:(NSArray<NSString *> *)levels {
    return [self matchesTokensAnyOrder:[self tokensForQuery:query] levels:levels];
}

+ (BOOL)matchesTokensAnyOrder:(NSArray<NSString *> *)tokens levels:(NSArray<NSString *> *)levels {
    if (tokens.count == 0) return YES;
    if (levels.count == 0) return NO;

    for (NSString *token in tokens) {
        if (token.length == 0) continue;
        BOOL hit = NO;
        for (id rawLevel in levels) {
            NSString *level = [rawLevel isKindOfClass:NSString.class] ? (NSString *)rawLevel : @"";
            if ([level rangeOfString:token options:NSCaseInsensitiveSearch].location != NSNotFound) {
                hit = YES;
                break;
            }
        }
        if (!hit) return NO;
    }
    return YES;
}

+ (BOOL)matchesQuery:(NSString *)query text:(NSString *)text {
    return [self matchesQuery:query levels:@[text ?: @""]];
}

#pragma mark - 层级构造

+ (NSArray<NSString *> *)levelsFromPath:(NSString *)path {
    if (path.length == 0) return @[];
    NSMutableCharacterSet *separators =
        [[NSCharacterSet characterSetWithCharactersInString:@">/"] mutableCopy];
    NSArray<NSString *> *pieces = [path componentsSeparatedByCharactersInSet:separators];
    NSMutableArray<NSString *> *levels = [NSMutableArray arrayWithCapacity:pieces.count];
    for (NSString *piece in pieces) {
        NSString *part = [piece stringByTrimmingCharactersInSet:
                          NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (part.length > 0) [levels addObject:part];
    }
    return levels;
}

+ (NSArray<NSString *> *)levelsForRule:(FLEXingRule *)rule appName:(NSString *)appName {
    if (!rule) return @[];

    NSMutableArray<NSString *> *levels = [NSMutableArray arrayWithCapacity:16];
    void (^add)(NSString * _Nullable) = ^(NSString * _Nullable value) {
        if (value.length > 0) [levels addObject:value];
    };

    // 由外到内：窗口 → 视图祖先链（每一级单独成行）→ 命中类 → 方法 → 规则文本。
    // 这正是「一级 a / 二级 b / 三级 c」的层级来源。
    add(rule.windowClass);
    [levels addObjectsFromArray:[self levelsFromPath:rule.ancestorSignature]];
    add(rule.className);
    add(rule.selector);
    add(rule.name);
    add(rule.note);
    add(rule.value);
    add(rule.typeEncoding);
    add(rule.adFilterKeys);
    add(rule.conditionKeyPath);
    // P3a：多条件的属性路径与比较值也要能搜到（旧字段合成的条件同样收录，add 会去重）。
    for (FLEXingRuleCondition *condition in rule.effectiveConditions) {
        add(condition.keyPath);
        add(condition.value);
    }
    add(FLEXingRuleActionDisplayName(rule.action));
    add(FLEXingRuleLayerShortName(rule.layer));
    add(rule.bundleIdentifier);
    add(appName);

    return levels;
}

@end
