//
//  FLEXingAppIconLoader.m
//  FLEXingManager
//

#import "FLEXingAppIconLoader.h"
#import <CoreFoundation/CoreFoundation.h>
#import <objc/message.h>
#import <dlfcn.h>

/// 从 .app 目录里的传统 PNG 图标文件读图；资源目录（Assets.car）型应用会读不到。
static UIImage *FLEXingIconFromBundlePath(NSString *bundlePath) {
    if (bundlePath.length == 0) return nil;

    NSMutableArray<NSString *> *names = [NSMutableArray array];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:
                          [bundlePath stringByAppendingPathComponent:@"Info.plist"]];
    if ([info isKindOfClass:NSDictionary.class]) {
        NSDictionary *icons = info[@"CFBundleIcons"];
        if (![icons isKindOfClass:NSDictionary.class]) icons = info[@"CFBundleIcons~ipad"];
        if ([icons isKindOfClass:NSDictionary.class]) {
            NSDictionary *primary = icons[@"CFBundlePrimaryIcon"];
            if ([primary isKindOfClass:NSDictionary.class]) {
                NSArray *files = primary[@"CFBundleIconFiles"];
                if ([files isKindOfClass:NSArray.class]) [names addObjectsFromArray:files];
                NSString *iconName = primary[@"CFBundleIconName"];
                if ([iconName isKindOfClass:NSString.class]) [names addObject:iconName];
            }
        }
        NSString *legacy = info[@"CFBundleIconFile"];
        if ([legacy isKindOfClass:NSString.class] && legacy.length > 0) [names addObject:legacy];
    }
    [names addObjectsFromArray:@[@"AppIcon60x60", @"AppIcon76x76", @"Icon-60", @"Icon", @"AppIcon"]];

    NSFileManager *manager = [NSFileManager defaultManager];
    NSArray<NSString *> *suffixes = @[@"@3x.png", @"@2x.png", @".png"];
    for (NSString *name in names) {
        if (![name isKindOfClass:NSString.class] || name.length == 0) continue;
        NSString *base = name;
        if ([base.pathExtension.lowercaseString isEqualToString:@"png"]) {
            base = base.stringByDeletingPathExtension;
        }
        for (NSString *suffix in suffixes) {
            NSString *path = [bundlePath stringByAppendingPathComponent:[base stringByAppendingString:suffix]];
            if ([manager fileExistsAtPath:path]) {
                UIImage *image = [UIImage imageWithContentsOfFile:path];
                if (image) return image;
            }
        }
    }
    return nil;
}

/// 从 Assets.car 资源目录里按常见图标名取图（纯资源目录型 App 没有独立 PNG 文件）。
static UIImage *FLEXingIconFromBundleAssets(NSString *bundlePath) {
    if (bundlePath.length == 0) return nil;
    NSBundle *bundle = [NSBundle bundleWithPath:bundlePath];
    if (!bundle) return nil;

    NSArray<NSString *> *candidates = @[
        @"AppIcon60x60", @"AppIcon76x76", @"AppIcon",
        @"AppIcon60x60@2x", @"AppIcon60x60@3x",
    ];
    for (NSString *name in candidates) {
        UIImage *image = [UIImage imageNamed:name
                                    inBundle:bundle
               compatibleWithTraitCollection:nil];
        if (image) return image;
    }
    return nil;
}

/// LSApplicationProxy 的 iconDataForVariant:，不依赖 App 自身进程能否读图标资源。
static UIImage *FLEXingIconFromProxyData(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) return nil;
    Class proxyClass = NSClassFromString(@"LSApplicationProxy");
    if (!proxyClass) return nil;
    SEL proxySelector = @selector(applicationProxyForIdentifier:);
    if (![proxyClass respondsToSelector:proxySelector]) return nil;
    id proxy = [proxyClass performSelector:proxySelector withObject:bundleIdentifier];
    if (!proxy) return nil;

    SEL variantSelector = NSSelectorFromString(@"iconDataForVariant:");
    if ([proxy respondsToSelector:variantSelector]) {
        typedef id (*IconDataFunction)(id, SEL, unsigned int);
        IconDataFunction function = (IconDataFunction)[proxy methodForSelector:variantSelector];
        for (unsigned int variant = 0; variant <= 3; variant++) {
            id result = function(proxy, variantSelector, variant);
            if ([result isKindOfClass:NSData.class] && ((NSData *)result).length > 0) {
                UIImage *image = [UIImage imageWithData:(NSData *)result];
                if (image) return image;
            }
        }
    }

    SEL optionsSelector = NSSelectorFromString(@"iconDataForVariant:withOptions:");
    if ([proxy respondsToSelector:optionsSelector]) {
        typedef id (*IconDataOptionsFunction)(id, SEL, unsigned int, id);
        IconDataOptionsFunction function = (IconDataOptionsFunction)[proxy methodForSelector:optionsSelector];
        for (unsigned int variant = 0; variant <= 3; variant++) {
            id result = function(proxy, optionsSelector, variant, nil);
            if ([result isKindOfClass:NSData.class] && ((NSData *)result).length > 0) {
                UIImage *image = [UIImage imageWithData:(NSData *)result];
                if (image) return image;
            }
        }
    }
    return nil;
}

/// SpringBoardServices 的图标接口，兼容资源目录型应用（Assets.car）。
static UIImage *FLEXingSpringBoardIcon(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) return nil;

    static void *handle = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        handle = dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices",
                        RTLD_LAZY);
    });
    if (!handle) return nil;

    typedef CFTypeRef (*IconFunction)(CFStringRef);
    IconFunction function = (IconFunction)dlsym(handle, "SBSCopyIconImagePNGDataForDisplayIdentifier");
    if (!function) return nil;

    CFTypeRef data = function((__bridge CFStringRef)bundleIdentifier);
    if (!data) return nil;
    if (CFGetTypeID(data) != CFDataGetTypeID()) {
        CFRelease(data);
        return nil;
    }
    NSData *pngData = (__bridge_transfer NSData *)data;
    return [UIImage imageWithData:pngData];
}

/// 把图标缩到固定尺寸并切圆角。
static UIImage *FLEXingRoundedIcon(UIImage *image, CGFloat side) {
    if (!image) return nil;
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(side, side)];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGRect rect = CGRectMake(0, 0, side, side);
        UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:rect cornerRadius:side * 0.22];
        [path addClip];
        [image drawInRect:rect];
    }];
}

@implementation FLEXingAppIconLoader

+ (nullable UIImage *)iconForBundleIdentifier:(NSString *)bundleIdentifier
                                  bundlePath:(nullable NSString *)bundlePath
                                        side:(CGFloat)side {
    if (bundleIdentifier.length == 0) return nil;

    UIImage *icon = FLEXingIconFromBundlePath(bundlePath);
    if (!icon) icon = FLEXingIconFromBundleAssets(bundlePath);
    if (!icon) icon = FLEXingIconFromProxyData(bundleIdentifier);

    // UIKit 私有接口：老版本用 scale，新版本再尝试 format 变体（默认/深色/着色）。
    if (!icon) {
        SEL imageSelector = NSSelectorFromString(@"_applicationIconImageForBundleIdentifier:scale:");
        if ([UIImage respondsToSelector:imageSelector]) {
            typedef UIImage *(*IconFunction)(id, SEL, NSString *, CGFloat);
            icon = ((IconFunction)objc_msgSend)([UIImage class], imageSelector,
                                               bundleIdentifier, UIScreen.mainScreen.scale);
        }
    }

    if (!icon) {
        SEL formatSelector = NSSelectorFromString(@"_applicationIconImageForBundleIdentifier:format:scale:");
        if ([UIImage respondsToSelector:formatSelector]) {
            typedef UIImage *(*IconFormatFunction)(id, SEL, NSString *, NSInteger, CGFloat);
            IconFormatFunction function = (IconFormatFunction)[UIImage methodForSelector:formatSelector];
            for (NSInteger format = 0; format <= 3 && !icon; format++) {
                icon = function([UIImage class], formatSelector,
                                bundleIdentifier, format, UIScreen.mainScreen.scale);
            }
        }
    }

    if (!icon) {
        Class proxyClass = NSClassFromString(@"LSApplicationProxy");
        SEL proxySelector = @selector(applicationProxyForIdentifier:);
        if (proxyClass && [proxyClass respondsToSelector:proxySelector]) {
            id proxy = [proxyClass performSelector:proxySelector withObject:bundleIdentifier];
            SEL proxyIconSelector = NSSelectorFromString(@"iconForStyle:");
            if ([proxy respondsToSelector:proxyIconSelector]) {
                typedef id (*ProxyIconFunction)(id, SEL, NSInteger);
                id styleIcon = ((ProxyIconFunction)objc_msgSend)(proxy, proxyIconSelector, 0);
                if ([styleIcon isKindOfClass:UIImage.class]) icon = styleIcon;
            }
        }
    }

    if (!icon) icon = FLEXingSpringBoardIcon(bundleIdentifier);
    return icon ? FLEXingRoundedIcon(icon, side) : nil;
}

+ (UIImage *)placeholderIconForDisplayName:(nullable NSString *)displayName
                                      side:(CGFloat)side {
    NSString *initial = displayName.length > 0
        ? [[displayName substringToIndex:1] uppercaseString] : @"?";

    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(side, side)];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGRect rect = CGRectMake(0, 0, side, side);
        UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:rect
                                                        cornerRadius:side * 0.22];
        [UIColor.tertiarySystemFillColor setFill];
        [path fill];

        NSDictionary<NSAttributedStringKey, id> *attributes = @{
            NSFontAttributeName: [UIFont systemFontOfSize:side * 0.42 weight:UIFontWeightSemibold],
            NSForegroundColorAttributeName: UIColor.secondaryLabelColor,
        };
        CGSize textSize = [initial sizeWithAttributes:attributes];
        [initial drawAtPoint:CGPointMake((side - textSize.width) / 2.0,
                                         (side - textSize.height) / 2.0)
              withAttributes:attributes];
    }];
}

@end
