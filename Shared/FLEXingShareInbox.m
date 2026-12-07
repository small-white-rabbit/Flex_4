//
//  FLEXingShareInbox.m
//  FlexPatch
//

#import "FLEXingShareInbox.h"
#import "FLEXingConfig.h"
#import <CoreFoundation/CoreFoundation.h>
#import <stdlib.h>

NSString * const FLEXingShareInboxDidChangeNotification =
    @"com.github.devnoname120.flexing.shareinbox";

static NSString *FLEXingShareInboxSanitizedComponent(NSString *raw, NSString *fallback) {
    NSString *name = [raw lastPathComponent] ?: @"";
    if (name.length == 0) return fallback;

    NSCharacterSet *invalid = [NSCharacterSet characterSetWithCharactersInString:@"/\\:*?\"<>|\r\n\t"];
    name = [[name componentsSeparatedByCharactersInSet:invalid] componentsJoinedByString:@"-"];
    name = [name stringByTrimmingCharactersInSet:
            [NSCharacterSet characterSetWithCharactersInString:@"-. "]];
    if (name.length == 0) return fallback;
    if (name.length > 80) name = [name substringToIndex:80];
    return name;
}

NSString *FLEXingShareInboxDirectory(void) {
    return FLEXING_ROOT_PATH_NS(@"/var/mobile/Library/Preferences/FLEXingShareInbox");
}

static BOOL FLEXingShareInboxEnsureDirectory(NSError **error) {
    NSString *directory = FLEXingShareInboxDirectory();
    BOOL isDirectory = NO;
    NSFileManager *manager = NSFileManager.defaultManager;

    if ([manager fileExistsAtPath:directory isDirectory:&isDirectory]) {
        return isDirectory;
    }

    return [manager createDirectoryAtPath:directory
              withIntermediateDirectories:YES
                               attributes:@{NSFilePosixPermissions: @(0755)}
                                    error:error];
}

static void FLEXingShareInboxPostChangeNotification(void) {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         (__bridge CFStringRef)FLEXingShareInboxDidChangeNotification,
                                         NULL, NULL, YES);
}

NSArray<NSDictionary *> *FLEXingShareInboxItems(void) {
    NSString *directory = FLEXingShareInboxDirectory();
    NSFileManager *manager = NSFileManager.defaultManager;
    NSArray<NSString *> *names = [manager contentsOfDirectoryAtPath:directory error:nil] ?: @[];

    NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
    for (NSString *name in names) {
        if ([name hasPrefix:@"."]) continue;
        NSString *path = [directory stringByAppendingPathComponent:name];
        NSDictionary *attributes = [manager attributesOfItemAtPath:path error:nil];
        if (!attributes || ![attributes[NSFileType] isEqualToString:NSFileTypeRegular]) continue;

        [items addObject:@{
            @"path": path,
            @"name": name,
            @"size": attributes[NSFileSize] ?: @(0),
            @"modifiedDate": attributes[NSFileModificationDate] ?: NSDate.date,
        }];
    }

    return [items sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *lhs, NSDictionary *rhs) {
        return [(NSDate *)rhs[@"modifiedDate"] compare:(NSDate *)lhs[@"modifiedDate"]];
    }];
}

NSUInteger FLEXingShareInboxItemCount(void) {
    return FLEXingShareInboxItems().count;
}

static NSString *FLEXingShareInboxUniqueName(NSString *originalName) {
    NSTimeInterval stamp = NSDate.date.timeIntervalSince1970;
    uint32_t random = arc4random_uniform(0xFFFF);
    NSString *prefix = [NSString stringWithFormat:@"%.0f-%04x-", stamp, random];
    return [prefix stringByAppendingString:originalName];
}

BOOL FLEXingShareInboxStoreItemAtURL(NSURL *url, NSError **error) {
    if (!url.isFileURL) {
        if (error) {
            *error = [NSError errorWithDomain:@"FLEXingShareInbox"
                                         code:1
                                     userInfo:@{NSLocalizedDescriptionKey: @"不是本地文件 URL"}];
        }
        return NO;
    }

    if (!FLEXingShareInboxEnsureDirectory(error)) {
        return NO;
    }

    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSString *originalName = FLEXingShareInboxSanitizedComponent(url.lastPathComponent, @"SharedItem");
    NSString *target = [FLEXingShareInboxDirectory()
        stringByAppendingPathComponent:FLEXingShareInboxUniqueName(originalName)];

    NSError *copyError = nil;
    BOOL ok = [NSFileManager.defaultManager copyItemAtURL:url toURL:[NSURL fileURLWithPath:target]
                                                    error:&copyError];
    if (scoped) [url stopAccessingSecurityScopedResource];

    if (!ok) {
        if (error) *error = copyError;
        return NO;
    }

    [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions: @(0644)}
                                   ofItemAtPath:target
                                          error:nil];
    FLEXingShareInboxPostChangeNotification();
    return YES;
}

BOOL FLEXingShareInboxStoreText(NSString *text, NSString *filenameHint, NSError **error) {
    if (text.length == 0) {
        if (error) {
            *error = [NSError errorWithDomain:@"FLEXingShareInbox"
                                         code:2
                                     userInfo:@{NSLocalizedDescriptionKey: @"分享内容为空"}];
        }
        return NO;
    }

    if (!FLEXingShareInboxEnsureDirectory(error)) {
        return NO;
    }

    NSString *base = FLEXingShareInboxSanitizedComponent(filenameHint ?: @"SharedText.txt", @"SharedText.txt");
    if (![base.pathExtension isEqualToString:@"txt"]) {
        base = [base stringByAppendingPathExtension:@"txt"];
    }

    NSString *target = [FLEXingShareInboxDirectory()
        stringByAppendingPathComponent:FLEXingShareInboxUniqueName(base)];

    NSError *writeError = nil;
    BOOL ok = [text writeToFile:target atomically:YES encoding:NSUTF8StringEncoding error:&writeError];
    if (!ok) {
        if (error) *error = writeError;
        return NO;
    }

    [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions: @(0644)}
                                   ofItemAtPath:target
                                          error:nil];
    FLEXingShareInboxPostChangeNotification();
    return YES;
}

BOOL FLEXingShareInboxRemoveItemAtPath(NSString *path) {
    if (path.length == 0) return NO;
    // 只允许删收件箱里的东西，避免调用方传错路径把别处文件删了。
    if (![path hasPrefix:FLEXingShareInboxDirectory()]) return NO;

    BOOL ok = [NSFileManager.defaultManager removeItemAtPath:path error:nil];
    if (ok) FLEXingShareInboxPostChangeNotification();
    return ok;
}

NSUInteger FLEXingShareInboxClearAll(void) {
    NSUInteger removed = 0;
    for (NSDictionary *item in FLEXingShareInboxItems()) {
        if (FLEXingShareInboxRemoveItemAtPath(item[@"path"])) removed++;
    }
    return removed;
}
