@import UIKit;
#import "LCSharedUtils.h"
#import "UIKitPrivate.h"
#import "../LiveContainer/utils.h"
#import <LocalAuthentication/LocalAuthentication.h>
#import "Localization.h"

UIInterfaceOrientation LCOrientationLock = UIInterfaceOrientationUnknown;
NSMutableArray<NSString*>* LCSupportedUrlSchemes = nil;
BOOL launchURLProcessed = NO;

// Orientations the guest app declares in its own Info.plist. LiveContainer's process is launched
// with LiveContainer's Info.plist, so some apps end up with a scene that only allows the
// orientations of the host even though they declare landscape support themselves.
static UIInterfaceOrientationMask LCGuestDeclaredOrientations = 0;

// Diagnostic HUD (enabled only in the diagnostic build below). It must not intercept touches and
// only exists to let users screenshot the orientation/geometry state without a Mac.
static void LCOrientationDebugRefresh(void);
static void LCOrientationDebugSetup(void);
static void LCNormalizeKeyWindowGeometry(UIWindow *window);
static CFTimeInterval LCLastLandscapeRequestTime = 0;
static NSString *LCOrientationDebugLastRequest = nil;
static NSString *LCOrientationDebugLastTransition = nil;
static NSUInteger LCOrientationDebugTransitionCount = 0;

static UIInterfaceOrientationMask LCOrientationMaskFromNames(NSArray *orientations) {
    UIInterfaceOrientationMask mask = 0;
    for(NSString *name in orientations) {
        if([name isEqualToString:@"UIInterfaceOrientationPortrait"]) {
            mask |= UIInterfaceOrientationMaskPortrait;
        } else if([name isEqualToString:@"UIInterfaceOrientationPortraitUpsideDown"]) {
            mask |= UIInterfaceOrientationMaskPortraitUpsideDown;
        } else if([name isEqualToString:@"UIInterfaceOrientationLandscapeLeft"]) {
            mask |= UIInterfaceOrientationMaskLandscapeLeft;
        } else if([name isEqualToString:@"UIInterfaceOrientationLandscapeRight"]) {
            mask |= UIInterfaceOrientationMaskLandscapeRight;
        }
    }
    return mask;
}

static UIInterfaceOrientationMask LCCurrentGuestDeclaredOrientations(void) {
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    NSArray *orientations = info[@"UISupportedInterfaceOrientations"];
    if([UIDevice.currentDevice userInterfaceIdiom] == UIUserInterfaceIdiomPad &&
       info[@"UISupportedInterfaceOrientations~ipad"]) {
        orientations = info[@"UISupportedInterfaceOrientations~ipad"];
    }
    return LCOrientationMaskFromNames(orientations);
}

static UIInterfaceOrientationMask LCGuestDeclaredOrientationsMask(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        LCGuestDeclaredOrientations = LCCurrentGuestDeclaredOrientations();
        NSLog(@"[LiveContainer] guest declared orientations: %lu", (unsigned long)LCGuestDeclaredOrientations);
    });
    return LCGuestDeclaredOrientations;
}

static UIInterfaceOrientationMask LCMaskForInterfaceOrientation(UIInterfaceOrientation orientation) {
    switch(orientation) {
        case UIInterfaceOrientationPortrait:
            return UIInterfaceOrientationMaskPortrait;
        case UIInterfaceOrientationPortraitUpsideDown:
            return UIInterfaceOrientationMaskPortraitUpsideDown;
        case UIInterfaceOrientationLandscapeLeft:
            return UIInterfaceOrientationMaskLandscapeLeft;
        case UIInterfaceOrientationLandscapeRight:
            return UIInterfaceOrientationMaskLandscapeRight;
        default:
            return 0;
    }
}

static NSString *LCOrientationName(UIInterfaceOrientation orientation) {
    switch(orientation) {
        case UIInterfaceOrientationPortrait: return @"P";
        case UIInterfaceOrientationPortraitUpsideDown: return @"P↓";
        case UIInterfaceOrientationLandscapeLeft: return @"L←";
        case UIInterfaceOrientationLandscapeRight: return @"L→";
        default: return @"?";
    }
}

static NSString *LCOrientationMaskName(UIInterfaceOrientationMask mask) {
    NSMutableString *name = [NSMutableString string];
    if(mask & UIInterfaceOrientationMaskPortrait) [name appendString:@"P"];
    if(mask & UIInterfaceOrientationMaskPortraitUpsideDown) [name appendString:@"P↓"];
    if(mask & UIInterfaceOrientationMaskLandscapeLeft) [name appendString:@"L←"];
    if(mask & UIInterfaceOrientationMaskLandscapeRight) [name appendString:@"L→"];
    return name.length ? name : @"none";
}

static UIWindowScene* LCActiveWindowScene(void) {
    for(UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if(![scene isKindOfClass:UIWindowScene.class]) {
            continue;
        }
        if(scene.activationState == UISceneActivationStateForegroundActive) {
            return (UIWindowScene *)scene;
        }
    }
    for(UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if([scene isKindOfClass:UIWindowScene.class]) {
            return (UIWindowScene *)scene;
        }
    }
    return nil;
}

// Legacy apps rotate by assigning UIDevice.orientation or UIApplication.statusBarOrientation.
// Both are no-ops for scene based apps on modern iOS, so forward such requests to the scene.
static void LCRequestSceneOrientationMask(UIInterfaceOrientationMask mask, NSString *reason) {
    if(mask == 0) {
        return;
    }
    UIWindowScene *scene = LCActiveWindowScene();
    if(!scene) {
        return;
    }
    UIInterfaceOrientationMask currentMask = LCMaskForInterfaceOrientation(scene.interfaceOrientation);
    if(currentMask != 0 && (mask & currentMask) == currentMask) {
        return;
    }
    static UIInterfaceOrientationMask lastRequestedMask = 0;
    static CFTimeInterval lastRequestedTime = 0;
    CFTimeInterval now = CFAbsoluteTimeGetCurrent();
    if(lastRequestedMask == mask && now - lastRequestedTime < 0.3) {
        return;
    }
    lastRequestedMask = mask;
    lastRequestedTime = now;
    if(mask & UIInterfaceOrientationMaskLandscape) {
        LCLastLandscapeRequestTime = now;
    }
    NSLog(@"[LiveContainer] %@ requested orientation mask %lu, current scene %ld, scene bounds %@",
          reason, (unsigned long)mask, (long)scene.interfaceOrientation,
          NSStringFromCGRect(scene.coordinateSpace.bounds));
    LCOrientationDebugLastRequest = [NSString stringWithFormat:@"%@ %@ from %@",
                                     reason, LCOrientationMaskName(mask),
                                     LCOrientationName(scene.interfaceOrientation)];
    LCOrientationDebugRefresh();
    if(@available(iOS 16.0, *)) {
        UIWindowSceneGeometryPreferencesIOS *preferences =
            [[UIWindowSceneGeometryPreferencesIOS alloc] initWithInterfaceOrientations:mask];
        [scene requestGeometryUpdateWithPreferences:preferences errorHandler:^(NSError * _Nonnull error) {
            NSLog(@"[LiveContainer] orientation request for %@ failed: %@", reason, error);
            LCOrientationDebugLastRequest = [NSString stringWithFormat:@"%@ %@ FAILED %@",
                                             reason, LCOrientationMaskName(mask),
                                             error.localizedDescription ?: @"unknown"];
            LCOrientationDebugRefresh();
        }];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            UIWindowScene *currentScene = LCActiveWindowScene();
            for(UIWindow *window in currentScene.windows) {
                if(window.isKeyWindow) {
                    LCNormalizeKeyWindowGeometry(window);
                    break;
                }
            }
        });
    }
}

static void LCRequestSceneOrientation(UIInterfaceOrientation orientation, NSString *reason) {
    LCRequestSceneOrientationMask(LCMaskForInterfaceOrientation(orientation), reason);
}

static UIViewController *LCDeepestChildViewController(UIViewController *controller) {
    UIViewController *current = controller;
    for(NSUInteger i = 0; i < 8; i++) {
        UIViewController *next = nil;
        if([current isKindOfClass:UINavigationController.class]) {
            next = ((UINavigationController *)current).topViewController;
        } else if([current isKindOfClass:UITabBarController.class]) {
            next = ((UITabBarController *)current).selectedViewController;
        } else if(current.childViewControllers.count > 0) {
            // Prefer the child whose view is currently on screen; a page controller keeps the
            // neighbouring pages as children too.
            for(UIViewController *child in current.childViewControllers) {
                if(child.isViewLoaded && fabs(child.view.frame.origin.x) <= 1 &&
                   child.view.frame.size.width > 0) {
                    next = child;
                    break;
                }
            }
            if(!next) {
                next = current.childViewControllers.lastObject;
            }
        }
        if(!next || next == current) {
            break;
        }
        current = next;
    }
    return current;
}

// Some apps keep their reader/page controller at the portrait width inside an already landscape
// window. Expand the deepest visible child controller to its full-screen container, but only
// shortly after a landscape request and only when the view spans the full height, sits at the
// visible page's origin, and is still narrower than the container.
static void LCFitLandscapeChildController(UIViewController *root, UIWindow *window) {
    if(!root || !window || LCLastLandscapeRequestTime == 0 ||
       CFAbsoluteTimeGetCurrent() - LCLastLandscapeRequestTime > 3.0) {
        return;
    }
    UIWindowScene *scene = window.windowScene ?: LCActiveWindowScene();
    if(!scene) {
        return;
    }
    CGSize sceneSize = scene.coordinateSpace.bounds.size;
    if(sceneSize.width <= sceneSize.height) {
        return;
    }
    UIViewController *top = LCDeepestChildViewController(root);
    if(top == root || !top.isViewLoaded) {
        return;
    }
    UIView *view = top.view;
    CGRect frame = view.frame;
    if(frame.size.height < sceneSize.height - 2 || frame.size.width >= sceneSize.width - 2) {
        return;
    }
    if(frame.size.width < sceneSize.width * 0.3 || fabs(frame.origin.x) > 1) {
        return;
    }
    UIView *parent = view.superview;
    CGRect target = parent ? parent.bounds : window.bounds;
    if(target.size.width < sceneSize.width - 2) {
        return;
    }
    NSLog(@"[LiveContainer] fit landscape child %@ %@ -> %@",
          NSStringFromClass(top.class), NSStringFromCGRect(frame), NSStringFromCGRect(target));
    view.frame = target;
    [view setNeedsLayout];
    [view layoutIfNeeded];
}

// The fullscreen player is not always a child controller: Hongguo adds a full screen dimming
// overlay and puts the portrait sized video container inside it as a plain view. Walk the view
// tree topmost-first and expand the first visible, full height but narrow page to its parent.
static UIView *LCFindTopmostPortraitPage(UIView *view, CGSize sceneSize, NSInteger depth) {
    if(!view || depth > 12) {
        return nil;
    }
    for(UIView *sub in [view.subviews reverseObjectEnumerator]) {
        CGRect frame = sub.frame;
        BOOL fullHeight = fabs(frame.size.height - sceneSize.height) <= 2;
        BOOL narrow = frame.size.width > sceneSize.width * 0.25 &&
                      frame.size.width < sceneSize.width * 0.85;
        BOOL visible = fabs(frame.origin.x) <= 1 && frame.origin.y >= -1;
        BOOL parentFull = view.bounds.size.width >= sceneSize.width - 2;
        if(fullHeight && narrow && visible && parentFull && ![sub isKindOfClass:UIScrollView.class]) {
            return sub;
        }
        UIView *found = LCFindTopmostPortraitPage(sub, sceneSize, depth + 1);
        if(found) {
            return found;
        }
    }
    return nil;
}

static void LCFitLandscapeTopmostPage(UIViewController *root, UIWindow *window) {
    if(!root.isViewLoaded || !window || LCLastLandscapeRequestTime == 0 ||
       CFAbsoluteTimeGetCurrent() - LCLastLandscapeRequestTime > 3.0) {
        return;
    }
    UIWindowScene *scene = window.windowScene ?: LCActiveWindowScene();
    if(!scene) {
        return;
    }
    CGSize sceneSize = scene.coordinateSpace.bounds.size;
    if(sceneSize.width <= sceneSize.height) {
        return;
    }
    UIView *page = LCFindTopmostPortraitPage(root.view, sceneSize, 0);
    UIView *parent = page.superview;
    if(!page || !parent || parent.bounds.size.width < sceneSize.width - 2) {
        return;
    }
    NSLog(@"[LiveContainer] fit landscape page %@ %@ -> %@",
          NSStringFromClass(page.class), NSStringFromCGRect(page.frame),
          NSStringFromCGRect(parent.bounds));
    page.frame = parent.bounds;
    [page setNeedsLayout];
    [page layoutIfNeeded];
    for(UIView *child in page.subviews) {
        if(fabs(child.frame.size.height - page.bounds.size.height) <= 2 &&
           child.frame.size.width < page.bounds.size.width - 2 &&
           ![child isKindOfClass:UIScrollView.class]) {
            child.frame = page.bounds;
            [child setNeedsLayout];
            [child layoutIfNeeded];
        }
    }
}

// If the app presents a controller whose supported orientations are unambiguously landscape (or
// portrait) but does not ask UIKit to re-evaluate them, the scene stays in the old orientation.
// This is the path Hongguo takes when "follow device rotation" is disabled: it presents the
// landscape player but never requests a scene rotation.
// Keep the key window and its root view aligned with the scene after a rotation. This never
// requests an orientation, so it cannot fight the app's own rotation; it only repairs geometry
// for windows created by old style apps and attached to the scene by LiveContainer.
static void LCNormalizeKeyWindowGeometry(UIWindow *window) {
    if(!window) {
        return;
    }
    UIWindowScene *scene = window.windowScene ?: LCActiveWindowScene();
    if(!scene) {
        return;
    }
    CGRect target = scene.coordinateSpace.bounds;
    if(CGRectIsEmpty(target)) {
        return;
    }
    if(!CGRectEqualToRect(window.frame, target)) {
        NSLog(@"[LiveContainer] normalize window %@ from %@ to %@ (scene %@)",
              NSStringFromClass(window.class), NSStringFromCGRect(window.frame),
              NSStringFromCGRect(target), LCOrientationName(scene.interfaceOrientation));
        window.frame = target;
    }
    UIViewController *root = window.rootViewController;
    if(root.isViewLoaded && !CGRectEqualToRect(root.view.frame, window.bounds)) {
        root.view.frame = window.bounds;
        [root.view setNeedsLayout];
        [root.view layoutIfNeeded];
    }
    if(root) {
        LCFitLandscapeChildController(root, window);
        LCFitLandscapeTopmostPage(root, window);
    }
}

static void LCUpdateSceneOrientationForController(UIViewController *controller) {
    if(!controller) {
        return;
    }
    UIViewController *top = controller;
    NSUInteger depth = 0;
    while(top.presentedViewController && depth++ < 8) {
        top = top.presentedViewController;
    }
    UIInterfaceOrientationMask mask = [top supportedInterfaceOrientations];
    BOOL hasPortrait = (mask & UIInterfaceOrientationMaskPortrait) != 0;
    BOOL hasLandscape = (mask & UIInterfaceOrientationMaskLandscape) != 0;
    if(hasPortrait == hasLandscape) {
        return;
    }
    UIWindowScene *scene = LCActiveWindowScene();
    if(!scene) {
        return;
    }
    if(hasLandscape) {
        if((LCMaskForInterfaceOrientation(scene.interfaceOrientation) & UIInterfaceOrientationMaskLandscape) == 0) {
            LCRequestSceneOrientationMask(UIInterfaceOrientationMaskLandscapeRight, @"landscape-only presentation");
        }
    } else {
        if(scene.interfaceOrientation != UIInterfaceOrientationPortrait) {
            LCRequestSceneOrientationMask(UIInterfaceOrientationMaskPortrait, @"portrait-only presentation");
        }
    }
}

#pragma mark - Orientation diagnostic HUD

#ifndef LC_ORIENTATION_DEBUG_HUD
#define LC_ORIENTATION_DEBUG_HUD 1
#endif

// Kept disabled in release builds; flip to YES when an on-device HUD is needed again.
static const BOOL LCEnableOrientationDebugHUD = YES;

static UIWindow *LCOrientationDebugWindow = nil;
static UIView *LCOrientationDebugContainer = nil;
static UILabel *LCOrientationDebugLabel = nil;
static NSTimer *LCOrientationDebugTimer = nil;

static void LCAppendInterestingViews(UIView *view, NSUInteger depth, NSMutableString *out,
                                     NSUInteger *count, CGSize rootSize) {
    if(!view || depth > 12 || *count >= 5) {
        return;
    }
    CGRect frame = view.frame;
    CGSize size = frame.size;
    if(!CGRectIsEmpty(frame)) {
        // Skip the full-screen wrapper chain (window, transition, layout, wrapper views) so the
        // small player/container that actually causes the letterboxing is not pushed out of the
        // limited HUD space.
        BOOL fullScreen = fabs(size.width - rootSize.width) < 1.5 &&
                          fabs(size.height - rootSize.height) < 1.5;
        BOOL transformed = !CGAffineTransformIsIdentity(view.transform);
        BOOL candidate = transformed ||
                         (!fullScreen && size.width >= 120 && size.height >= 120 &&
                          size.width * size.height >= rootSize.width * rootSize.height * 0.05);
        if(candidate) {
            CGAffineTransform t = view.transform;
            UIView *superview = view.superview;
            [out appendFormat:@"\n %@ %.0fx%.0f f%.0f,%.0f p=%@ t%.1f/%.1f/%.1f/%.1f",
             NSStringFromClass(view.class), size.width, size.height,
             frame.origin.x, frame.origin.y,
             superview ? NSStringFromClass(superview.class) : @"-",
             t.a, t.b, t.c, t.d];
            (*count)++;
        }
    }
    for(UIView *subview in view.subviews) {
        LCAppendInterestingViews(subview, depth + 1, out, count, rootSize);
        if(*count >= 5) {
            break;
        }
    }
}

static BOOL LCLayerLooksLikeVideo(CALayer *layer) {
    NSString *className = NSStringFromClass(layer.class);
    for(NSString *key in @[@"Player", @"Video", @"Render", @"Metal", @"GL", @"Surface", @"Display"]) {
        if([className containsString:key]) {
            return YES;
        }
    }
    return NO;
}

static CALayer *LCFindVideoLayer(CALayer *layer, NSInteger depth) {
    if(!layer || depth > 10) {
        return nil;
    }
    for(CALayer *sub in [layer.sublayers reverseObjectEnumerator]) {
        CALayer *found = LCFindVideoLayer(sub, depth + 1);
        if(found) {
            return found;
        }
    }
    if(LCLayerLooksLikeVideo(layer)) {
        return layer;
    }
    return nil;
}

// Walk views children-first so the returned host is the deepest view whose own layer tree
// contains the player/render layer (AVPlayerLayer, AVSampleBufferDisplayLayer, CAMetalLayer,
// CAEAGLLayer, ...).
static UIView *LCFindVideoHostView(UIView *view, CALayer **outLayer, NSInteger depth) {
    if(!view || depth > 14) {
        return nil;
    }
    for(UIView *sub in [view.subviews reverseObjectEnumerator]) {
        UIView *host = LCFindVideoHostView(sub, outLayer, depth + 1);
        if(host) {
            return host;
        }
    }
    CALayer *layer = LCFindVideoLayer(view.layer, 0);
    if(layer) {
        *outLayer = layer;
        return view;
    }
    return nil;
}

static void LCOrientationDebugRefresh(void) {
    UILabel *label = LCOrientationDebugLabel;
    if(!label) {
        return;
    }
    UIWindowScene *scene = LCActiveWindowScene();
    if(!scene) {
        return;
    }
    if(LCOrientationDebugWindow.windowScene != scene) {
        // A fullscreen app can move to another scene; follow it so the HUD stays visible.
        LCOrientationDebugWindow.hidden = YES;
        [LCOrientationDebugTimer invalidate];
        LCOrientationDebugTimer = nil;
        LCOrientationDebugWindow = nil;
        LCOrientationDebugContainer = nil;
        LCOrientationDebugLabel = nil;
        LCOrientationDebugSetup();
        return;
    }
    UIWindow *keyWindow = nil;
    for(UIWindow *window in scene.windows) {
        if(window.isKeyWindow) {
            keyWindow = window;
            break;
        }
    }
    if(!keyWindow) {
        keyWindow = scene.windows.firstObject;
    }
    UIViewController *root = keyWindow.rootViewController;
    UIViewController *top = root;
    NSUInteger depth = 0;
    while(top.presentedViewController && depth++ < 8) {
        top = top.presentedViewController;
    }
    NSMutableString *chain = [NSMutableString string];
    UIViewController *current = root;
    NSUInteger chainDepth = 0;
    while(current && chainDepth++ < 8) {
        if(chain.length) {
            [chain appendString:@" > "];
        }
        [chain appendString:NSStringFromClass(current.class)];
        if(current == top) {
            break;
        }
        current = current.presentedViewController;
    }
    UIView *rootView = root.viewIfLoaded;
    UIScreen *screen = scene.screen ?: UIScreen.mainScreen;
    NSUInteger sceneCount = 0;
    for(UIScene *connected in UIApplication.sharedApplication.connectedScenes) {
        if([connected isKindOfClass:UIWindowScene.class]) {
            sceneCount++;
        }
    }
    NSMutableString *text = [NSMutableString string];
    [text appendFormat:@"ORIENT DEBUG — screenshot this\n"];
    [text appendFormat:@"iOS %@  %@  scenes %lu\n", UIDevice.currentDevice.systemVersion,
     UIDevice.currentDevice.model, (unsigned long)sceneCount];
    [text appendFormat:@"bundle %@\n", NSBundle.mainBundle.bundleIdentifier ?: @"?"];
    [text appendFormat:@"declared %@\n", LCOrientationMaskName(LCGuestDeclaredOrientationsMask())];
    [text appendFormat:@"lock %@\n", NSUserDefaults.guestAppInfo[@"LCOrientationLock"] ?: @"0"];
    [text appendFormat:@"scene %@  coords %.0fx%.0f\n", LCOrientationName(scene.interfaceOrientation),
     scene.coordinateSpace.bounds.size.width, scene.coordinateSpace.bounds.size.height];
    [text appendFormat:@"screen %.0fx%.0f  native %.0fx%.0f s%.0f\n",
     screen.bounds.size.width, screen.bounds.size.height,
     screen.nativeBounds.size.width / screen.scale, screen.nativeBounds.size.height / screen.scale,
     screen.scale];
    [text appendFormat:@"root %@ mask %@\n", root ? NSStringFromClass(root.class) : @"nil",
     root ? LCOrientationMaskName([root supportedInterfaceOrientations]) : @"-"];
    [text appendFormat:@"top %@ mask %@\n", top ? NSStringFromClass(top.class) : @"nil",
     top ? LCOrientationMaskName([top supportedInterfaceOrientations]) : @"-"];
    if(top.isViewLoaded) {
        UIView *topView = top.view;
        CGAffineTransform tt = topView.transform;
        [text appendFormat:@"topv %.0fx%.0f f%.0f,%.0f b%.0fx%.0f t%.2f/%.2f/%.2f/%.2f\n",
         topView.frame.size.width, topView.frame.size.height,
         topView.frame.origin.x, topView.frame.origin.y,
         topView.bounds.size.width, topView.bounds.size.height,
         tt.a, tt.b, tt.c, tt.d];
    }
    if(keyWindow) {
        CGAffineTransform wt = keyWindow.transform;
        [text appendFormat:@"win %@ %.0f,%.0f %.0fx%.0f wt%.1f\n", NSStringFromClass(keyWindow.class),
         keyWindow.frame.origin.x, keyWindow.frame.origin.y,
         keyWindow.frame.size.width, keyWindow.frame.size.height, wt.a];
    } else {
        [text appendString:@"win nil\n"];
    }
    if(rootView) {
        UIEdgeInsets safe = rootView.safeAreaInsets;
        CGAffineTransform t = rootView.transform;
        [text appendFormat:@"view %.0fx%.0f f%.0f,%.0f safe %.0f/%.0f/%.0f/%.0f\n",
         rootView.bounds.size.width, rootView.bounds.size.height,
         rootView.frame.origin.x, rootView.frame.origin.y,
         safe.top, safe.left, safe.bottom, safe.right];
        [text appendFormat:@"xform %.2f %.2f %.2f %.2f\n", t.a, t.b, t.c, t.d];
    } else {
        [text appendString:@"view nil\n"];
    }
    NSUInteger windowIndex = 0;
    for(UIWindow *window in scene.windows) {
        if(windowIndex >= 4) {
            break;
        }
        [text appendFormat:@"w%lu %@ %.0fx%.0f lvl%.0f%@\n", (unsigned long)windowIndex++,
         NSStringFromClass(window.class), window.frame.size.width, window.frame.size.height,
         window.windowLevel, window.isKeyWindow ? @" key" : @""];
    }
    [text appendFormat:@"chain %@\n", chain.length ? chain : @"-"];
    if(rootView) {
        NSMutableString *tree = [NSMutableString string];
        NSUInteger interested = 0;
        LCAppendInterestingViews(rootView, 0, tree, &interested, rootView.bounds.size);
        if(interested) {
            [text appendFormat:@"tree%@\n", tree];
        }
    }
    if(rootView) {
        CALayer *videoLayer = nil;
        UIView *hostView = LCFindVideoHostView(rootView, &videoLayer, 0);
        if(hostView && videoLayer) {
            NSString *gravity = @"-";
            if([videoLayer respondsToSelector:NSSelectorFromString(@"videoGravity")]) {
                gravity = [videoLayer valueForKey:@"videoGravity"] ?: @"-";
            }
            [text appendFormat:@"video %@ grav=%@ b%.0fx%.0f\n", NSStringFromClass(videoLayer.class),
             gravity, videoLayer.bounds.size.width, videoLayer.bounds.size.height];
            UIView *current = hostView;
            NSInteger levels = 0;
            while(current && levels < 6) {
                [text appendFormat:@" %@ %.0fx%.0f @%.0f,%.0f cm%ld ar%lu%@\n",
                 NSStringFromClass(current.class), current.frame.size.width, current.frame.size.height,
                 current.frame.origin.x, current.frame.origin.y, (long)current.contentMode,
                 (unsigned long)current.autoresizingMask,
                 [current isKindOfClass:UICollectionViewCell.class] ? @" CELL" : @""];
                current = current.superview;
                levels++;
            }
        } else {
            [text appendString:@"video none\n"];
        }
    }
    [text appendFormat:@"trans %lu last %@\n", (unsigned long)LCOrientationDebugTransitionCount,
     LCOrientationDebugLastTransition ?: @"-"];
    [text appendFormat:@"lastReq %@", LCOrientationDebugLastRequest ?: @"-"];

    label.text = text;
    NSString *logPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"lc_orientation_debug.log"];
    [text writeToFile:logPath atomically:YES encoding:NSUTF8StringEncoding error:nil];

    CGFloat sceneWidth = scene.coordinateSpace.bounds.size.width;
    CGFloat sceneHeight = scene.coordinateSpace.bounds.size.height;
    CGFloat width = MIN(sceneWidth - 16, 430);
    label.preferredMaxLayoutWidth = width - 12;
    CGSize labelSize = [label sizeThatFits:CGSizeMake(width - 12, CGFLOAT_MAX)];
    CGFloat height = MIN(labelSize.height + 12, sceneHeight * 0.85);
    LCOrientationDebugContainer.frame = CGRectMake(8, sceneHeight - height - 8, width, height);
    label.frame = CGRectMake(6, 6, width - 12, height - 12);
}

static void LCOrientationDebugSetup(void) {
    if(!LCEnableOrientationDebugHUD) {
        return;
    }
    if(LCOrientationDebugWindow) {
        LCOrientationDebugRefresh();
        return;
    }
    UIWindowScene *scene = LCActiveWindowScene();
    if(!scene) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            LCOrientationDebugSetup();
        });
        return;
    }
    UIWindow *window = [[UIWindow alloc] initWithWindowScene:scene];
    window.windowLevel = UIWindowLevelAlert + 100;
    window.backgroundColor = UIColor.clearColor;
    window.userInteractionEnabled = NO;
    UIViewController *root = [UIViewController new];
    root.view.backgroundColor = UIColor.clearColor;
    root.view.userInteractionEnabled = NO;
    window.rootViewController = root;

    UIView *container = [[UIView alloc] initWithFrame:CGRectZero];
    container.backgroundColor = [UIColor colorWithWhite:0 alpha:0.66];
    container.layer.cornerRadius = 6;
    container.clipsToBounds = YES;
    container.userInteractionEnabled = NO;

    UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
    label.numberOfLines = 0;
    label.font = [UIFont monospacedSystemFontOfSize:9 weight:UIFontWeightRegular];
    label.textColor = UIColor.whiteColor;
    label.userInteractionEnabled = NO;
    [container addSubview:label];
    [root.view addSubview:container];
    window.hidden = NO;

    LCOrientationDebugWindow = window;
    LCOrientationDebugContainer = container;
    LCOrientationDebugLabel = label;
    LCOrientationDebugRefresh();
    LCOrientationDebugTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *timer) {
        LCOrientationDebugRefresh();
    }];
}

__attribute__((constructor))
static void UIKitGuestHooksInit() {
    if(!NSUserDefaults.lcGuestAppId) return;
    swizzle(UIApplication.class, @selector(_applicationOpenURLAction:payload:origin:), @selector(hook__applicationOpenURLAction:payload:origin:));
    swizzle(UIApplication.class, @selector(_connectUISceneFromFBSScene:transitionContext:), @selector(hook__connectUISceneFromFBSScene:transitionContext:));
    swizzle(UIApplication.class, @selector(openURL:options:completionHandler:), @selector(hook_openURL:options:completionHandler:));
    swizzle(UIApplication.class, @selector(canOpenURL:), @selector(hook_canOpenURL:));
    swizzle(UIApplication.class, @selector(setDelegate:), @selector(hook_setDelegate:));
    swizzle(UIScene.class, @selector(scene:didReceiveActions:fromTransitionContext:), @selector(hook_scene:didReceiveActions:fromTransitionContext:));
    swizzle(UIScene.class, @selector(openURL:options:completionHandler:), @selector(hook_openURL:options:completionHandler:));
    NSInteger LCOrientationLockDirection = [NSUserDefaults.guestAppInfo[@"LCOrientationLock"] integerValue];
    if(LCOrientationLockDirection != 0 && [UIDevice.currentDevice userInterfaceIdiom] == UIUserInterfaceIdiomPhone) {
        switch (LCOrientationLockDirection) {
            case 1:
                LCOrientationLock = UIInterfaceOrientationLandscapeRight;
                break;
            case 2:
                LCOrientationLock = UIInterfaceOrientationPortrait;
                break;
            default:
                break;
        }
        if(!NSUserDefaults.isLiveProcess && LCOrientationLock != UIInterfaceOrientationUnknown) {
//            swizzle(UIApplication.class, @selector(_handleDelegateCallbacksWithOptions:isSuspended:restoreState:), @selector(hook__handleDelegateCallbacksWithOptions:isSuspended:restoreState:));
            swizzle(FBSSceneParameters.class, @selector(initWithXPCDictionary:), @selector(hook_initWithXPCDictionary:));
            swizzle(UIViewController.class, @selector(__supportedInterfaceOrientations), @selector(hook___supportedInterfaceOrientations));
            swizzle(UIViewController.class, @selector(shouldAutorotateToInterfaceOrientation:), @selector(hook_shouldAutorotateToInterfaceOrientation:));
            swizzle(UIWindow.class, @selector(setAutorotates:forceUpdateInterfaceOrientation:), @selector(hook_setAutorotates:forceUpdateInterfaceOrientation:));
        }

    }

    // In single app (non-LiveProcess) mode the guest runs in a process launched with LiveContainer's
    // Info.plist. The scene therefore only knows about LiveContainer's declared orientations, and
    // legacy rotation requests (statusBarOrientation / UIDevice.orientation) are no-ops for scene
    // based apps. Restore the guest's own declarations and forward those requests to the scene.
    if(!NSUserDefaults.isLiveProcess && [UIDevice.currentDevice userInterfaceIdiom] == UIUserInterfaceIdiomPhone) {
        if(LCOrientationLockDirection == 0 &&
           class_getInstanceMethod(UIViewController.class, @selector(__supportedInterfaceOrientations))) {
            swizzle(UIViewController.class, @selector(__supportedInterfaceOrientations), @selector(hook___supportedInterfaceOrientationsLog));
        } else if(LCOrientationLock != UIInterfaceOrientationUnknown) {
            // Setting interfaceOrientation in FBSSceneParameters no longer visibly rotates the
            // scene on modern iOS, so actively request it once the scene is connected.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                LCRequestSceneOrientation(LCOrientationLock, @"orientation lock");
            });
        }
        if(@available(iOS 16.0, *)) {
            if(class_getInstanceMethod(UIWindowScene.class, @selector(requestGeometryUpdateWithPreferences:errorHandler:))) {
                swizzle(UIWindowScene.class, @selector(requestGeometryUpdateWithPreferences:errorHandler:), @selector(hook_requestGeometryUpdateWithPreferences:errorHandler:));
            }
            if(class_getInstanceMethod(UIViewController.class, @selector(setNeedsUpdateOfSupportedInterfaceOrientations))) {
                swizzle(UIViewController.class, @selector(setNeedsUpdateOfSupportedInterfaceOrientations), @selector(hook_setNeedsUpdateOfSupportedInterfaceOrientations));
            }
        }
        swizzle(UIViewController.class, @selector(viewWillAppear:), @selector(hook_viewWillAppear:));
        if(class_getInstanceMethod(UIViewController.class, @selector(presentViewController:animated:completion:))) {
            swizzle(UIViewController.class, @selector(presentViewController:animated:completion:), @selector(hook_presentViewController:animated:completion:));
        }
        if(class_getInstanceMethod(UIViewController.class, @selector(dismissViewControllerAnimated:completion:))) {
            swizzle(UIViewController.class, @selector(dismissViewControllerAnimated:completion:), @selector(hook_dismissViewControllerAnimated:completion:));
        }
        if(class_getInstanceMethod(UIApplication.class, NSSelectorFromString(@"setStatusBarOrientation:animated:"))) {
            swizzle(UIApplication.class, NSSelectorFromString(@"setStatusBarOrientation:animated:"), @selector(hook_setStatusBarOrientation:animated:));
        }
        if(class_getInstanceMethod(UIDevice.class, NSSelectorFromString(@"setOrientation:"))) {
            swizzle(UIDevice.class, NSSelectorFromString(@"setOrientation:"), @selector(hook_setOrientation:));
        }
        // UIDevice inherits setValue:forKey: from NSObject, so add a UIDevice-owned copy before
        // exchanging it to avoid swizzling KVC for every class in the process.
        Method originalSetValue = class_getInstanceMethod(UIDevice.class, @selector(setValue:forKey:));
        if(originalSetValue) {
            class_addMethod(UIDevice.class, @selector(setValue:forKey:),
                            method_getImplementation(originalSetValue),
                            method_getTypeEncoding(originalSetValue));
            swizzle(UIDevice.class, @selector(setValue:forKey:), @selector(hook_setValue:forKey:));
        }
        swizzle(UIViewController.class, @selector(viewWillTransitionToSize:withTransitionCoordinator:), @selector(hook_viewWillTransitionToSize:withTransitionCoordinator:));
#if LC_ORIENTATION_DEBUG_HUD
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            LCOrientationDebugSetup();
        });
#endif
    }
}

NSString* findDefaultContainerWithBundleId(NSString* bundleId) {
    // find app's default container
    NSString *appGroupPath = [NSUserDefaults lcAppGroupPath];
    NSString* appGroupFolder = [appGroupPath stringByAppendingPathComponent:@"LiveContainer"];
    
    NSString* bundleInfoPath = [NSString stringWithFormat:@"%@/Applications/%@/LCAppInfo.plist", appGroupFolder, bundleId];
    NSDictionary* infoDict = [NSDictionary dictionaryWithContentsOfFile:bundleInfoPath];
    if(!infoDict) {
        NSString* lcDocFolder = [[NSString stringWithUTF8String:getenv("LC_HOME_PATH")] stringByAppendingPathComponent:@"Documents"];
        
        bundleInfoPath = [NSString stringWithFormat:@"%@/Applications/%@/LCAppInfo.plist", lcDocFolder, bundleId];
        infoDict = [NSDictionary dictionaryWithContentsOfFile:bundleInfoPath];
    }
    
    return infoDict[@"LCDataUUID"];
}

void forEachInstalledNotCurrentLC(BOOL isFree, void (^block)(NSString* scheme, BOOL* isBreak)) {
    for(NSString* scheme in [NSClassFromString(@"LCSharedUtils") lcUrlSchemes]) {
        if([scheme isEqualToString:NSUserDefaults.lcAppUrlScheme]) {
            continue;
        }
        BOOL isInstalled = [UIApplication.sharedApplication canOpenURL:[NSURL URLWithString: [NSString stringWithFormat: @"%@://", scheme]]];
        if(!isInstalled) {
            continue;
        }
        BOOL isBreak = false;
        if(isFree && [NSClassFromString(@"LCSharedUtils") isLCSchemeInUse:scheme]) {
            continue;
        }
        block(scheme, &isBreak);
        if(isBreak) {
            return;
        }
    }
}

void LCShowSwitchAppConfirmation(NSURL *url, NSString* bundleId, bool isSharedApp) {
    NSURLComponents* newUrlComp = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    
    // check if there's any free LiveContainer to run the app
    if(isSharedApp) {
        __block BOOL anotherLCLaunched = false;
        forEachInstalledNotCurrentLC(YES, ^(NSString * scheme, BOOL* isBreak) {
            newUrlComp.scheme = scheme;
            [UIApplication.sharedApplication openURL:newUrlComp.URL options:@{} completionHandler:nil];
            *isBreak = YES;
            anotherLCLaunched = YES;
            return;
        });
        if(anotherLCLaunched) {
            return;
        }
    }
    
    // if LCSwitchAppWithoutAsking is enabled we directly open the app in current lc
    if ([NSUserDefaults.lcUserDefaults boolForKey:@"LCSwitchAppWithoutAsking"]) {
        [NSClassFromString(@"LCSharedUtils") launchToGuestAppWithURL:url];
        return;
    }

    NSString *message = [@"lc.guestTweak.appSwitchTip %@" localizeWithFormat:bundleId];
    UIWindow *window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"LiveContainer" message:message preferredStyle:UIAlertControllerStyleAlert];
    UIAlertAction* okAction = [UIAlertAction actionWithTitle:@"lc.common.ok".loc style:UIAlertActionStyleDefault handler:^(UIAlertAction * action) {
        [NSUserDefaults.lcUserDefaults setBool:NO forKey:@"LCOpenSideStore"];
        [NSClassFromString(@"LCSharedUtils") launchToGuestAppWithURL:url];
        window.windowScene = nil;
    }];
    [alert addAction:okAction];
    
    if(isSharedApp) {
        forEachInstalledNotCurrentLC(NO, ^(NSString * scheme, BOOL* isBreak) {
            UIAlertAction* openlcAction = [UIAlertAction actionWithTitle:[@"lc.guestTweak.openInLc %@" localizeWithFormat:scheme] style:UIAlertActionStyleDefault handler:^(UIAlertAction * action) {
                newUrlComp.scheme = scheme;
                [UIApplication.sharedApplication openURL:newUrlComp.URL options:@{} completionHandler:nil];
                window.windowScene = nil;
            }];
            [alert addAction:openlcAction];
        });
    }
    
    UIAlertAction* cancelAction = [UIAlertAction actionWithTitle:@"lc.common.cancel".loc style:UIAlertActionStyleCancel handler:^(UIAlertAction * action) {
        window.windowScene = nil;
    }];
    [alert addAction:cancelAction];
    window.rootViewController = [UIViewController new];
    window.windowLevel = UIApplication.sharedApplication.windows.lastObject.windowLevel + 1;
    window.windowScene = (id)UIApplication.sharedApplication.connectedScenes.anyObject;
    [window makeKeyAndVisible];
    [window.rootViewController presentViewController:alert animated:YES completion:nil];
    objc_setAssociatedObject(alert, @"window", window, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

void LCShowAlert(NSString* message) {
    UIWindow *window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"LiveContainer" message:message preferredStyle:UIAlertControllerStyleAlert];
    UIAlertAction* okAction = [UIAlertAction actionWithTitle:@"lc.common.ok".loc style:UIAlertActionStyleDefault handler:^(UIAlertAction * action) {
        window.windowScene = nil;
    }];
    [alert addAction:okAction];
    window.rootViewController = [UIViewController new];
    window.windowLevel = UIApplication.sharedApplication.windows.lastObject.windowLevel + 1;
    window.windowScene = (id)UIApplication.sharedApplication.connectedScenes.anyObject;
    [window makeKeyAndVisible];
    [window.rootViewController presentViewController:alert animated:YES completion:nil];
    objc_setAssociatedObject(alert, @"window", window, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

void LCShowAppNotFoundAlert(NSString* bundleId) {
    LCShowAlert([@"lc.guestTweak.error.bundleNotFound %@" localizeWithFormat: bundleId]);
}

void openUniversalLink(NSString* decodedUrl) {
    NSURL* urlToOpen = [NSURL URLWithString: decodedUrl];
    if(![urlToOpen.scheme isEqualToString:@"https"] && ![urlToOpen.scheme isEqualToString:@"http"]) {
        NSData *data = [decodedUrl dataUsingEncoding:NSUTF8StringEncoding];
        NSString *encodedUrl = [data base64EncodedStringWithOptions:0];
        
        NSString* finalUrl = [NSString stringWithFormat:@"%@://open-url?url=%@", NSUserDefaults.lcAppUrlScheme, encodedUrl];
        NSURL* url = [NSURL URLWithString: finalUrl];
        
        [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
        return;
    }
    
    UIActivityContinuationManager* uacm = [[UIApplication sharedApplication] _getActivityContinuationManager];
    NSUserActivity* activity = [[NSUserActivity alloc] initWithActivityType:NSUserActivityTypeBrowsingWeb];
    activity.webpageURL = urlToOpen;
    NSDictionary* dict = @{
        @"UIApplicationLaunchOptionsUserActivityKey": activity,
        @"UICanvasConnectionOptionsUserActivityKey": activity,
        @"UIApplicationLaunchOptionsUserActivityIdentifierKey": NSUUID.UUID.UUIDString,
        @"UINSUserActivitySourceApplicationKey": @"com.apple.mobilesafari",
        @"UIApplicationLaunchOptionsUserActivityTypeKey": NSUserActivityTypeBrowsingWeb,
        @"_UISceneConnectionOptionsUserActivityTypeKey": NSUserActivityTypeBrowsingWeb,
        @"_UISceneConnectionOptionsUserActivityKey": activity,
        @"UICanvasConnectionOptionsUserActivityTypeKey": NSUserActivityTypeBrowsingWeb
    };
    
    [uacm handleActivityContinuation:dict isSuspended:nil];
}

void LCOpenWebPage(NSString* webPageUrlString, NSString* originalUrl) {
    if ([NSUserDefaults.lcUserDefaults boolForKey:@"LCOpenWebPageWithoutAsking"]) {
        openUniversalLink(webPageUrlString);
        return;
    }
    
    NSURLComponents* newUrlComp = [NSURLComponents componentsWithString:originalUrl];
    __block BOOL anotherLCLaunched = false;
    forEachInstalledNotCurrentLC(YES, ^(NSString * scheme, BOOL* isBreak) {
        newUrlComp.scheme = scheme;
        [UIApplication.sharedApplication openURL:newUrlComp.URL options:@{} completionHandler:nil];
        *isBreak = YES;
        anotherLCLaunched = YES;
        return;
    });
    if(anotherLCLaunched) {
        return;
    }
    
    NSString *message = @"lc.guestTweak.openWebPageTip".loc;
    UIWindow *window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"LiveContainer" message:message preferredStyle:UIAlertControllerStyleAlert];
    UIAlertAction* okAction = [UIAlertAction actionWithTitle:@"lc.common.ok".loc style:UIAlertActionStyleDefault handler:^(UIAlertAction * action) {
        [NSClassFromString(@"LCSharedUtils") setWebPageUrlForNextLaunch:webPageUrlString];
        [NSClassFromString(@"LCSharedUtils") launchToGuestAppWithClassicMode:0];
    }];
    [alert addAction:okAction];
    UIAlertAction* openNowAction = [UIAlertAction actionWithTitle:@"lc.guestTweak.openInCurrentApp".loc style:UIAlertActionStyleDefault handler:^(UIAlertAction * action) {
        openUniversalLink(webPageUrlString);
        window.windowScene = nil;
    }];

    forEachInstalledNotCurrentLC(NO, ^(NSString * scheme, BOOL* isBreak) {
        UIAlertAction* openlc2Action = [UIAlertAction actionWithTitle:[@"lc.guestTweak.openInLc %@" localizeWithFormat:scheme] style:UIAlertActionStyleDefault handler:^(UIAlertAction * action) {
            newUrlComp.scheme = scheme;
            [UIApplication.sharedApplication openURL:newUrlComp.URL options:@{} completionHandler:nil];
            window.windowScene = nil;
        }];
        [alert addAction:openlc2Action];
    });
    
    [alert addAction:openNowAction];
    UIAlertAction* cancelAction = [UIAlertAction actionWithTitle:@"lc.common.cancel".loc style:UIAlertActionStyleCancel handler:^(UIAlertAction * action) {
        window.windowScene = nil;
    }];
    [alert addAction:cancelAction];
    window.rootViewController = [UIViewController new];
    window.windowLevel = UIApplication.sharedApplication.windows.lastObject.windowLevel + 1;
    window.windowScene = (id)UIApplication.sharedApplication.connectedScenes.anyObject;
    [window makeKeyAndVisible];
    [window.rootViewController presentViewController:alert animated:YES completion:nil];
    objc_setAssociatedObject(alert, @"window", window, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    

}

void LCOpenSideStoreURL(NSURL* sidestoreUrl) {
    if ([NSUserDefaults.lcUserDefaults boolForKey:@"LCSwitchAppWithoutAsking"]) {
        [NSUserDefaults.lcUserDefaults setObject:sidestoreUrl.absoluteString forKey:@"launchAppUrlScheme"];
        [NSUserDefaults.lcUserDefaults setObject:@"builtinSideStore" forKey:@"selected"];
        [NSClassFromString(@"LCSharedUtils") launchToGuestAppWithClassicMode:0];
    }
    NSString *message = [@"lc.guestTweak.appSwitchTip %@" localizeWithFormat:@"SideStore"];
    UIWindow *window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"LiveContainer" message:message preferredStyle:UIAlertControllerStyleAlert];
    UIAlertAction* okAction = [UIAlertAction actionWithTitle:@"lc.common.ok".loc style:UIAlertActionStyleDefault handler:^(UIAlertAction * action) {
        [NSUserDefaults.lcUserDefaults setObject:sidestoreUrl.absoluteString forKey:@"launchAppUrlScheme"];
        [NSUserDefaults.lcUserDefaults setObject:@"builtinSideStore" forKey:@"selected"];
        [NSClassFromString(@"LCSharedUtils") launchToGuestAppWithClassicMode:0];
    }];
    [alert addAction:okAction];
    
    UIAlertAction* cancelAction = [UIAlertAction actionWithTitle:@"lc.common.cancel".loc style:UIAlertActionStyleCancel handler:^(UIAlertAction * action) {
        window.windowScene = nil;
    }];
    [alert addAction:cancelAction];
    window.rootViewController = [UIViewController new];
    window.windowLevel = UIApplication.sharedApplication.windows.lastObject.windowLevel + 1;
    window.windowScene = (id)UIApplication.sharedApplication.connectedScenes.anyObject;
    [window makeKeyAndVisible];
    [window.rootViewController presentViewController:alert animated:YES completion:nil];
    objc_setAssociatedObject(alert, @"window", window, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    
}

void authenticateUser(void (^completion)(BOOL success, NSError *error)) {
    LAContext *context = [[LAContext alloc] init];
    NSError *error = nil;

    if ([context canEvaluatePolicy:LAPolicyDeviceOwnerAuthentication error:&error]) {
        NSString *reason = @"lc.utils.requireAuthentication".loc;

        // Evaluate the policy for both biometric and passcode authentication
        [context evaluatePolicy:LAPolicyDeviceOwnerAuthentication
                localizedReason:reason
                          reply:^(BOOL success, NSError * _Nullable evaluationError) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (success) {
                    completion(YES, nil);
                } else {
                    completion(NO, evaluationError);
                }
            });
        }];
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            if([error code] == LAErrorPasscodeNotSet) {
                completion(YES, nil);
            } else {
                completion(NO, error);
            }
        });
    }
}

void handleLiveContainerLaunch(NSString* bundleName, NSString* containerFolderName, NSURL* url) {
    // check if there are other LCs is running this app
        NSString* runningLC = [NSClassFromString(@"LCSharedUtils") getContainerUsingLCSchemeWithFolderName:containerFolderName];
        // the app is running in an lc, that lc is not me, also is not my avatar
        if(runningLC) {
            if([runningLC hasSuffix:@"liveprocess"]) {
                runningLC = runningLC.stringByDeletingPathExtension;
            }
            NSString* urlStr = [NSString stringWithFormat:@"%@://livecontainer-launch?bundle-name=%@&container-folder-name=%@", runningLC, bundleName, containerFolderName];
            [UIApplication.sharedApplication openURL:[NSURL URLWithString:urlStr] options:@{} completionHandler:nil];
            return;
        }
        
        bool isSharedApp = false;
        NSBundle* bundle = [NSClassFromString(@"LCSharedUtils") findBundleWithBundleId: bundleName isSharedAppOut:&isSharedApp];
        NSDictionary* lcAppInfo;
        if(bundle) {
            lcAppInfo = [NSDictionary dictionaryWithContentsOfURL:[bundle URLForResource:@"LCAppInfo" withExtension:@"plist"]];
        }
        
        if(!bundle || ([lcAppInfo[@"isHidden"] boolValue] && [NSUserDefaults.lcSharedDefaults boolForKey:@"LCStrictHiding"])) {
            LCShowAppNotFoundAlert(bundleName);
        } else if ([lcAppInfo[@"isLocked"] boolValue]) {
            // need authentication
            authenticateUser(^(BOOL success, NSError *error) {
                if (success) {
                    LCShowSwitchAppConfirmation(url, bundleName, isSharedApp);
                } else {
                    if ([error.domain isEqualToString:LAErrorDomain]) {
                        if (error.code != LAErrorUserCancel) {
                            NSLog(@"[LC] Authentication Error: %@", error.localizedDescription);
                        }
                    } else {
                        NSLog(@"[LC] Authentication Error: %@", error.localizedDescription);
                    }
                }
            });
        } else {
            LCShowSwitchAppConfirmation(url, bundleName, isSharedApp);
        }
    
}

BOOL shouldRedirectOpenURLToHost(NSURL* url) {
    NSUserDefaults *ud = NSUserDefaults.lcSharedDefaults;
    return NSUserDefaults.isLiveProcess &&
    [ud boolForKey:@"LCRedirectURLToHost"] &&
    [[ud arrayForKey:@"LCGuestURLSchemes"] containsObject:url.scheme];
}
BOOL canAppOpenItself(NSURL* url) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSDictionary *infoDictionary = [[NSBundle mainBundle] infoDictionary];
        NSArray *urlTypes = [infoDictionary objectForKey:@"CFBundleURLTypes"];
        LCSupportedUrlSchemes = [[NSMutableArray alloc] init];
        for (NSDictionary *urlType in urlTypes) {
            NSArray *schemes = [urlType objectForKey:@"CFBundleURLSchemes"];
            for(NSString* scheme in schemes) {
                [LCSupportedUrlSchemes addObject:[scheme lowercaseString]];
            }
        }
    });
    return [LCSupportedUrlSchemes containsObject:[url.scheme lowercaseString]];
}

typedef NS_ENUM(NSInteger, LCControlAppURLHandling) {
    LCControlAppURLHandlingPassThrough,
    LCControlAppURLHandlingReplaceURL,
    LCControlAppURLHandlingStop,
};

static NSString* LCDecodedURLStringFromControlURL(NSURL *url) {
    NSURLComponents* lcUrl = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    NSString* realUrlEncoded = nil;
    for(NSURLQueryItem *queryItem in lcUrl.queryItems) {
        if([queryItem.name isEqualToString:@"url"]) {
            realUrlEncoded = queryItem.value;
            break;
        }
    }
    if(!realUrlEncoded) {
        realUrlEncoded = lcUrl.queryItems.firstObject.value;
    }
    if(!realUrlEncoded) {
        return nil;
    }
    NSData *decodedData = [[NSData alloc] initWithBase64EncodedString:realUrlEncoded options:0];
    if(!decodedData) {
        return nil;
    }
    return [[NSString alloc] initWithData:decodedData encoding:NSUTF8StringEncoding];
}

static void resolveLaunchExtensionFileBookmark(void) {
    NSData* bookmarkData = [NSUserDefaults.lcSharedDefaults dataForKey:@"LCLaunchExtensionFileBookmark"];
    if(!bookmarkData) {
        return;
    }
    BOOL isStale = NO;
    NSError* error = nil;
    NSURL* resolvedURL = [NSURL URLByResolvingBookmarkData:bookmarkData
                                                   options:(1UL << 10)
                                             relativeToURL:nil
                                       bookmarkDataIsStale:&isStale
                                                     error:&error];
    if(!resolvedURL) {
        NSLog(@"[LC] Failed to resolve shared file bookmark: %@", error.localizedDescription);
    }
    [NSUserDefaults.lcSharedDefaults removeObjectForKey:@"LCLaunchExtensionFileBookmark"];
    
}

static LCControlAppURLHandling LCHandleControlAppURL(NSURL *url, NSString** modifiedURLStr) {
    if(!url || url.isFileURL) {
        return LCControlAppURLHandlingPassThrough;
    }

    // pass through sidestore urls
    if(NSUserDefaults.isSideStore && ![url.scheme isEqualToString:@"livecontainer"]) {
        return LCControlAppURLHandlingPassThrough;
    }

    if([url.scheme isEqualToString:@"sidestore"]) {
        LCOpenSideStoreURL(url);
        return LCControlAppURLHandlingStop;
    }

    NSString *lcScheme = NSUserDefaults.lcAppUrlScheme;
    // pass through any url that should not be handled by current lc
    if(![url.scheme isEqualToString:lcScheme]) {
        return LCControlAppURLHandlingPassThrough;
    }
    NSString* urlHost = url.host;
    
    if([urlHost isEqualToString:@"livecontainer-relaunch"]) {
        return LCControlAppURLHandlingStop;
    }
    
    if([urlHost isEqualToString:@"livecontainer-launch"]) {
        // If it's not current app, then switch, otherwise check if we need to open the url
        NSString* bundleName = nil;
        NSString* openUrl = nil;
        NSString* containerFolderName = nil;
        NSURLComponents* components = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
        for (NSURLQueryItem* queryItem in components.queryItems) {
            if ([queryItem.name isEqualToString:@"bundle-name"]) {
                bundleName = queryItem.value;
            } else if ([queryItem.name isEqualToString:@"open-url"]) {
                NSData *decodedData = [[NSData alloc] initWithBase64EncodedString:queryItem.value options:0];
                openUrl = [[NSString alloc] initWithData:decodedData encoding:NSUTF8StringEncoding];
            } else if ([queryItem.name isEqualToString:@"container-folder-name"]) {
                containerFolderName = queryItem.value;
            }
        }
        
        // launch to LiveContainerUI
        if([bundleName isEqualToString:@"ui"]) {
            LCShowSwitchAppConfirmation(url, @"LiveContainer", false);
            return LCControlAppURLHandlingStop;
        }
        
        NSString* containerId = [NSString stringWithUTF8String:getenv("HOME")].lastPathComponent;
        if(!containerFolderName) {
            containerFolderName = findDefaultContainerWithBundleId(bundleName);
        }
        // current bundlename and container folder name matches OR sidestore is running and we are launching builtinSideStore
        if (([bundleName isEqualToString:NSBundle.mainBundle.bundlePath.lastPathComponent] && [containerId isEqualToString:containerFolderName]) ||
            (NSUserDefaults.isSideStore && [bundleName isEqualToString:@"builtinSideStore"])) {
            if(openUrl) {
                if([openUrl hasPrefix:@"file:"]) {
                    resolveLaunchExtensionFileBookmark();
                    *modifiedURLStr = openUrl;
                    return LCControlAppURLHandlingReplaceURL;
                } else {
                    openUniversalLink(openUrl);
                }
            }
        } else {
            if([bundleName isEqualToString:@"builtinSideStore"]) {
                LCShowSwitchAppConfirmation(url, @"SideStore", NO);
                return LCControlAppURLHandlingStop;
            }
            handleLiveContainerLaunch(bundleName, containerFolderName, url);
        }
        
        return LCControlAppURLHandlingStop;
    }

    if([urlHost isEqualToString:@"open-web-page"]) {
        NSString *decodedUrl = LCDecodedURLStringFromControlURL(url);
        if(decodedUrl) {
            LCOpenWebPage(decodedUrl, url.absoluteString);
        }
        return LCControlAppURLHandlingStop;
    }

    if([urlHost isEqualToString:@"open-url"]) {
        NSString *decodedUrl = LCDecodedURLStringFromControlURL(url);
        if(!decodedUrl) {
            return LCControlAppURLHandlingStop;
        }
        // it's a Universal link, let's call -[UIActivityContinuationManager handleActivityContinuation:isSuspended:]
        if([decodedUrl hasPrefix:@"https"]) {
            openUniversalLink(decodedUrl);
            return LCControlAppURLHandlingStop;
        }
        *modifiedURLStr = decodedUrl;
        return LCControlAppURLHandlingReplaceURL;
    }

    if([urlHost isEqualToString:@"install"]) {
        LCShowAlert(@"lc.guestTweak.restartToInstall".loc);
        return LCControlAppURLHandlingStop;
    }

    return LCControlAppURLHandlingStop;
}

// Handler for AppDelegate
@implementation UIApplication(LiveContainerHook)
- (void)hook__applicationOpenURLAction:(id)action payload:(NSDictionary *)payload origin:(id)origin {
    NSURL *url = [NSURL URLWithString:payload[UIApplicationLaunchOptionsURLKey]];
    NSString* replacementURLString = nil;
    LCControlAppURLHandling decision = LCHandleControlAppURL(url, &replacementURLString);
    if(decision == LCControlAppURLHandlingStop) {
        return;
    }
    if(decision == LCControlAppURLHandlingReplaceURL) {
        NSMutableDictionary* newPayload = [payload mutableCopy];
        newPayload[UIApplicationLaunchOptionsURLKey] = replacementURLString;
        [self hook__applicationOpenURLAction:action payload:newPayload origin:origin];
        return;
    }
    [self hook__applicationOpenURLAction:action payload:payload origin:origin];
}

- (void)hook__connectUISceneFromFBSScene:(id)scene transitionContext:(UIApplicationSceneTransitionContext*)context {
#if !TARGET_OS_MACCATALYST
    NSString* decodedUrlStr = launchURLProcessed ? nil : NSUserDefaults.lcLaunchURL;
    launchURLProcessed = YES;
    NSString* urlStr;
        
    if(!decodedUrlStr && context.payload && (urlStr = context.payload[UIApplicationLaunchOptionsURLKey])) {
        do {
            if([urlStr hasPrefix:[NSString stringWithFormat: @"%@://open-url", NSUserDefaults.lcAppUrlScheme]]) {
                NSURLComponents* lcUrl = [NSURLComponents componentsWithString:urlStr];
                NSString* realUrlEncoded = lcUrl.queryItems[0].value;
                if(!realUrlEncoded) break;
                // Convert the base64 encoded url into String
                NSData *decodedData = [[NSData alloc] initWithBase64EncodedString:realUrlEncoded options:0];
                decodedUrlStr = [[NSString alloc] initWithData:decodedData encoding:NSUTF8StringEncoding];
            } else if([urlStr hasPrefix:NSUserDefaults.lcAppUrlScheme]) {
                context.payload = nil;
                context.actions = nil;
            }
        } while (0);
    }
    
    do {
        if(!decodedUrlStr) break;
        NSURL* decodedUrl = [NSURL URLWithString:decodedUrlStr];
        if(decodedUrl.isFileURL) {
            resolveLaunchExtensionFileBookmark();
        }
        
        NSMutableDictionary* newDict = [context.payload mutableCopy];
        if(!newDict) newDict = [NSMutableDictionary new];
        newDict[UIApplicationLaunchOptionsURLKey] = decodedUrlStr;
        context.payload = newDict;
        
        
        UIOpenURLAction *urlAction = nil;
        for (id obj in context.actions.allObjects) {
            if ([obj isKindOfClass:UIOpenURLAction.class]) {
                urlAction = obj;
                break;
            }
        }
        
        NSMutableSet *newActions = context.actions.mutableCopy;
        if(newActions && urlAction) {
            [newActions removeObject:urlAction];
        }
        if(!newActions) newActions = [NSMutableSet new];
        
        UIOpenURLAction *newUrlAction = [[UIOpenURLAction alloc] initWithURL:decodedUrl];
        [newActions addObject:newUrlAction];
        context.actions = newActions;
        
    } while(0);
    
#endif
    [self hook__connectUISceneFromFBSScene:scene transitionContext:context];
}

-(BOOL)hook__handleDelegateCallbacksWithOptions:(id)arg1 isSuspended:(BOOL)arg2 restoreState:(BOOL)arg3 {
    BOOL ans = [self hook__handleDelegateCallbacksWithOptions:arg1 isSuspended:arg2 restoreState:arg3];
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
//        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            LSApplicationWorkspace* workspace = [objc_lookUpClass("LSApplicationWorkspace") defaultWorkspace];
            [workspace openApplicationWithBundleID:@"com.apple.springboard"];
            [workspace openApplicationWithBundleID:NSUserDefaults.lcMainBundle.bundleIdentifier];
        });

    });


    return ans;
}

- (void)hook_openURL:(NSURL *)url options:(NSDictionary<NSString *,id> *)options completionHandler:(void (^)(_Bool))completion {
    if(NSUserDefaults.isSideStore && ![url.scheme isEqualToString:@"livecontainer"]) {
        [self hook_openURL:url options:options completionHandler:completion];
        return;
    }
    
    BOOL openSelf = canAppOpenItself(url);
    BOOL redirectToHost = shouldRedirectOpenURLToHost(url);;
    if(openSelf || redirectToHost) {
        NSString* schemeToUse = openSelf ? NSUserDefaults.lcAppUrlScheme : @"livecontainer";
        NSData *data = [url.absoluteString dataUsingEncoding:NSUTF8StringEncoding];
        NSString *encodedUrl = [data base64EncodedStringWithOptions:0];
        NSString* finalUrlStr = [NSString stringWithFormat:@"%@://open-url?url=%@", schemeToUse, encodedUrl];
        NSURL* finalUrl = [NSURL URLWithString:finalUrlStr];
        [self hook_openURL:finalUrl options:options completionHandler:completion];
    } else {
        [self hook_openURL:url options:options completionHandler:completion];
    }
}
- (BOOL)hook_canOpenURL:(NSURL *) url {
    return canAppOpenItself(url) || shouldRedirectOpenURLToHost(url) || [self hook_canOpenURL:url];
}

- (void)hook_setDelegate:(id<UIApplicationDelegate>)delegate {
    if(![delegate respondsToSelector:@selector(application:configurationForConnectingSceneSession:options:)]) {
        // Fix old apps black screen when UIApplicationSupportsMultipleScenes is YES
        swizzle(UIWindow.class, @selector(makeKeyAndVisible), @selector(hook_makeKeyAndVisible));
        swizzle(UIWindow.class, @selector(makeKeyWindow), @selector(hook_makeKeyWindow));
        swizzle(UIWindow.class, @selector(setHidden:), @selector(hook_setHidden:));
        // Fix apps that do not support UISceneDelegate getting 0 status bar frame
        swizzle(UIApplication.class, @selector(statusBarFrame), @selector(hook_statusBarFrame));
    }
    [self hook_setDelegate:delegate];
}

+ (BOOL)_wantsApplicationBehaviorAsExtension {
    // Fix LiveProcess: Make _UIApplicationWantsExtensionBehavior return NO so delegate code runs in the run loop
    return YES;
}

- (CGRect)hook_statusBarFrame {
    UIStatusBarManager* manager = [(UIWindowScene*)(UIApplication.sharedApplication.connectedScenes.anyObject) statusBarManager];
    if(manager) {
        return manager.statusBarFrame;
    } else {
        return [self hook_statusBarFrame];
    }
}

@end

// Handler for SceneDelegate
@implementation UIScene(LiveContainerHook)
- (void)hook_scene:(id)scene didReceiveActions:(NSSet *)actions fromTransitionContext:(id)context {
    UIOpenURLAction *urlAction = nil;
    for (id obj in actions.allObjects) {
        if ([obj isKindOfClass:UIOpenURLAction.class]) {
            urlAction = obj;
            break;
        }
    }

    if(!urlAction) {
        [self hook_scene:scene didReceiveActions:actions fromTransitionContext:context];
        return;
    }
    NSString* replacementURLString = nil;
    LCControlAppURLHandling decision = LCHandleControlAppURL(urlAction.url, &replacementURLString);
    if(decision == LCControlAppURLHandlingStop) {
        return;
    }
    if(decision == LCControlAppURLHandlingReplaceURL) {
        NSURL* finalURL = [NSURL URLWithString:replacementURLString];
        if(!finalURL) {
            return;
        }
        NSMutableSet *newActions = actions.mutableCopy;
        [newActions removeObject:urlAction];
        UIOpenURLAction *newUrlAction = [[UIOpenURLAction alloc] initWithURL:finalURL];
        [newActions addObject:newUrlAction];
        [self hook_scene:scene didReceiveActions:newActions fromTransitionContext:context];
        return;
    }
    [self hook_scene:scene didReceiveActions:actions fromTransitionContext:context];
}

- (void)hook_openURL:(NSURL *)url options:(UISceneOpenExternalURLOptions *)options completionHandler:(void (^)(BOOL success))completion {
    BOOL openSelf = canAppOpenItself(url);
    BOOL redirectToHost = shouldRedirectOpenURLToHost(url);
    if(openSelf || redirectToHost) {
        NSString* schemeToUse = openSelf ? NSUserDefaults.lcAppUrlScheme : @"livecontainer";
        NSData *data = [url.absoluteString dataUsingEncoding:NSUTF8StringEncoding];
        NSString *encodedUrl = [data base64EncodedStringWithOptions:0];
        NSString* finalUrlStr = [NSString stringWithFormat:@"%@://open-url?url=%@", schemeToUse, encodedUrl];
        NSURL* finalUrl = [NSURL URLWithString:finalUrlStr];
        [self hook_openURL:finalUrl options:options completionHandler:completion];
    } else {
        [self hook_openURL:url options:options completionHandler:completion];
    }
}
@end

@implementation FBSSceneParameters(LiveContainerHook)
- (instancetype)hook_initWithXPCDictionary:(NSDictionary*)dict {

    FBSSceneParameters* ans = [self hook_initWithXPCDictionary:dict];
    UIMutableApplicationSceneSettings* settings = [ans.settings mutableCopy];
    UIMutableApplicationSceneClientSettings* clientSettings = [ans.clientSettings mutableCopy];
    [settings setInterfaceOrientation:LCOrientationLock];
    [clientSettings setInterfaceOrientation:LCOrientationLock];
    ans.settings = settings;
    ans.clientSettings = clientSettings;
    return ans;
}
@end



@implementation UIViewController(LiveContainerHook)

- (UIInterfaceOrientationMask)hook___supportedInterfaceOrientations {
    if(LCOrientationLock == UIInterfaceOrientationLandscapeRight) {
        return UIInterfaceOrientationMaskLandscape;
    } else {
        return UIInterfaceOrientationMaskPortrait;
    }

}

- (BOOL)hook_shouldAutorotateToInterfaceOrientation:(NSInteger)orientation {
    return YES;
}

@end

@implementation UIViewController(LiveContainerOrientationCompat)

// Log (without changing) cases where the app declares landscape support but UIKit reports a
// portrait-only mask for a controller. This is the diagnostic for the "landscape layout inside a
// portrait scene" issue; the actual rotation is driven by the request hooks below.
- (UIInterfaceOrientationMask)hook___supportedInterfaceOrientationsLog {
    UIInterfaceOrientationMask mask = [self hook___supportedInterfaceOrientationsLog];
    UIInterfaceOrientationMask declared = LCGuestDeclaredOrientationsMask();
    if(declared & UIInterfaceOrientationMaskLandscape && (mask & UIInterfaceOrientationMaskLandscape) == 0) {
        static NSMutableSet<NSString *> *loggedClasses;
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{
            loggedClasses = [NSMutableSet set];
        });
        @synchronized(loggedClasses) {
            NSString *className = NSStringFromClass(self.class);
            if(![loggedClasses containsObject:className]) {
                [loggedClasses addObject:className];
                NSLog(@"[LiveContainer] %@ reports portrait-only mask %lu but guest declares landscape %lu",
                      className, (unsigned long)mask, (unsigned long)declared);
            }
        }
    }
    return mask;
}

- (void)hook_viewWillTransitionToSize:(CGSize)size withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    [self hook_viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
    UIWindowScene *scene = LCActiveWindowScene();
    LCOrientationDebugTransitionCount++;
    LCOrientationDebugLastTransition = [NSString stringWithFormat:@"%.0fx%.0f (%@)",
                                        size.width, size.height, LCOrientationName(scene.interfaceOrientation)];
    if(!self.parentViewController) {
        NSLog(@"[LiveContainer] root %@ transitioned to %@, scene orientation %ld, bounds %@",
              NSStringFromClass(self.class), NSStringFromCGSize(size),
              (long)scene.interfaceOrientation, NSStringFromCGRect(scene.coordinateSpace.bounds));
        UIWindow *keyWindow = self.view.window;
        if(keyWindow.isKeyWindow) {
            void (^normalize)(void) = ^{
                LCNormalizeKeyWindowGeometry(keyWindow);
            };
            if(coordinator) {
                [coordinator animateAlongsideTransition:nil completion:^(id<UIViewControllerTransitionCoordinatorContext> context) {
                    normalize();
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                                   dispatch_get_main_queue(), normalize);
                }];
            } else {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), normalize);
            }
        }
    }
    LCOrientationDebugRefresh();
}

// Fullscreen players usually expose a landscape-only mask through their view controller. If UIKit
// ignores the resulting rotation request (because the scene was created with LiveContainer's
// orientation set), forward the unambiguous mask to the scene manually.
- (void)hook_setNeedsUpdateOfSupportedInterfaceOrientations API_AVAILABLE(ios(16.0)) {
    [self hook_setNeedsUpdateOfSupportedInterfaceOrientations];
    UIViewController *vc = self;
    while(vc.presentedViewController) {
        vc = vc.presentedViewController;
    }
    UIInterfaceOrientationMask mask = [vc supportedInterfaceOrientations];
    BOOL hasPortrait = (mask & UIInterfaceOrientationMaskPortrait) != 0;
    BOOL hasLandscape = (mask & UIInterfaceOrientationMaskLandscape) != 0;
    if(hasPortrait == hasLandscape) {
        return;
    }
    NSLog(@"[LiveContainer] %@ asked to update supported orientations, top %@ mask %lu",
          NSStringFromClass(self.class), NSStringFromClass(vc.class), (unsigned long)mask);
    UIInterfaceOrientationMask requestedMask = hasLandscape
        ? (mask & UIInterfaceOrientationMaskLandscape)
        : (mask & UIInterfaceOrientationMaskPortrait);
    LCRequestSceneOrientationMask(requestedMask, @"supported orientations update");
}

- (void)hook_viewWillAppear:(BOOL)animated {
    [self hook_viewWillAppear:animated];
    LCUpdateSceneOrientationForController(self);
}

- (void)hook_presentViewController:(UIViewController *)viewControllerToPresent animated:(BOOL)flag completion:(void (^)(void))completion {
    [self hook_presentViewController:viewControllerToPresent animated:flag completion:^{
        if(completion) {
            completion();
        }
        LCUpdateSceneOrientationForController(viewControllerToPresent);
    }];
}

- (void)hook_dismissViewControllerAnimated:(BOOL)flag completion:(void (^)(void))completion {
    UIViewController *presenting = self.presentingViewController ?: self;
    [self hook_dismissViewControllerAnimated:flag completion:^{
        if(completion) {
            completion();
        }
        LCUpdateSceneOrientationForController(presenting);
        // Returning from a forced landscape fullscreen while the phone is held portrait should
        // restore portrait instead of leaving the guest (and the host after exit) sideways.
        UIDeviceOrientation device = UIDevice.currentDevice.orientation;
        BOOL devicePortrait = device == UIDeviceOrientationPortrait || device == UIDeviceOrientationPortraitUpsideDown;
        UIWindowScene *scene = LCActiveWindowScene();
        if(devicePortrait && scene &&
           (LCMaskForInterfaceOrientation(scene.interfaceOrientation) & UIInterfaceOrientationMaskLandscape)) {
            LCRequestSceneOrientationMask(UIInterfaceOrientationMaskPortrait, @"fullscreen dismissed in portrait");
        }
    }];
}

@end

@implementation UIWindowScene(LiveContainerOrientationCompat)

- (void)hook_requestGeometryUpdateWithPreferences:(id)preferences errorHandler:(void (^)(NSError * _Nonnull))errorHandler API_AVAILABLE(ios(16.0)) {
    if(@available(iOS 16.0, *)) {
        if([preferences isKindOfClass:UIWindowSceneGeometryPreferencesIOS.class]) {
            NSLog(@"[LiveContainer] guest requestGeometryUpdate mask %lu, scene %ld, bounds %@",
                  (unsigned long)((UIWindowSceneGeometryPreferencesIOS *)preferences).interfaceOrientations,
                  (long)self.interfaceOrientation, NSStringFromCGRect(self.coordinateSpace.bounds));
        }
    }
    [self hook_requestGeometryUpdateWithPreferences:preferences errorHandler:^(NSError * _Nonnull error) {
        NSLog(@"[LiveContainer] guest geometry update failed: %@", error);
        if(errorHandler) {
            errorHandler(error);
        }
    }];
}

@end

@implementation UIApplication(LiveContainerOrientationCompat)

- (void)hook_setStatusBarOrientation:(UIInterfaceOrientation)orientation animated:(BOOL)animated {
    [self hook_setStatusBarOrientation:orientation animated:animated];
    LCRequestSceneOrientation(orientation, @"UIApplication.setStatusBarOrientation");
}

@end

@implementation UIDevice(LiveContainerOrientationCompat)

- (void)hook_setOrientation:(UIDeviceOrientation)orientation {
    [self hook_setOrientation:orientation];
    LCRequestSceneOrientation((UIInterfaceOrientation)orientation, @"UIDevice.setOrientation");
}

- (void)hook_setValue:(id)value forKey:(NSString *)key {
    [self hook_setValue:value forKey:key];
    if([key isEqualToString:@"orientation"] && [value isKindOfClass:NSNumber.class]) {
        LCRequestSceneOrientation((UIInterfaceOrientation)[value integerValue],
                                  @"UIDevice setValue:forKey:orientation");
    }
}

@end

@implementation UIWindow(hook)
- (void)hook_setAutorotates:(BOOL)autorotates forceUpdateInterfaceOrientation:(BOOL)force {
    [self hook_setAutorotates:YES forceUpdateInterfaceOrientation:YES];
}

- (void)hook_makeKeyAndVisible {
    [self updateWindowScene];
    [self hook_makeKeyAndVisible];
}
- (void)hook_makeKeyWindow {
    [self updateWindowScene];
    [self hook_makeKeyWindow];
}
- (void)hook_resignKeyWindow {
    [self updateWindowScene];
    [self hook_resignKeyWindow];
}
- (void)hook_setHidden:(BOOL)hidden {
    [self updateWindowScene];
    [self hook_setHidden:hidden];
}
- (void)updateWindowScene {
    for(UIWindowScene *windowScene in UIApplication.sharedApplication.connectedScenes) {
        if(!self.windowScene && self.screen == windowScene.screen) {
            self.windowScene = windowScene;
            break;
        }
    }
}
@end
