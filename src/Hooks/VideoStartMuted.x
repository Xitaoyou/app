#import "HookHelpers.h"

%group VideoStartMuted
%hook T1ImmersiveFullScreenViewController

- (BOOL)_startsMuted {
    BOOL nativeMuted = %orig;
    if (nativeMuted || ![BHTSettings boolForKey:@"video_start_muted"]) return nativeMuted;

    // The full-screen container uses this value to seed its player and audio session.
    // Let ongoing playback and live broadcasts retain the native audio state.
    return !self.initialBroadcast && !self.initialBroadcastID.length && ![self _isInitialStatusCurrentlyDocked];
}

%end
%end

%ctor {
    Class controller = objc_getClass("T1ImmersiveFullScreenViewController");
    if (class_getInstanceMethod(controller, @selector(_startsMuted)) &&
        class_getInstanceMethod(controller, @selector(initialBroadcast)) &&
        class_getInstanceMethod(controller, @selector(initialBroadcastID)) &&
        class_getInstanceMethod(controller, @selector(_isInitialStatusCurrentlyDocked))) {
        %init(VideoStartMuted);
    }
}
