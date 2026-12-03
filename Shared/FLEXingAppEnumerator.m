//
//  FLEXingAppEnumerator.m
//  FlexPatch
//

#import "FLEXingAppEnumerator.h"
#import "FLEXingConfig.h"

@implementation FLEXingAppInfo

- (NSString *)description {
    return [NSString stringWithFormat:@"<%@: %@>", self.displayName, self.bundleIdentifier];
}

@end

@implementation FLEXingAppEnumerator

#pragma mark - Public

+ (NSArray<FLEXingAppInfo *> *)installedApplications {
    // 应用列表扫描要遍历多个 bundle 目录 + LSApplicationWorkspace，耗时明显。
    // 60 秒内复用结果，首页与「应用加载」页之间来回切换不再重复扫描。
    static NSArray<FLEXingAppInfo *> *cachedApplications;
    static NSTimeInterval cachedAt = 0;
    static NSLock *cacheLock;
    static dispatch_once_t cacheOnce;
    dispatch_once(&cacheOnce, ^{ cacheLock = [NSLock new]; });

    [cacheLock lock];
    BOOL cacheValid = (cachedApplications != nil &&
                       CFAbsoluteTimeGetCurrent() - cachedAt < 60.0);
    NSArray<FLEXingAppInfo *> *cached = cachedApplications;
    [cacheLock unlock];
    if (cacheValid) return cached;

    NSMutableDictionary<NSString *, FLEXingAppInfo *> *byIdentifier = [NSMutableDictionary dictionary];
    NSFileManager *fileManager = NSFileManager.defaultManager;

    // Everything below touches jailbreak paths and private API. An uncaught
    // exception must never escape: the app would terminate, so partial results
    // are always preferable to a crash.
    @try {
        for (NSDictionary<NSString *, id> *root in [self searchRoots]) {
            NSString *path = root[@"path"];
            NSNumber *depth = root[@"depth"];
            if (![path isKindOfClass:NSString.class] || path.length == 0) {
                continue;
            }
            if (![depth isKindOfClass:NSNumber.class]) {
                continue;
            }

            [self scanDirectory:path
                 remainingDepth:depth.integerValue
                        results:byIdentifier
                    fileManager:fileManager];
        }

        [self mergeWorkspaceApplicationsInto:byIdentifier];
    } @catch (NSException *exception) {
        NSLog(@"[FlexPatch] application enumeration aborted: %@", exception.reason);
    }

    NSArray<FLEXingAppInfo *> *applications = [byIdentifier.allValues
        sortedArrayUsingComparator:^NSComparisonResult(FLEXingAppInfo *first, FLEXingAppInfo *second) {
        return [first.displayName localizedCaseInsensitiveCompare:second.displayName];
    }];

    [cacheLock lock];
    cachedApplications = applications;
    cachedAt = CFAbsoluteTimeGetCurrent();
    [cacheLock unlock];
    return applications;
}

#pragma mark - Display name sanitization

// Some Info.plist files ship an unresolved build/localization placeholder such
// as "%app.name%" instead of a real name. LSApplicationWorkspace can return the
// same raw template for localizedName. Left untouched, that literal sorts to
// the very top of the list ( '%' < 'A' ) and looks like a real application.
static BOOL FLEXingIsUsableDisplayName(NSString *name) {
    if (![name isKindOfClass:NSString.class] || name.length == 0) {
        return NO;
    }
    if ([name isEqualToString:@"(null)"] || [name isEqualToString:@"<null>"]) {
        return NO;
    }
    // Pure placeholder token, e.g. "%app.name%" / "%APP_NAME%".
    if ([name hasPrefix:@"%"] && [name hasSuffix:@"%"] && name.length <= 64) {
        return NO;
    }
    // Placeholder token embedded anywhere in the string.
    NSRegularExpression *token = [NSRegularExpression regularExpressionWithPattern:@"%[A-Za-z_][A-Za-z0-9_.]*%" options:0 error:nil];
    if ([token numberOfMatchesInString:name options:0 range:NSMakeRange(0, name.length)] > 0) {
        return NO;
    }
    return YES;
}

// Picks the first real display name from an ordered candidate list and always
// returns a non-empty string so sorting and cell rendering never see nil.
static NSString *FLEXingCleanDisplayName(NSArray<NSString *> *candidates, NSString *fallback) {
    for (NSString *candidate in candidates) {
        NSString *trimmed = [candidate isKindOfClass:NSString.class]
            ? [candidate stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]
            : nil;
        if (FLEXingIsUsableDisplayName(trimmed)) {
            return trimmed;
        }
    }
    return fallback.length ? fallback : @"Unknown App";
}

#pragma mark - Search roots

+ (NSArray<NSDictionary<NSString *, id> *> *)searchRoots {
    NSMutableArray<NSDictionary<NSString *, id> *> *roots = [NSMutableArray array];

    void (^addRoot)(NSString *, NSInteger) = ^(NSString *path, NSInteger depth) {
        if (path.length == 0) {
            return;
        }
        [roots addObject:@{ @"path": path, @"depth": @(depth) }];
    };

    // App Store and system locations. These live outside jbroot.
    addRoot(@"/var/containers/Bundle/Application", 2);
    addRoot(@"/private/var/containers/Bundle/Application", 2);
    addRoot(@"/System/Applications", 0);
    // SpringBoard.app lives here, so the status bar host can be whitelisted too.
    addRoot(@"/System/Library/CoreServices", 0);

    // Jailbreak-installed applications. On roothide this resolves through
    // jbroot() to the randomized jailbreak root; on rootless it becomes
    // /var/jb/Applications.
    addRoot(FLEXING_ROOT_PATH_NS(@"/Applications"), 0);
    addRoot(FLEXING_ROOT_PATH_NS(@"/var/containers/Bundle/Application"), 2);

    // /var 与 /private/var、jbroot 与真实路径可能指向同一目录。
    // 去重后再扫描，避免同一批 bundle 被遍历两遍。
    NSMutableArray<NSDictionary<NSString *, id> *> *uniqueRoots = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSDictionary<NSString *, id> *root in roots) {
        NSString *resolved = [root[@"path"] stringByResolvingSymlinksInPath];
        if (resolved.length == 0 || [seen containsObject:resolved]) {
            continue;
        }
        [seen addObject:resolved];
        [uniqueRoots addObject:root];
    }

    return uniqueRoots;
}

#pragma mark - Filesystem scan

+ (void)scanDirectory:(NSString *)directory
       remainingDepth:(NSInteger)remainingDepth
              results:(NSMutableDictionary<NSString *, FLEXingAppInfo *> *)results
          fileManager:(NSFileManager *)fileManager {
    NSArray<NSString *> *children = [fileManager contentsOfDirectoryAtPath:directory error:nil];
    for (NSString *child in children) {
        NSString *path = [directory stringByAppendingPathComponent:child];
        BOOL isDirectory = NO;
        if (![fileManager fileExistsAtPath:path isDirectory:&isDirectory] || !isDirectory) {
            continue;
        }

        if ([path.pathExtension.lowercaseString isEqualToString:@"app"]) {
            FLEXingAppInfo *application = [self applicationAtPath:path];
            if (application && results[application.bundleIdentifier] == nil) {
                results[application.bundleIdentifier] = application;
            }
            continue;
        }

        if (remainingDepth > 0) {
            [self scanDirectory:path
                 remainingDepth:remainingDepth - 1
                        results:results
                    fileManager:fileManager];
        }
    }
}

+ (FLEXingAppInfo *)applicationAtPath:(NSString *)path {
    NSString *infoPath = [path stringByAppendingPathComponent:@"Info.plist"];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:infoPath];
    if (![info isKindOfClass:NSDictionary.class]) {
        return nil;
    }

    NSString *bundleIdentifier = info[@"CFBundleIdentifier"];
    if (![bundleIdentifier isKindOfClass:NSString.class] || bundleIdentifier.length == 0) {
        return nil;
    }

    NSString *fileName = path.lastPathComponent.stringByDeletingPathExtension;
    NSString *displayName = FLEXingCleanDisplayName(@[
        info[@"CFBundleDisplayName"] ?: @"",
        info[@"CFBundleName"] ?: @"",
        fileName ?: @""
    ], bundleIdentifier);

    FLEXingAppInfo *application = [FLEXingAppInfo new];
    application.displayName = displayName;
    application.bundleIdentifier = bundleIdentifier;
    application.systemApplication = [bundleIdentifier hasPrefix:@"com.apple."];
    NSString *executable = info[@"CFBundleExecutable"];
    application.executableName = [executable isKindOfClass:NSString.class] ? executable : fileName;
    application.bundlePath = path;
    return application;
}

#pragma mark - LSApplicationWorkspace fallback

// These selectors are resolved at runtime. ARC cannot prove ownership of their
// return values and the project builds with -Werror, so silence that one
// diagnostic around this method.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"

+ (void)mergeWorkspaceApplicationsInto:(NSMutableDictionary<NSString *, FLEXingAppInfo *> *)results {
    // LSApplicationWorkspace needs entitlements an app sandbox may not grant.
    // Any exception must stay contained here.
    @try {
        // Resolved at runtime so this target carries no link-time dependency on
        // the private MobileCoreServices class.
        Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
        if (!workspaceClass) {
            return;
        }

        id workspace = [workspaceClass performSelector:@selector(defaultWorkspace)];
        if (!workspace) {
            return;
        }

        SEL listSelector = NSSelectorFromString(@"allInstalledApplications");
        if (![workspace respondsToSelector:listSelector]) {
            return;
        }

        NSArray *proxies = [workspace performSelector:listSelector];
        if (![proxies isKindOfClass:NSArray.class]) {
            return;
        }

        for (id proxy in proxies) {
            NSString *(^stringValue)(NSString *) = ^NSString *(NSString *key) {
                SEL selector = NSSelectorFromString(key);
                if (![proxy respondsToSelector:selector]) {
                    return nil;
                }
                id value = [proxy performSelector:selector];
                return [value isKindOfClass:NSString.class] ? value : nil;
            };

            NSString *bundleIdentifier = stringValue(@"applicationIdentifier");
            if (bundleIdentifier.length == 0 || results[bundleIdentifier] != nil) {
                continue;
            }

            NSString *localizedName = stringValue(@"localizedName");
            NSString *itemName = stringValue(@"itemName");
            NSString *applicationType = stringValue(@"applicationType");

            NSString *displayName = FLEXingCleanDisplayName(@[
                localizedName ?: @"",
                itemName ?: @""
            ], bundleIdentifier);

            FLEXingAppInfo *application = [FLEXingAppInfo new];
            application.displayName = displayName;
            application.bundleIdentifier = bundleIdentifier;
            application.systemApplication = [applicationType isEqualToString:@"System"] || [bundleIdentifier hasPrefix:@"com.apple."];
            SEL urlSelector = NSSelectorFromString(@"bundleURL");
            if ([proxy respondsToSelector:urlSelector]) {
                id url = [proxy performSelector:urlSelector];
                if ([url isKindOfClass:NSURL.class]) application.bundlePath = [(NSURL *)url path];
            }
            results[bundleIdentifier] = application;
        }
    } @catch (NSException *exception) {
        NSLog(@"[FlexPatch] LSApplicationWorkspace fallback skipped: %@", exception.reason);
    }
}

#pragma clang diagnostic pop

@end
