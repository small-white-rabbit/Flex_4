//
//  FLEXingAICaptureIntent.m
//  FlexPatch — AI 分析采集参数（简化版）
//

#import "FLEXingAICaptureIntent.h"

@implementation FLEXingAICaptureIntent

- (instancetype)init {
    self = [super init];
    if (self) {
        _freeText = @"";
        _focusClassNames = @[];
        _screenshot = NO;
        _privacyRedact = YES;
        _includeClassReferences = YES;
    }
    return self;
}

- (NSDictionary *)dictionaryRepresentation {
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    result[@"freeText"] = self.freeText ?: @"";
    result[@"focusClassNames"] = self.focusClassNames ?: @[];
    result[@"screenshot"] = @(self.screenshot);
    result[@"privacyRedact"] = @(self.privacyRedact);
    result[@"includeClassReferences"] = @(self.includeClassReferences);
    return result;
}

- (BOOL)isValid {
    return YES;
}

- (id)copyWithZone:(NSZone *)zone {
    FLEXingAICaptureIntent *copy = [[FLEXingAICaptureIntent allocWithZone:zone] init];
    copy.freeText = self.freeText;
    copy.focusClassNames = [self.focusClassNames copy] ?: @[];
    copy.screenshot = self.screenshot;
    copy.privacyRedact = self.privacyRedact;
    copy.includeClassReferences = self.includeClassReferences;
    return copy;
}

@end
