//
//  SpringBoard.xm
//  FLEXing
//  
//  Created by Tanner Bennett on 2019-11-25
//  Copyright © 2019 Tanner Bennett. All rights reserved.
//

//-------------------------------//
// This file is for iOS 13+ only //
//    Credit:  DGh0st/FLEXall    //
//-------------------------------//

#import "Interfaces.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

// Tweak.xm 里的进程级状态。Tweak.xm 在 Makefile 的 _FILES 里排在前面，
// 其 %ctor 先于本文件执行，所以这里读到的 initialized / currentBundleAllowsFLEX 已经是终值。
extern BOOL initialized;
extern id manager;
extern SEL show;
extern BOOL currentBundleAllowsFLEX;

static const void *FLEXingStatusBarGestureKey = &FLEXingStatusBarGestureKey;

static BOOL FLEXingIsSpringBoardHostProcess(void) {
    return [NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.springboard"];
}

// 1.7.31：状态栏长按入口拆成两组，分别只在真正需要的进程里 %init ——
//   · Host 组只在 SpringBoard 进程、且用户在「应用加载」里勾选了 SpringBoard 时装；
//   · App 组只在 FLEX 面板真正载入（manager / show 已解析）的 App 进程里装。
// 之前两组对所有 iOS 13+ 的 UIKit 进程无条件 %init，SpringBoard 侧的私有 KVC 一旦
// 随系统版本失效就是 SpringBoard 崩溃 → respring 循环。
%group iOS13StatusBarHost
// Runs in SpringBoard; forwards status bar events to app
%hook SBMainDisplaySceneLayoutStatusBarView
- (void)_addStatusBarIfNeeded {
	%orig;

	// 该方法可能被多次调用，重复 addGestureRecognizer 会累积识别器：只装一次。
	if (objc_getAssociatedObject(self, FLEXingStatusBarGestureKey)) {
		return;
	}

	// 私有 ivar / 选择器随 iOS 版本消失时静默跳过，绝不让 SpringBoard 抛异常。
	if (class_getInstanceVariable(object_getClass(self), "_statusBar") == NULL) {
		return;
	}
	if (![self respondsToSelector:NSSelectorFromString(@"_statusBarTapped:type:")]) {
		return;
	}

	UIView *statusBar = nil;
	@try {
		id value = [self valueForKey:@"_statusBar"];
		if ([value isKindOfClass:[UIView class]]) {
			statusBar = value;
		}
	} @catch (__unused NSException *exception) {
		return;
	}
	if (!statusBar) {
		return;
	}

	[statusBar addGestureRecognizer:[[UILongPressGestureRecognizer alloc]
        initWithTarget:self action:@selector(flexGestureHandler:)
    ]];
	objc_setAssociatedObject(self, FLEXingStatusBarGestureKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

%new(v@:@)
- (void)flexGestureHandler:(UILongPressGestureRecognizer *)recognizer {
	if (recognizer.state == UIGestureRecognizerStateBegan) {
		[self _statusBarTapped:recognizer type:kFLEXLongPressGesture];
	}
}
%end // SBMainDisplaySceneLayoutStatusBarView
%end // iOS13StatusBarHost

// Runs in apps; receives status bar events
%group iOS13StatusBarApp
%hook UIStatusBarManager
- (void)handleTapAction:(UIStatusBarTapAction *)action {
	if (action.type == kFLEXLongPressGesture && manager && show) {
		[manager performSelector:show];
	} else {
		%orig(action);
	}
}
%end // UIStatusBarManager
%end // iOS13StatusBarApp

#if TARGET_OS_SIMULATOR
%hook SpringBoard
- (void)applicationDidFinishLaunching:(id)arg {
    %orig;
    if (manager && show) {
        [manager performSelector:show];
    }
}
%end
#endif

static BOOL gFLEXingStatusBarHostHookInstalled = NO;
static BOOL gFLEXingStatusBarAppHookInstalled = NO;

/// 状态栏长按入口的唯一安装入口（幂等；每组只能 %init 一次）。
/// · %ctor 在 Tweak.xm 的 %ctor 之后调用：SpringBoard 侧按 currentBundleAllowsFLEX 判，
///   App 侧按「FLEX 已载入」判；
/// · FLEXingLazyLoadController 在运行中延迟载入 FLEX 后再调一次：App 侧此时才满足条件。
// 1.7.33（CI 链接修复）：FLEXingLazyLoadController.m（C 链接）以裸 extern 引用，
// 本函数定义在 .xm（C++ 链接），必须 extern "C" 才能匹配，否则 C 侧报 Undefined symbol。
extern "C" void FLEXingInstallStatusBarEntryHooksOnce(void) {
    if (@available(iOS 13, *)) {
        if (FLEXingIsSpringBoardHostProcess()) {
            if (!gFLEXingStatusBarHostHookInstalled &&
                (currentBundleAllowsFLEX || initialized)) {
                gFLEXingStatusBarHostHookInstalled = YES;
                %init(iOS13StatusBarHost);
            }
        } else if (!gFLEXingStatusBarAppHookInstalled && initialized && manager && show) {
            gFLEXingStatusBarAppHookInstalled = YES;
            %init(iOS13StatusBarApp);
        }
    }
}

%ctor {
    FLEXingInstallStatusBarEntryHooksOnce();
#if TARGET_OS_SIMULATOR
    %init;
#endif
}
