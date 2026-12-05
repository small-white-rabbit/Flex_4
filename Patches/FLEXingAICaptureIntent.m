//
//  FLEXingAICaptureIntent.m
//  FlexPatch — AI 证据采集描述卡
//

#import "FLEXingAICaptureIntent.h"

@implementation FLEXingAICaptureIntent

- (instancetype)init {
    self = [super init];
    if (self) {
        _freeText = @"";
        _scene = @"feed";
        _adType = @"Feed";
        _timing = @"";
        _pageName = @"";
        _region = @"list";
        _listIndex = 0;
        _anchorText = @"";
        _visualCues = @[];
        _classCues = @[];
        _negativeCues = @[];
        _expectedEffect = @"removeClean";
        _screenshot = YES;
        _privacyRedact = YES;
    }
    return self;
}

- (NSDictionary *)dictionaryRepresentation {
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    result[@"freeText"] = self.freeText ?: @"";
    result[@"scene"] = self.scene ?: @"feed";
    result[@"adType"] = self.adType ?: @"Feed";
    result[@"timing"] = self.timing ?: @"";
    result[@"pageName"] = self.pageName ?: @"";
    result[@"region"] = self.region ?: @"list";
    result[@"listIndex"] = @(self.listIndex);
    result[@"anchorText"] = self.anchorText ?: @"";
    result[@"visualCues"] = self.visualCues ?: @[];
    result[@"classCues"] = self.classCues ?: @[];
    result[@"negativeCues"] = self.negativeCues ?: @[];
    result[@"expectedEffect"] = self.expectedEffect ?: @"removeClean";
    result[@"screenshot"] = @(self.screenshot);
    result[@"privacyRedact"] = @(self.privacyRedact);
    return result;
}

- (BOOL)isValid {
    return [self.freeText stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].length > 0;
}

- (id)copyWithZone:(NSZone *)zone {
    FLEXingAICaptureIntent *copy = [[FLEXingAICaptureIntent allocWithZone:zone] init];
    copy.freeText = self.freeText;
    copy.scene = self.scene;
    copy.adType = self.adType;
    copy.timing = self.timing;
    copy.pageName = self.pageName;
    copy.region = self.region;
    copy.listIndex = self.listIndex;
    copy.anchorText = self.anchorText;
    copy.visualCues = [self.visualCues copy];
    copy.classCues = [self.classCues copy];
    copy.negativeCues = [self.negativeCues copy];
    copy.expectedEffect = self.expectedEffect;
    copy.screenshot = self.screenshot;
    copy.privacyRedact = self.privacyRedact;
    return copy;
}

@end
