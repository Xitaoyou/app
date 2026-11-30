#import "HookHelpers.h"
#import <mach-o/loader.h>

typedef void (*BHTImmersiveSetMuted)(uint8_t muted,
    void* __attribute__((swift_context)) controller) __attribute__((swiftcall));
static BHTImmersiveSetMuted setImmersiveMuted;

@interface BHTVideoMuteState : NSObject
@property (nonatomic, weak) UIView* activeCard;
@property (nonatomic) NSInteger mediaIndex;
@property (nonatomic) BOOL updateQueued;
@end

@implementation BHTVideoMuteState
@end

static char muteStateKey;
static Class immersiveControllerClass;

static BHTVideoMuteState* VideoMuteState(T1ImmersiveViewController* controller) {
    BHTVideoMuteState* state = objc_getAssociatedObject(controller, &muteStateKey);
    if (!state) {
        state = [BHTVideoMuteState new];
        objc_setAssociatedObject(controller, &muteStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return state;
}

static void MuteNewImmersiveVideo(T1ImmersiveViewController* controller) {
    UIView* card = [controller getCurrentCardView];
    if (!card) return;

    BHTVideoMuteState* state = VideoMuteState(controller);
    NSInteger index = [controller currentMediaIndexForTransition];
    if (card == state.activeCard && (index == state.mediaIndex || index < 0)) return;

    // Record the selection before changing audio, which may notify the player again.
    state.activeCard = card;
    state.mediaIndex = index;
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
    MuteNewImmersiveVideo(self);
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
