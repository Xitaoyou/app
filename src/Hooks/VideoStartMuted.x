#import "HookHelpers.h"
#import <mach-o/loader.h>

typedef void (*BHTImmersiveSetMuted)(uint8_t muted,
    void* __attribute__((swift_context)) controller) __attribute__((swiftcall));
static BHTImmersiveSetMuted setImmersiveMuted;

static char muteStateKey;
static char volumeKVOContext;
static Class immersiveControllerClass;

@interface BHTVideoMuteState : NSObject
@property (nonatomic, weak) UIView* activeCard;
@property (nonatomic) NSInteger mediaIndex;
@property (nonatomic) BOOL updateQueued;
@property (nonatomic) BOOL userUnmutedCurrent;
@property (nonatomic, weak) T1ImmersiveViewController* owner;
@property (nonatomic) BOOL observingVolume;
@property (nonatomic) float lastOutputVolume;
- (void)startObservingVolumeFor:(T1ImmersiveViewController*)controller;
- (void)stopObservingVolume;
@end

static BHTVideoMuteState* VideoMuteState(T1ImmersiveViewController* controller) {
    BHTVideoMuteState* state = objc_getAssociatedObject(controller, &muteStateKey);
    if (!state) {
        state = [BHTVideoMuteState new];
        objc_setAssociatedObject(controller, &muteStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return state;
}

@implementation BHTVideoMuteState

- (void)dealloc {
    [self stopObservingVolume];
}

- (void)unmuteOwnerOnVolumeUp {
    T1ImmersiveViewController* controller = self.owner;
    if (!controller || !controller.viewIfLoaded.window || !setImmersiveMuted) return;
    if ([controller respondsToSelector:@selector(isAudioSessionMuted)] &&
        [controller isAudioSessionMuted]) {
        self.userUnmutedCurrent = YES;
        setImmersiveMuted(0, (__bridge void*)controller);
    }
}

- (void)startObservingVolumeFor:(T1ImmersiveViewController*)controller {
    self.owner = controller;
    if (self.observingVolume) return;
    AVAudioSession* session = [AVAudioSession sharedInstance];
    self.lastOutputVolume = session.outputVolume;
    [session addObserver:self
              forKeyPath:@"outputVolume"
                 options:NSKeyValueObservingOptionNew | NSKeyValueObservingOptionOld
                 context:&volumeKVOContext];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(systemVolumeDidChange:)
                                               name:@"AVSystemController_SystemVolumeDidChangeNotification"
                                             object:nil];
    self.observingVolume = YES;
}

- (void)stopObservingVolume {
    if (!self.observingVolume) return;
    self.observingVolume = NO;
    @try {
        [[AVAudioSession sharedInstance] removeObserver:self
                                             forKeyPath:@"outputVolume"
                                                context:&volumeKVOContext];
    } @catch (NSException* exception) {
    }
    [NSNotificationCenter.defaultCenter removeObserver:self
                                                  name:@"AVSystemController_SystemVolumeDidChangeNotification"
                                                object:nil];
}

- (void)observeValueForKeyPath:(NSString*)keyPath
                      ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id>*)change
                       context:(void*)context {
    if (context != &volumeKVOContext) {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
        return;
    }
    float newVol = [change[NSKeyValueChangeNewKey] floatValue];
    float oldVol = [change[NSKeyValueChangeOldKey] floatValue];
    float baseline = MAX(oldVol, self.lastOutputVolume);
    self.lastOutputVolume = newVol;
    if (newVol > baseline + 0.001f) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self unmuteOwnerOnVolumeUp];
        });
    }
}

- (void)systemVolumeDidChange:(NSNotification*)note {
    NSDictionary* info = note.userInfo;
    NSString* reason = info[@"AVSystemController_AudioVolumeChangeReasonNotificationParameter"];
    if (reason && ![reason isEqualToString:@"ExplicitVolumeChange"]) return;
    NSNumber* volume = info[@"AVSystemController_AudioVolumeNotificationParameter"];
    if (![volume isKindOfClass:[NSNumber class]]) return;
    float newVol = volume.floatValue;
    float prev = self.lastOutputVolume;
    self.lastOutputVolume = newVol;
    // Also catch Volume Up when the device is already at max volume (1.0).
    if (newVol > prev + 0.001f || (newVol >= prev && newVol >= 0.99f)) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self unmuteOwnerOnVolumeUp];
        });
    }
}

@end

static void MuteNewImmersiveVideo(T1ImmersiveViewController* controller) {
    UIView* card = [controller getCurrentCardView];
    if (!card) return;

    BHTVideoMuteState* state = VideoMuteState(controller);
    NSInteger index = [controller currentMediaIndexForTransition];
    if (card == state.activeCard) {
        if (state.mediaIndex < 0 && index >= 0) {
            // Card published its initial media index after appearing; keep current mute state.
            state.mediaIndex = index;
            return;
        }
        if (index == state.mediaIndex || index < 0) return;
    }

    // Record the selection before changing audio, which may notify the player again.
    state.activeCard = card;
    state.mediaIndex = index;
    state.userUnmutedCurrent = NO;
    if ([BHTSettings boolForKey:@"video_start_muted"] && ![controller getCurrentCardBroadcast]) {
        setImmersiveMuted(1, (__bridge void*)controller);
    }
}

static void QueueImmersiveMuteUpdate(UIView* page) {
    if (!page.window) return;

    UIResponder* responder = page;
    while (responder && ![responder isKindOfClass:immersiveControllerClass]) {
        responder = responder.nextResponder;
    }
    T1ImmersiveViewController* controller = (T1ImmersiveViewController*)responder;
    if (!controller) return;

    BHTVideoMuteState* state = VideoMuteState(controller);
    if (state.userUnmutedCurrent && [controller getCurrentCardView] == state.activeCard) return;
    if (state.updateQueued) return;
    state.updateQueued = YES;
    __weak T1ImmersiveViewController* weakController = controller;
    dispatch_async(dispatch_get_main_queue(), ^{
        state.updateQueued = NO;
        // Let the Swift card finish publishing its state before calling back into it.
        T1ImmersiveViewController* activeController = weakController;
        if (activeController.viewIfLoaded.window) MuteNewImmersiveVideo(activeController);
    });
}

static BHTImmersiveSetMuted ResolveImmersiveMuteHandler(Class controller) {
    Method getter = class_getInstanceMethod(controller, @selector(isAudioSessionMuted));
    if (!getter) return NULL;

    Dl_info image;
    if (!dladdr((const void*)method_getImplementation(getter), &image) ||
        !image.dli_fname || !strstr(image.dli_fname, "/T1Twitter.framework/T1Twitter")) return NULL;

    const struct mach_header_64* header = image.dli_fbase;
    if (header->magic != MH_MAGIC_64 || header->cputype != CPU_TYPE_ARM64) return NULL;

    // X 12.42.1's ImmersiveAudioSessionManager delegate callback. It updates
    // the shared mute state and the native players/controls together.
    static const uint8_t expectedUUID[] = {
        0xbb, 0x9c, 0xd0, 0x55, 0xae, 0xfc, 0x31, 0xec,
        0xb9, 0x34, 0x1c, 0x11, 0x79, 0x31, 0x93, 0x3f,
    };
    const struct load_command* command = (const struct load_command*)(header + 1);
    for (uint32_t i = 0; i < header->ncmds; i++) {
        if (command->cmd == LC_UUID && command->cmdsize == sizeof(struct uuid_command)) {
            const struct uuid_command* uuid = (const struct uuid_command*)command;
            if (memcmp(uuid->uuid, expectedUUID, sizeof(expectedUUID)) == 0) {
                return (BHTImmersiveSetMuted)((const uint8_t*)header + 0xa7baf8);
            }
            return NULL;
        }
        command = (const struct load_command*)((const uint8_t*)command + command->cmdsize);
    }
    return NULL;
}

%group VideoStartMuted
%hook T1ImmersiveFullScreenViewController

- (BOOL)_startsMuted {
    BOOL nativeMuted = %orig;
    if (nativeMuted || ![BHTSettings boolForKey:@"video_start_muted"]) return nativeMuted;

    return !self.initialBroadcast && !self.initialBroadcastID.length;
}

%end
%end

%group VideoMuteOnSelection
%hook T1ImmersiveViewController

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    [VideoMuteState(self) startObservingVolumeFor:self];
    MuteNewImmersiveVideo(self);
}

- (void)viewWillDisappear:(BOOL)animated {
    %orig;
    [VideoMuteState(self) stopObservingVolume];
}

- (void)handlePan:(UIPanGestureRecognizer*)gesture {
    %orig;
    if (self.viewIfLoaded.window) MuteNewImmersiveVideo(self);
}

- (BOOL)accessibilityScroll:(UIAccessibilityScrollDirection)direction {
    BOOL handled = %orig;
    if (handled && self.viewIfLoaded.window) MuteNewImmersiveVideo(self);
    return handled;
}

%end

%hook _TtC14T1TwitterSwift22ImmersiveVideoPageView

- (void)player:(id)player didUpdatePlaybackState:(id)playbackState {
    %orig;
    if ([NSThread isMainThread]) {
        QueueImmersiveMuteUpdate((UIView*)self);
    } else {
        __weak UIView* page = (UIView*)self;
        dispatch_async(dispatch_get_main_queue(), ^{
            QueueImmersiveMuteUpdate(page);
        });
    }
}

%end
%end

%ctor {
    Class controller = objc_getClass("T1ImmersiveFullScreenViewController");
    if (class_getInstanceMethod(controller, @selector(_startsMuted)) &&
        class_getInstanceMethod(controller, @selector(initialBroadcast)) &&
        class_getInstanceMethod(controller, @selector(initialBroadcastID))) {
        %init(VideoStartMuted);
    }

    immersiveControllerClass = objc_getClass("T1ImmersiveViewController");
    Class page = objc_getClass("_TtC14T1TwitterSwift22ImmersiveVideoPageView");
    setImmersiveMuted = ResolveImmersiveMuteHandler(immersiveControllerClass);
    if (setImmersiveMuted &&
        class_getInstanceMethod(immersiveControllerClass, @selector(getCurrentCardView)) &&
        class_getInstanceMethod(immersiveControllerClass, @selector(getCurrentCardBroadcast)) &&
        class_getInstanceMethod(immersiveControllerClass, @selector(currentMediaIndexForTransition)) &&
        class_getInstanceMethod(immersiveControllerClass, @selector(handlePan:)) &&
        class_getInstanceMethod(page, @selector(player:didUpdatePlaybackState:))) {
        %init(VideoMuteOnSelection);
    }
}
