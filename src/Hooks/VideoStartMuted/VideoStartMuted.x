//
// VideoStartMuted.x
// Clean, self-contained default-muted playback for immersive videos.
//
// Behavior when `video_start_muted` is enabled:
//   1. Opening a non-broadcast immersive video starts muted.
//   2. Swiping to a new video card/item re-mutes automatically.
//   3. Pressing hardware Volume Up unmutes the current video until the next swipe.
//

#import "../HookHelpers.h"
#import <mach-o/loader.h>

typedef void (*NFBImmersiveSetMutedFn)(uint8_t muted,
    void* __attribute__((swift_context)) controller) __attribute__((swiftcall));

static NFBImmersiveSetMutedFn gSetImmersiveMuted = NULL;
static Class gImmersiveControllerClass = Nil;
static const void* kNFBMuteControllerKey = &kNFBMuteControllerKey;
static char kNFBVolumeKVOContext;

static void NFBApplyImmersiveMuted(UIViewController* controller, BOOL muted) {
    if (!controller) return;
    if (gSetImmersiveMuted) {
        gSetImmersiveMuted(muted ? 1 : 0, (__bridge void*)controller);
        return;
    }
    SEL setter = @selector(setAudioSessionMuted:);
    if ([controller respondsToSelector:setter]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(controller, setter, muted);
    }
}

static BOOL NFBIsImmersiveMuted(UIViewController* controller) {
    SEL getter = @selector(isAudioSessionMuted);
    if (!controller || ![controller respondsToSelector:getter]) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(controller, getter);
}

static UIView* NFBCurrentCardView(UIViewController* controller) {
    SEL sel = @selector(getCurrentCardView);
    if (!controller || ![controller respondsToSelector:sel]) return nil;
    id view = ((id (*)(id, SEL))objc_msgSend)(controller, sel);
    return [view isKindOfClass:[UIView class]] ? (UIView*)view : nil;
}

static BOOL NFBIsCurrentCardBroadcast(UIViewController* controller) {
    SEL sel = @selector(getCurrentCardBroadcast);
    if (!controller || ![controller respondsToSelector:sel]) return NO;
    return ((id (*)(id, SEL))objc_msgSend)(controller, sel) != nil;
}

static NSInteger NFBCurrentMediaIndex(UIViewController* controller) {
    SEL sel = @selector(currentMediaIndexForTransition);
    if (!controller || ![controller respondsToSelector:sel]) return -1;
    return ((NSInteger (*)(id, SEL))objc_msgSend)(controller, sel);
}

// MARK: - Per-Controller Mute & Volume-Up Observer

@interface NFBImmersiveMuteController : NSObject
@property (nonatomic, weak) UIViewController* owner;
@property (nonatomic, weak) UIView* activeCard;
@property (nonatomic) NSInteger activeMediaIndex;
@property (nonatomic) BOOL userUnmutedCurrent;
@property (nonatomic) BOOL updateQueued;
@property (nonatomic) BOOL observingVolume;
@property (nonatomic) float lastVolume;
- (void)startObserving:(UIViewController*)controller;
- (void)stopObserving;
- (void)muteIfNewVideoOn:(UIViewController*)controller;
@end

static NFBImmersiveMuteController* NFBMuteControllerFor(UIViewController* controller) {
    if (!controller) return nil;
    NFBImmersiveMuteController* tracker = objc_getAssociatedObject(controller, kNFBMuteControllerKey);
    if (!tracker) {
        tracker = [NFBImmersiveMuteController new];
        tracker.activeMediaIndex = -1;
        objc_setAssociatedObject(controller, kNFBMuteControllerKey, tracker, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return tracker;
}

@implementation NFBImmersiveMuteController

- (void)dealloc {
    [self stopObserving];
}

- (void)unmuteOnVolumeUp {
    UIViewController* controller = self.owner;
    if (!controller || !controller.viewIfLoaded.window) return;
    if (NFBIsImmersiveMuted(controller)) {
        self.userUnmutedCurrent = YES;
        NFBApplyImmersiveMuted(controller, NO);
    }
}

- (void)startObserving:(UIViewController*)controller {
    self.owner = controller;
    if (self.observingVolume) return;
    AVAudioSession* session = [AVAudioSession sharedInstance];
    self.lastVolume = session.outputVolume;
    [session addObserver:self
              forKeyPath:@"outputVolume"
                 options:NSKeyValueObservingOptionNew | NSKeyValueObservingOptionOld
                 context:&kNFBVolumeKVOContext];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(handleSystemVolumeChange:)
                                               name:@"AVSystemController_SystemVolumeDidChangeNotification"
                                             object:nil];
    self.observingVolume = YES;
}

- (void)stopObserving {
    if (!self.observingVolume) return;
    self.observingVolume = NO;
    @try {
        [[AVAudioSession sharedInstance] removeObserver:self
                                             forKeyPath:@"outputVolume"
                                                context:&kNFBVolumeKVOContext];
    } @catch (NSException* ignored) {
    }
    [NSNotificationCenter.defaultCenter removeObserver:self
                                                  name:@"AVSystemController_SystemVolumeDidChangeNotification"
                                                object:nil];
}

- (void)observeValueForKeyPath:(NSString*)keyPath
                      ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id>*)change
                       context:(void*)context {
    if (context != &kNFBVolumeKVOContext) {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
        return;
    }
    float newVol = [change[NSKeyValueChangeNewKey] floatValue];
    float oldVol = [change[NSKeyValueChangeOldKey] floatValue];
    float baseline = MAX(oldVol, self.lastVolume);
    self.lastVolume = newVol;
    if (newVol > baseline + 0.001f) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self unmuteOnVolumeUp];
        });
    }
}

- (void)handleSystemVolumeChange:(NSNotification*)note {
    NSDictionary* info = note.userInfo;
    NSString* reason = info[@"AVSystemController_AudioVolumeChangeReasonNotificationParameter"];
    if (reason && ![reason isEqualToString:@"ExplicitVolumeChange"]) return;
    NSNumber* volume = info[@"AVSystemController_AudioVolumeNotificationParameter"];
    if (![volume isKindOfClass:[NSNumber class]]) return;
    float newVol = volume.floatValue;
    float prev = self.lastVolume;
    self.lastVolume = newVol;
    if (newVol > prev + 0.001f || (newVol >= prev && newVol >= 0.99f)) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self unmuteOnVolumeUp];
        });
    }
}

- (void)muteIfNewVideoOn:(UIViewController*)controller {
    UIView* card = NFBCurrentCardView(controller);
    if (!card) return;

    NSInteger index = NFBCurrentMediaIndex(controller);
    if (card == self.activeCard) {
        if (self.activeMediaIndex < 0 && index >= 0) {
            self.activeMediaIndex = index;
            return;
        }
        if (index == self.activeMediaIndex || index < 0) return;
    }

    self.activeCard = card;
    self.activeMediaIndex = index;
    self.userUnmutedCurrent = NO;
    if ([BHTSettings boolForKey:@"video_start_muted"] && !NFBIsCurrentCardBroadcast(controller)) {
        NFBApplyImmersiveMuted(controller, YES);
    }
}

@end

static void NFBQueueMuteCheckFromPage(UIView* page) {
    if (!page.window || !gImmersiveControllerClass) return;
    UIResponder* responder = page;
    while (responder && ![responder isKindOfClass:gImmersiveControllerClass]) {
        responder = responder.nextResponder;
    }
    UIViewController* controller = (UIViewController*)responder;
    if (!controller) return;

    NFBImmersiveMuteController* tracker = NFBMuteControllerFor(controller);
    if (tracker.userUnmutedCurrent && NFBCurrentCardView(controller) == tracker.activeCard) return;
    if (tracker.updateQueued) return;
    tracker.updateQueued = YES;
    __weak UIViewController* weakController = controller;
    dispatch_async(dispatch_get_main_queue(), ^{
        tracker.updateQueued = NO;
        UIViewController* active = weakController;
        if (active.viewIfLoaded.window) [tracker muteIfNewVideoOn:active];
    });
}

static NFBImmersiveSetMutedFn NFBResolveImmersiveMuteHandler(Class controllerClass) {
    Method getter = class_getInstanceMethod(controllerClass, @selector(isAudioSessionMuted));
    if (!getter) return NULL;

    Dl_info image;
    if (!dladdr((const void*)method_getImplementation(getter), &image) ||
        !image.dli_fname || !strstr(image.dli_fname, "/T1Twitter.framework/T1Twitter")) {
        return NULL;
    }

    const struct mach_header_64* header = (const struct mach_header_64*)image.dli_fbase;
    if (header->magic != MH_MAGIC_64 || header->cputype != CPU_TYPE_ARM64) return NULL;

    // X 12.42.1 T1Twitter Mach-O UUID guard for ImmersiveAudioSessionManager mute setter.
    static const uint8_t kX12421UUID[16] = {
        0xbb, 0x9c, 0xd0, 0x55, 0xae, 0xfc, 0x31, 0xec,
        0xb9, 0x34, 0x1c, 0x11, 0x79, 0x31, 0x93, 0x3f,
    };
    const struct load_command* cmd = (const struct load_command*)(header + 1);
    for (uint32_t i = 0; i < header->ncmds; i++) {
        if (cmd->cmd == LC_UUID && cmd->cmdsize == sizeof(struct uuid_command)) {
            const struct uuid_command* uuid = (const struct uuid_command*)cmd;
            if (memcmp(uuid->uuid, kX12421UUID, sizeof(kX12421UUID)) == 0) {
                return (NFBImmersiveSetMutedFn)((const uint8_t*)header + 0xa7baf8);
            }
            return NULL;
        }
        cmd = (const struct load_command*)((const uint8_t*)cmd + cmd->cmdsize);
    }
    return NULL;
}

// MARK: - Hooks

%group NFBVideoStartMutedEntry
%hook T1ImmersiveFullScreenViewController
- (BOOL)_startsMuted {
    BOOL nativeMuted = %orig;
    if (nativeMuted || ![BHTSettings boolForKey:@"video_start_muted"]) return nativeMuted;
    id broadcast = [self respondsToSelector:@selector(initialBroadcast)]
        ? ((id (*)(id, SEL))objc_msgSend)(self, @selector(initialBroadcast))
        : nil;
    NSString* broadcastID = [self respondsToSelector:@selector(initialBroadcastID)]
        ? ((id (*)(id, SEL))objc_msgSend)(self, @selector(initialBroadcastID))
        : nil;
    return !broadcast && !([broadcastID isKindOfClass:[NSString class]] && broadcastID.length > 0);
}
%end
%end

%group NFBVideoStartMutedSwipe
%hook T1ImmersiveViewController
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    NFBImmersiveMuteController* tracker = NFBMuteControllerFor(self);
    [tracker startObserving:self];
    [tracker muteIfNewVideoOn:self];
}

- (void)viewWillDisappear:(BOOL)animated {
    %orig;
    [NFBMuteControllerFor(self) stopObserving];
}

- (void)handlePan:(UIPanGestureRecognizer*)gesture {
    %orig;
    if (self.viewIfLoaded.window) [NFBMuteControllerFor(self) muteIfNewVideoOn:self];
}

- (BOOL)accessibilityScroll:(UIAccessibilityScrollDirection)direction {
    BOOL handled = %orig;
    if (handled && self.viewIfLoaded.window) [NFBMuteControllerFor(self) muteIfNewVideoOn:self];
    return handled;
}
%end

%hook _TtC14T1TwitterSwift22ImmersiveVideoPageView
- (void)player:(id)player didUpdatePlaybackState:(id)playbackState {
    %orig;
    if ([NSThread isMainThread]) {
        NFBQueueMuteCheckFromPage((UIView*)self);
    } else {
        __weak UIView* page = (UIView*)self;
        dispatch_async(dispatch_get_main_queue(), ^{
            NFBQueueMuteCheckFromPage(page);
        });
    }
}
%end
%end

%ctor {
    Class fullScreen = objc_getClass("T1ImmersiveFullScreenViewController");
    if (fullScreen && class_getInstanceMethod(fullScreen, @selector(_startsMuted))) {
        %init(NFBVideoStartMutedEntry);
    }

    gImmersiveControllerClass = objc_getClass("T1ImmersiveViewController");
    Class pageClass = objc_getClass("_TtC14T1TwitterSwift22ImmersiveVideoPageView");
    gSetImmersiveMuted = NFBResolveImmersiveMuteHandler(gImmersiveControllerClass);
    BOOL hasMuteSetter = (gSetImmersiveMuted != NULL) ||
        (class_getInstanceMethod(gImmersiveControllerClass, @selector(setAudioSessionMuted:)) != NULL);
    if (hasMuteSetter &&
        class_getInstanceMethod(gImmersiveControllerClass, @selector(getCurrentCardView)) &&
        class_getInstanceMethod(gImmersiveControllerClass, @selector(handlePan:)) &&
        class_getInstanceMethod(pageClass, @selector(player:didUpdatePlaybackState:))) {
        %init(NFBVideoStartMutedSwipe);
    }
}
