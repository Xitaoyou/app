//
// ProfileMedia.x
// Merge the native Photos and Videos timelines into a single chronological feed.
// Each native controller keeps its own query, cursors and loading lifecycle.
//
// True 2-way streaming merge horizon: never display posts older than the
// lagging stream's loaded frontier until that stream catches up or finishes,
// and always place the bottleneck stream's native bottom cursor at the tail.
//

#import "HookHelpers.h"
#import "Archive/NFBDriveArchive.h"
#include <limits.h>

static const void* NativeMediaPairKey = &NativeMediaPairKey;
static const void* NativeMediaFactoryKey = &NativeMediaFactoryKey;
static const void* NativeMediaOptionsKey = &NativeMediaOptionsKey;
static const void* NativeMediaConfiguredKey = &NativeMediaConfiguredKey;

static id MediaValue(id object, SEL selector) {
    if (!object || ![object respondsToSelector:selector]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(object, selector);
}

static void MediaSetValue(id object, SEL selector, id value) {
    if (object && [object respondsToSelector:selector]) {
        ((void (*)(id, SEL, id))objc_msgSend)(object, selector, value);
    }
}

static unsigned long long NativeMediaStatusID(id item) {
    id model = unwrapDataViewItem(item);
    unsigned long long value = 0;
    if ([model respondsToSelector:@selector(statusID)]) {
        value = ((unsigned long long (*)(id, SEL))objc_msgSend)(model, @selector(statusID));
    }
    if (!value) {
        id status = MediaValue(model, @selector(status));
        if ([status respondsToSelector:@selector(statusID)]) {
            value = ((unsigned long long (*)(id, SEL))objc_msgSend)(status, @selector(statusID));
        }
    }
    return value;
}

static BOOL NativeMediaIsCursorItem(id item) {
    id model = unwrapDataViewItem(item);
    Class cursor = objc_getClass("URTTimelineCursorViewModel");
    Class error = objc_getClass("URTTimelineCursorErrorViewModel");
    return (cursor && [model isKindOfClass:cursor]) || (error && [model isKindOfClass:error]);
}

static BOOL NativeMediaIsErrorCursorItem(id item) {
    id model = unwrapDataViewItem(item);
    Class error = objc_getClass("URTTimelineCursorErrorViewModel");
    return error && [model isKindOfClass:error];
}

static BOOL NativeMediaIsRetweet(id item) {
    id model = unwrapDataViewItem(item);
    if ([model respondsToSelector:@selector(isRetweet)] &&
        ((BOOL (*)(id, SEL))objc_msgSend)(model, @selector(isRetweet))) {
        return YES;
    }
    id status = MediaValue(model, @selector(status));
    if (!status) {
        Class statusItemClass = objc_getClass("URTTimelineStatusItemViewModel");
        if (statusItemClass && [model isKindOfClass:statusItemClass]) {
            Ivar statusIvar = class_getInstanceVariable(statusItemClass, "status");
            if (statusIvar) status = object_getIvar(model, statusIvar);
        }
    }
    return [status respondsToSelector:@selector(isRetweet)] &&
           ((BOOL (*)(id, SEL))objc_msgSend)(status, @selector(isRetweet));
}

static BOOL NativeMediaIsEmptyMessage(id item) {
    id model = unwrapDataViewItem(item);
    Class msgClass = objc_getClass("URTTimelineMessageItemViewModel");
    return msgClass && [model isKindOfClass:msgClass];
}

static BOOL NativeMediaIsTopCursor(id item, NSUInteger position, NSUInteger firstPostPos) {
    id model = unwrapDataViewItem(item);
    id rawEntryID = MediaValue(model, @selector(entryID));
    if ([rawEntryID isKindOfClass:[NSString class]]) {
        NSString* entryID = [(NSString*)rawEntryID lowercaseString];
        if ([entryID containsString:@"top"]) return YES;
        if ([entryID containsString:@"bottom"]) return NO;
    }
    return firstPostPos != NSNotFound && position < firstPostPos;
}

static NSUInteger NativeMediaAttachmentCount(id item) {
    id model = unwrapDataViewItem(item);
    id entities = MediaValue(model, @selector(entities));
    Class statusItemClass = objc_getClass("URTTimelineStatusItemViewModel");
    if (!entities && statusItemClass && [model isKindOfClass:statusItemClass]) {
        // X 12.42.1's statusID getter forwards to the Objective-C status in this ivar.
        Ivar statusIvar = class_getInstanceVariable(statusItemClass, "status");
        if (statusIvar) entities = MediaValue(object_getIvar(model, statusIvar), @selector(entities));
    }
    id media = MediaValue(entities, @selector(media));
    return [media isKindOfClass:NSArray.class] ? [media count] : 0;
}

static BOOL NativeMediaIsLoading(UIViewController* controller) {
    for (NSString* name in @[@"isLoadingBottom", @"isLoadingTop"]) {
        SEL selector = NSSelectorFromString(name);
        if ([controller respondsToSelector:selector] &&
            ((BOOL (*)(id, SEL))objc_msgSend)(controller, selector)) return YES;
    }
    return NO;
}

static UIScrollView* NativeMediaScrollView(UIViewController* controller) {
    for (NSString* name in @[@"tfn_contentScrollView", @"tableViewIfLoaded", @"collectionViewIfLoaded"]) {
        id view = MediaValue(controller, NSSelectorFromString(name));
        if ([view isKindOfClass:[UIScrollView class]]) return view;
    }
    return nil;
}

@interface NFBProfileMediaRow : NSObject
@property (nonatomic, strong) id item;
@property (nonatomic) unsigned long long order;
@property (nonatomic) NSUInteger source;
@property (nonatomic) NSUInteger position;
@property (nonatomic) BOOL pinned;
@end
@implementation NFBProfileMediaRow
@end

@interface NFBProfileMediaSource : NSObject
@property (nonatomic, copy) NSArray* sections;
@property (nonatomic, copy) NSArray* pageSignature;
@property (nonatomic, copy) NSArray* postSignature;
@property (nonatomic, copy) NSArray* loadingBaselineSignature;
@property (nonatomic) unsigned long long oldestPost;
@property (nonatomic) BOOL hasSections;
@property (nonatomic) BOOL hasBottomCursor;
@property (nonatomic) BOOL hasErrorCursor;
@property (nonatomic) BOOL exhausted;
@property (nonatomic) BOOL sawLoading;
@property (nonatomic) NSUInteger attempts;
@property (nonatomic) NSUInteger emptyLoadCycles;
@property (nonatomic) NSUInteger displayDepth;
@property (nonatomic) NSTimeInterval nextAttempt;
@property (nonatomic) NSTimeInterval nextExhaustedProbe;
- (void)captureSections:(NSArray*)sections;
- (BOOL)isDoneWithController:(UIViewController*)controller;
@end

@implementation NFBProfileMediaSource
- (void)captureSections:(NSArray*)sections {
    self.sections = sections;
    NSMutableArray* signature = [NSMutableArray array];
    NSMutableArray* allPostKeys = [NSMutableArray array];
    NSMutableArray* items = [NSMutableArray array];
    for (id section in sections) {
        if ([section isKindOfClass:NSArray.class]) [items addObjectsFromArray:section];
    }
    NSUInteger firstPostPos = NSNotFound;
    for (NSUInteger i = 0; i < items.count; i++) {
        if (NativeMediaStatusID(items[i]) > 0) {
            firstPostPos = i;
            break;
        }
    }
    NSMutableArray<NSNumber*>* frontierPostIDs = [NSMutableArray array];
    BOOL foundBottomCursor = NO;
    BOOL foundErrorCursor = NO;
    BOOL foundEmptyMessage = NO;
    for (NSUInteger i = 0; i < items.count; i++) {
        id item = items[i];
        unsigned long long post = NativeMediaStatusID(item);
        if (post) {
            [allPostKeys addObject:@(post)];
            [signature addObject:@(post)];
            if (!NativeMediaIsRetweet(item)) [frontierPostIDs addObject:@(post)];
        } else if (NativeMediaIsCursorItem(item)) {
            if (!NativeMediaIsTopCursor(item, i, firstPostPos)) {
                foundBottomCursor = YES;
                if (NativeMediaIsErrorCursorItem(item)) foundErrorCursor = YES;
            }
            id model = unwrapDataViewItem(item);
            id cursorIdentity = MediaValue(model, @selector(entryID)) ?: NSStringFromClass([model class]);
            [signature addObject:cursorIdentity ?: @"cursor"];
        } else if (NativeMediaIsEmptyMessage(item)) {
            foundEmptyMessage = YES;
            id model = unwrapDataViewItem(item);
            [signature addObject:MediaValue(model, @selector(entryID)) ?: NSStringFromClass([model class]) ?: @"empty"];
        } else {
            id model = unwrapDataViewItem(item);
            [signature addObject:MediaValue(model, @selector(entryID)) ?: NSStringFromClass([model class]) ?: @"row"];
        }
    }
    // Exclude an out-of-order pinned tweet at index 0 and use the tail frontier
    // (last 2 non-retweet posts) so middle out-of-order posts never poison oldestPost.
    NSUInteger startIdx = (frontierPostIDs.count >= 2 &&
                           frontierPostIDs[0].unsignedLongLongValue < frontierPostIDs[1].unsignedLongLongValue) ? 1 : 0;
    unsigned long long oldest = 0;
    if (startIdx < frontierPostIDs.count) {
        NSUInteger tailStart = frontierPostIDs.count >= startIdx + 2 ? frontierPostIDs.count - 2 : startIdx;
        for (NSUInteger i = tailStart; i < frontierPostIDs.count; i++) {
            unsigned long long post = frontierPostIDs[i].unsignedLongLongValue;
            if (!oldest || post < oldest) oldest = post;
        }
    } else if (firstPostPos != NSNotFound) {
        oldest = NativeMediaStatusID(items[firstPostPos]);
    }
    self.oldestPost = oldest;
    self.hasBottomCursor = foundBottomCursor;
    self.hasErrorCursor = foundErrorCursor;
    if (oldest > 0 || foundBottomCursor || foundEmptyMessage) self.hasSections = YES;
    if (![self.postSignature isEqualToArray:allPostKeys]) {
        self.postSignature = allPostKeys;
        self.attempts = 0;
        self.emptyLoadCycles = 0;
        self.exhausted = NO;
        self.sawLoading = NO;
        self.loadingBaselineSignature = nil;
    }
    self.pageSignature = signature;
    if (foundErrorCursor) self.exhausted = NO;
}

- (BOOL)isDoneWithController:(UIViewController*)controller {
    if (self.hasErrorCursor) return NO;
    if (self.exhausted) return YES;
    return self.hasSections && !self.hasBottomCursor && !NativeMediaIsLoading(controller);
}
@end

@interface NFBProfileMediaPair : NSObject
@property (nonatomic, weak) UIViewController* photos;
@property (nonatomic, weak) UIViewController* videos;
@property (nonatomic, strong) NFBProfileMediaSource* photoState;
@property (nonatomic, strong) NFBProfileMediaSource* videoState;
@property (nonatomic, weak) UIViewController* pagingSource;
@property (nonatomic) BOOL visible;
@property (nonatomic) BOOL publishing;
@property (nonatomic) BOOL publishPending;
@property (nonatomic) BOOL pagingPending;
@property (nonatomic) BOOL checkedVideoInitialLoad;
@property (nonatomic) NSUInteger lastPublishedDoneMask;
@property (nonatomic) NSTimeInterval lastRefresh;
- (NSArray*)mergedSections;
- (void)schedulePublish;
- (void)schedulePagingAfter:(NSTimeInterval)delay;
- (void)advanceVisibleFrontiers;
- (NFBProfileMediaSource*)stateForController:(id)controller;
- (void)refreshVideos:(id)sender;
@end

// Use the source's native adapter, especially for cursor rows: its
// adapterWasUsedByURTViewController: binding must continue to target that
// source's loader, not the other media query.
static id NativeMediaWrappedItem(id item, UIViewController* source,
                                 NSUInteger sourceIndex, NSUInteger position,
                                 UIViewController* presentation) {
    id model = unwrapDataViewItem(item);
    Class wrapperClass = objc_getClass("TFNDataViewItem");
    if (!wrapperClass) return item;
    id wrapper = ((id (*)(id, SEL, id))objc_msgSend)(
        [wrapperClass alloc], @selector(initWithItem:), model);
    if (!wrapper) return item;

    BOOL nativeWrapper = [item isKindOfClass:wrapperClass];
    id adapter = nativeWrapper ? MediaValue(item, @selector(dataViewAdapter)) : nil;
    SEL adapterSelector = @selector(registeredDataViewAdapterForItem:);
    if (!adapter && [source respondsToSelector:adapterSelector]) {
        adapter = ((id (*)(id, SEL, id))objc_msgSend)(source, adapterSelector, model);
    }
    // Both native queries produce URTTimelineStatusItemViewModel. The Videos
    // controller registers ProfileVideoTableAdapter for that same model, which
    // renders the compact video list. Resolve the Photos controller's standard
    // tweet adapter for video posts; cursors keep their source-bound adapter.
    Class statusClass = objc_getClass("URTTimelineStatusItemViewModel");
    Class coreAdapterClass = objc_getClass("T1TwitterCoreStatusViewModelAdapter");
    Class postAdapterClass = objc_getClass("T1StatusTableRowAdapter");
    BOOL statusLike = (statusClass && [model isKindOfClass:statusClass]) ||
                      (coreAdapterClass && [model isKindOfClass:coreAdapterClass]) ||
                      (!NativeMediaIsCursorItem(item) && NativeMediaStatusID(item) > 0);
    if (sourceIndex == 1 && statusLike &&
        postAdapterClass && [presentation respondsToSelector:adapterSelector]) {
        id postAdapter = ((id (*)(id, SEL, id))objc_msgSend)(
            presentation, adapterSelector, model);
        if ([postAdapter isKindOfClass:postAdapterClass]) adapter = postAdapter;
    }
    MediaSetValue(wrapper, @selector(setDataViewAdapter:), adapter);
    if (nativeWrapper) {
        MediaSetValue(wrapper, @selector(setSectionController:),
                      MediaValue(item, @selector(sectionController)));
    }

    id options = nativeWrapper ? MediaValue(item, @selector(options)) : nil;
    if (options) objc_setAssociatedObject(wrapper, NativeMediaOptionsKey, options,
                                          OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    unsigned long long statusID = NativeMediaStatusID(item);
    id nativeID = (nativeWrapper ? MediaValue(item, @selector(objectIdentifier)) : nil) ?:
                  MediaValue(model, @selector(entryID));
    NSString* identifier = statusID
        ? [NSString stringWithFormat:@"nfb.media.post.%llu", statusID]
        : [NSString stringWithFormat:@"nfb.media.row.%lu.%@", (unsigned long)sourceIndex,
              nativeID ?: [NSString stringWithFormat:@"%p.%lu", model, (unsigned long)position]];
    MediaSetValue(wrapper, @selector(setObjectIdentifier:), identifier);
    return wrapper;
}

@implementation NFBProfileMediaPair

- (NFBProfileMediaSource*)stateForController:(id)controller {
    return controller == self.photos ? self.photoState : self.videoState;
}

- (NSUInteger)currentDoneMask {
    BOOL pDone = [self.photoState isDoneWithController:self.photos];
    BOOL vDone = !self.videos || [self.videoState isDoneWithController:self.videos];
    BOOL pReady = self.photoState.hasSections;
    BOOL vReady = !self.videos || self.videoState.hasSections;
    return (pDone ? 1 : 0) | (vDone ? 2 : 0) | (pReady ? 4 : 0) | (vReady ? 8 : 0);
}

- (NSUInteger)bottleneckSourceForHorizon:(unsigned long long*)outHorizon {
    BOOL photoHasPosts = self.photoState.oldestPost > 0;
    BOOL videoHasPosts = self.videoState.oldestPost > 0;
    BOOL pDone = [self.photoState isDoneWithController:self.photos];
    BOOL vDone = !self.videos || [self.videoState isDoneWithController:self.videos];
    BOOL photoReady = self.photoState.hasSections || pDone;
    BOOL videoReady = !self.videos || self.videoState.hasSections || vDone;

    if (!photoReady && !videoReady) {
        if (outHorizon) *outHorizon = ULLONG_MAX;
        return 0;
    }
    if (photoReady && !videoReady) {
        if (outHorizon) *outHorizon = ULLONG_MAX;
        return 1;
    }
    if (!photoReady && videoReady) {
        if (outHorizon) *outHorizon = ULLONG_MAX;
        return 0;
    }

    if (photoHasPosts && videoHasPosts) {
        if (!pDone && !vDone) {
            if (outHorizon) *outHorizon = MAX(self.photoState.oldestPost, self.videoState.oldestPost);
            return self.photoState.oldestPost >= self.videoState.oldestPost ? 0 : 1;
        }
        if (!pDone && vDone) {
            if (outHorizon) *outHorizon = self.photoState.oldestPost;
            return 0;
        }
        if (pDone && !vDone) {
            if (outHorizon) *outHorizon = self.videoState.oldestPost;
            return 1;
        }
        if (outHorizon) *outHorizon = 0;
        return NSNotFound;
    }
    if (photoHasPosts && !videoHasPosts) {
        if (!vDone) {
            if (outHorizon) *outHorizon = ULLONG_MAX;
            return 1;
        }
        if (outHorizon) *outHorizon = 0;
        return pDone ? NSNotFound : 0;
    }
    if (!photoHasPosts && videoHasPosts) {
        if (!pDone) {
            if (outHorizon) *outHorizon = ULLONG_MAX;
            return 0;
        }
        if (outHorizon) *outHorizon = 0;
        return vDone ? NSNotFound : 1;
    }
    if (outHorizon) *outHorizon = 0;
    if (!pDone) return 0;
    if (!vDone) return 1;
    return NSNotFound;
}

- (NSArray*)mergedSections {
    NSMutableArray<NFBProfileMediaRow*>* contentRows = [NSMutableArray array];
    NSMutableDictionary<NSNumber*, NFBProfileMediaRow*>* posts = [NSMutableDictionary dictionary];
    NSMutableArray* photoTopCursors = [NSMutableArray array];
    NSMutableArray* photoBottomCursors = [NSMutableArray array];
    NSMutableArray* videoBottomCursors = [NSMutableArray array];
    BOOL anyPosts = (self.photoState.oldestPost > 0) || (self.videoState.oldestPost > 0);

    NSArray* sources = @[self.photoState.sections ?: @[], self.videoState.sections ?: @[]];
    NSArray* controllers = @[self.photos ?: (id)[NSNull null],
                             self.videos ?: (id)[NSNull null]];

    for (NSUInteger sourceIndex = 0; sourceIndex < sources.count; sourceIndex++) {
        UIViewController* controller = controllers[sourceIndex];
        if ((id)controller == [NSNull null]) continue;
        NSArray* sections = sources[sourceIndex];
        NSMutableArray* sourceItems = [NSMutableArray array];
        for (id section in sections) {
            if ([section isKindOfClass:[NSArray class]]) [sourceItems addObjectsFromArray:section];
        }
        NSUInteger firstPostPos = NSNotFound;
        NSUInteger firstNonRetweetPos = NSNotFound;
        NSUInteger secondNonRetweetPos = NSNotFound;
        for (NSUInteger i = 0; i < sourceItems.count; i++) {
            id item = sourceItems[i];
            if (NativeMediaStatusID(item) > 0) {
                if (firstPostPos == NSNotFound) firstPostPos = i;
                if (!NativeMediaIsRetweet(item)) {
                    if (firstNonRetweetPos == NSNotFound) firstNonRetweetPos = i;
                    else if (secondNonRetweetPos == NSNotFound) secondNonRetweetPos = i;
                }
            }
        }
        BOOL firstIsPinned = (firstNonRetweetPos != NSNotFound && secondNonRetweetPos != NSNotFound &&
                              NativeMediaStatusID(sourceItems[firstNonRetweetPos]) <
                              NativeMediaStatusID(sourceItems[secondNonRetweetPos]));
        unsigned long long previousPost = ULLONG_MAX;
        for (NSUInteger position = 0; position < sourceItems.count; position++) {
            id item = sourceItems[position];
            if (NativeMediaIsCursorItem(item)) {
                BOOL isTop = NativeMediaIsTopCursor(item, position, firstPostPos);
                id wrapped = NativeMediaWrappedItem(item, controller, sourceIndex, position, self.photos);
                if (sourceIndex == 0) {
                    if (isTop) [photoTopCursors addObject:wrapped];
                    else [photoBottomCursors addObject:wrapped];
                } else if (!isTop) {
                    // Keep Videos' native bottom cursor (bound to Videos' loader) so it
                    // can be placed at the tail whenever Videos is the bottleneck.
                    [videoBottomCursors addObject:wrapped];
                }
                continue;
            }
            if (anyPosts && NativeMediaIsEmptyMessage(item)) continue;

            unsigned long long statusID = NativeMediaStatusID(item);
            BOOL isPinned = (firstIsPinned && position == firstNonRetweetPos);
            BOOL isRetweet = (statusID > 0 && NativeMediaIsRetweet(item));
            NFBProfileMediaRow* duplicate = nil;
            if (statusID) {
                if (!isPinned && !isRetweet) previousPost = statusID;
                duplicate = posts[@(statusID)];
                if (duplicate) {
                    if (isPinned) duplicate.pinned = YES;
                    // Keep the more complete model if hydration returned fewer attachments in one feed.
                    if (NativeMediaAttachmentCount(item) <=
                        NativeMediaAttachmentCount(duplicate.item)) continue;
                }
            }
            NFBProfileMediaRow* row = duplicate ?: [NFBProfileMediaRow new];
            row.item = NativeMediaWrappedItem(item, controller, sourceIndex, position, self.photos);
            if (isPinned) row.pinned = YES;
            row.order = (statusID > 0 && !isRetweet) ? statusID :
                (previousPost == ULLONG_MAX ? ULLONG_MAX : previousPost - 1);
            row.source = sourceIndex;
            row.position = position;
            if (duplicate) continue;
            if (statusID) posts[@(statusID)] = row;
            [contentRows addObject:row];
        }
    }
    if (contentRows.count == 0 && photoTopCursors.count == 0 &&
        photoBottomCursors.count == 0 && videoBottomCursors.count == 0) {
        return self.photoState.sections ?: @[];
    }
    [contentRows sortUsingComparator:^NSComparisonResult(id left, id right) {
        NFBProfileMediaRow* a = left;
        NFBProfileMediaRow* b = right;
        if (a.pinned != b.pinned) return a.pinned ? NSOrderedAscending : NSOrderedDescending;
        if (a.order != b.order) return a.order > b.order ? NSOrderedAscending : NSOrderedDescending;
        if (a.source != b.source) return a.source < b.source ? NSOrderedAscending : NSOrderedDescending;
        if (a.position == b.position) return NSOrderedSame;
        return a.position < b.position ? NSOrderedAscending : NSOrderedDescending;
    }];

    unsigned long long safeHorizon = 0;
    NSUInteger bottleneckSource = [self bottleneckSourceForHorizon:&safeHorizon];
    self.lastPublishedDoneMask = [self currentDoneMask];

    NSMutableArray* items = [NSMutableArray arrayWithCapacity:contentRows.count + 4];
    [items addObjectsFromArray:photoTopCursors];
    if (safeHorizon != ULLONG_MAX) {
        for (NFBProfileMediaRow* row in contentRows) {
            if (!row.pinned && safeHorizon > 0 && row.order < safeHorizon) continue;
            [items addObject:row.item];
        }
    }
    if (bottleneckSource == 0) {
        [items addObjectsFromArray:photoBottomCursors];
    } else if (bottleneckSource == 1) {
        [items addObjectsFromArray:videoBottomCursors];
    }
    return @[[items copy]];
}

- (void)schedulePublish {
    if (self.publishPending) return;
    self.publishPending = YES;
    __weak NFBProfileMediaPair* weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        NFBProfileMediaPair* pair = weakSelf;
        if (!pair) return;
        pair.publishPending = NO;
        UIViewController* photos = pair.photos;
        SEL setter = @selector(setSections:restoreScrollPosition:);
        if (!photos || ![photos respondsToSelector:setter]) return;
        NSArray* merged = [pair mergedSections];
        pair.publishing = YES;
        @try {
            ((void (*)(id, SEL, id, BOOL))objc_msgSend)(photos, setter, merged, YES);
        } @finally {
            pair.publishing = NO;
        }
        [pair schedulePagingAfter:0];
    });
}

- (void)schedulePagingAfter:(NSTimeInterval)delay {
    if (!self.visible || self.pagingPending || self.pagingSource) return;
    self.pagingPending = YES;
    __weak NFBProfileMediaPair* weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        NFBProfileMediaPair* pair = weakSelf;
        if (!pair) return;
        pair.pagingPending = NO;
        [pair advanceVisibleFrontiers];
    });
}

- (void)advanceVisibleFrontiers {
    UIViewController* photos = self.photos;
    if (!self.visible || !photos.viewIfLoaded.window ||
        UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    UIScrollView* presentation = NativeMediaScrollView(photos);
    if (!presentation) return;

    NSArray* sections = MediaValue(photos, @selector(sections));
    NSIndexPath* lastVisible = nil;
    NSArray<NSIndexPath*>* visiblePaths = nil;
    if ([presentation isKindOfClass:[UITableView class]]) {
        visiblePaths = [(UITableView*)presentation indexPathsForVisibleRows];
    } else if ([presentation isKindOfClass:[UICollectionView class]]) {
        visiblePaths = [(UICollectionView*)presentation indexPathsForVisibleItems];
    }
    for (NSIndexPath* visibleRow in visiblePaths) {
        if (!lastVisible || [lastVisible compare:visibleRow] == NSOrderedAscending) lastVisible = visibleRow;
    }
    unsigned long long prefetchedThrough = 0;
    if (lastVisible && lastVisible.section < (NSInteger)sections.count) {
        NSArray* rows = sections[lastVisible.section];
        if ([rows isKindOfClass:NSArray.class] && rows.count > 0) {
            NSInteger limit = MIN(lastVisible.row + 5, (NSInteger)rows.count - 1);
            for (NSInteger row = limit; row >= 0 && !prefetchedThrough; row--) {
                prefetchedThrough = NativeMediaStatusID(rows[row]);
            }
        }
    }

    UIEdgeInsets inset = presentation.adjustedContentInset;
    CGFloat remaining = presentation.contentSize.height + inset.bottom -
                        (presentation.contentOffset.y + presentation.bounds.size.height);
    BOOL nearEnd = remaining <= MAX(presentation.bounds.size.height, 400.0);

    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    NSTimeInterval wakeAt = 0;
    UIViewController* videos = self.videos;
    NSArray* controllers = videos ? @[photos, videos] : @[photos];

    // Track real loading transitions (isLoading: YES -> NO) before the viewport
    // gate so delayed finishes always trigger a re-publish without deadlock.
    for (UIViewController* controller in controllers) {
        NFBProfileMediaSource* state = [self stateForController:controller];
        if (NativeMediaIsLoading(controller)) {
            if (!state.sawLoading) {
                state.sawLoading = YES;
                state.loadingBaselineSignature = state.postSignature;
            }
        } else if (state.sawLoading) {
            state.sawLoading = NO;
            if (!state.hasErrorCursor &&
                (state.postSignature == state.loadingBaselineSignature ||
                 [state.postSignature isEqualToArray:state.loadingBaselineSignature])) {
                state.emptyLoadCycles++;
            }
            state.loadingBaselineSignature = nil;
        }
    }
    if ([self currentDoneMask] != self.lastPublishedDoneMask) {
        [self schedulePublish];
    }

    for (NSUInteger idx = 0; idx < controllers.count; idx++) {
        UIViewController* controller = controllers[idx];
        NFBProfileMediaSource* state = [self stateForController:controller];
        BOOL waitingInitial = !state.hasSections;
        BOOL reachedFrontier = waitingInitial || !state.oldestPost ||
            (prefetchedThrough && prefetchedThrough <= state.oldestPost);
        // Never paginate or accumulate stall attempts while the user is still at the top.
        if (!nearEnd && !reachedFrontier) continue;

        BOOL silentExhaustedProbe = NO;
        if ([state isDoneWithController:controller]) {
            if (state.exhausted && state.hasBottomCursor && !state.hasErrorCursor &&
                nearEnd && now >= state.nextExhaustedProbe) {
                silentExhaustedProbe = YES;
                state.nextExhaustedProbe = now + 8.0;
            } else {
                continue;
            }
        }

        if (state.hasErrorCursor) continue;

        // Do not burn retry attempts while a request is already in flight.
        if (NativeMediaIsLoading(controller)) {
            NSTimeInterval retryAt = now + 0.8;
            if (!wakeAt || retryAt < wakeAt) wakeAt = retryAt;
            continue;
        }

        NSUInteger maxIdleAttempts = state.hasBottomCursor ? 12 : (state.hasSections ? 4 : 6);
        if (!silentExhaustedProbe &&
            (state.emptyLoadCycles >= 2 || state.attempts >= maxIdleAttempts)) {
            state.exhausted = YES;
            [self schedulePublish];
            continue;
        }

        UIScrollView* scrollView = NativeMediaScrollView(controller);
        SEL scroll = @selector(scrollViewDidScroll:);
        if (!scrollView || ![controller respondsToSelector:scroll]) continue;

        if (silentExhaustedProbe || now >= state.nextAttempt) {
            if (!silentExhaustedProbe) {
                state.attempts++;
                state.nextAttempt = now + 1.2;
            }
            if (!state.hasSections) {
                self.pagingSource = controller;
                @try {
                    if ([controller respondsToSelector:@selector(loadTop:)]) {
                        ((void (*)(id, SEL, id))objc_msgSend)(controller, @selector(loadTop:), nil);
                    }
                } @finally {
                    self.pagingSource = nil;
                }
            } else {
                if (controller == videos) {
                    if (!CGRectIsEmpty(photos.view.bounds)) videos.view.frame = photos.view.bounds;
                    [photos.view sendSubviewToBack:videos.view];
                    [videos.view layoutIfNeeded];
                    [scrollView layoutIfNeeded];
                    UIEdgeInsets vInset = scrollView.adjustedContentInset;
                    CGFloat minY = -vInset.top;
                    CGFloat bottom = MAX(minY, ceil(scrollView.contentSize.height -
                                                    scrollView.bounds.size.height + vInset.bottom));
                    if (bottom > minY + 1.0 && fabs(scrollView.contentOffset.y - bottom) <= 0.5) {
                        [scrollView setContentOffset:CGPointMake(scrollView.contentOffset.x, bottom - 2.0) animated:NO];
                        [scrollView layoutIfNeeded];
                        [scrollView setContentOffset:CGPointMake(scrollView.contentOffset.x, bottom) animated:NO];
                        [scrollView layoutIfNeeded];
                    } else if (fabs(scrollView.contentOffset.y - bottom) > 0.5) {
                        [scrollView setContentOffset:CGPointMake(scrollView.contentOffset.x, bottom) animated:NO];
                        [scrollView layoutIfNeeded];
                    }
                }
                self.pagingSource = controller;
                @try {
                    // X retains its own cursor, loading-state and retry checks.
                    ((void (*)(id, SEL, id))objc_msgSend)(controller, scroll, scrollView);
                    if (!NativeMediaIsLoading(controller) &&
                        [controller respondsToSelector:@selector(loadBottom:)]) {
                        ((void (*)(id, SEL, id))objc_msgSend)(controller, @selector(loadBottom:), nil);
                    }
                } @finally {
                    self.pagingSource = nil;
                }
            }
            if (NativeMediaIsLoading(controller) && !state.sawLoading) {
                state.sawLoading = YES;
                state.loadingBaselineSignature = state.postSignature;
            }
        }
        if (!silentExhaustedProbe) {
            if (NativeMediaIsLoading(controller)) {
                NSTimeInterval retryAt = now + 0.8;
                if (!wakeAt || retryAt < wakeAt) wakeAt = retryAt;
            } else if (state.attempts <= maxIdleAttempts && (!wakeAt || state.nextAttempt < wakeAt)) {
                wakeAt = state.nextAttempt;
            }
        }
    }
    if (wakeAt) [self schedulePagingAfter:MAX(0.1, wakeAt - now)];
}

- (void)refreshVideos:(id)sender {
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now - self.lastRefresh < 0.25) return;
    self.lastRefresh = now;
    self.photoState.attempts = 0;
    self.photoState.emptyLoadCycles = 0;
    self.photoState.exhausted = NO;
    self.photoState.sawLoading = NO;
    self.photoState.loadingBaselineSignature = nil;
    self.videoState.attempts = 0;
    self.videoState.emptyLoadCycles = 0;
    self.videoState.exhausted = NO;
    self.videoState.sawLoading = NO;
    self.videoState.loadingBaselineSignature = nil;
    id videos = self.videos;
    SEL loadingSelector = @selector(isLoadingTop);
    if ([videos respondsToSelector:loadingSelector] &&
        ((BOOL (*)(id, SEL))objc_msgSend)(videos, loadingSelector)) return;
    SEL loadSelector = @selector(loadTop:);
    if ([videos respondsToSelector:loadSelector]) {
        ((void (*)(id, SEL, id))objc_msgSend)(videos, loadSelector, sender);
    }
    [self schedulePagingAfter:0];
}
@end

// nil means this is not one of the two native Media sources. Native input
// sections are retained separately from the visible merged presentation.
NSArray* BHProfileMediaNativeSections(id controller, NSArray* sections) {
    NFBArchiveCaptureSections(controller, sections);
    NFBProfileMediaPair* pair = objc_getAssociatedObject(controller, NativeMediaPairKey);
    if (!pair) return nil;
    NFBProfileMediaSource* state = [pair stateForController:controller];
    if ((controller == pair.photos && pair.publishing) || state.displayDepth > 0) {
        return sections ?: @[];
    }
    [state captureSections:sections ?: @[]];
    if (state.hasSections && !state.hasBottomCursor) {
        __weak NFBProfileMediaPair* weakPair = pair;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            NFBProfileMediaPair* current = weakPair;
            if (current && !NativeMediaIsLoading(controller)) [current schedulePublish];
        });
    }
    [pair schedulePagingAfter:0];
    if (controller == pair.photos) {
        return [pair mergedSections];
    }
    [pair schedulePublish];
    return sections ?: @[];
}

void BHProfileMediaWillApplySections(id controller) {
    NFBProfileMediaPair* pair = objc_getAssociatedObject(controller, NativeMediaPairKey);
    NFBProfileMediaSource* state = [pair stateForController:controller];
    if (state) state.displayDepth++;
}

void BHProfileMediaDidApplySections(id controller) {
    NFBProfileMediaPair* pair = objc_getAssociatedObject(controller, NativeMediaPairKey);
    NFBProfileMediaSource* state = [pair stateForController:controller];
    if (state.displayDepth > 0) state.displayDepth--;
}

id BHProfileMediaReconfigureIdentifiers(NSArray* sections, id nativeIdentifiers) {
    if (!nativeIdentifiers) return nil;
    NSMutableArray* identifiers = [NSMutableArray array];
    for (NSArray* section in sections) {
        for (id item in section) {
            id identifier = MediaValue(item, @selector(objectIdentifier));
            if (identifier) [identifiers addObject:identifier];
        }
    }
    return [nativeIdentifiers isKindOfClass:[NSSet class]]
               ? (id)[NSSet setWithArray:identifiers] : (id)[identifiers copy];
}

static UIViewController* NativeMediaViewController(id (^photosFactory)(void),
                                                  id (^videosFactory)(void)) {
    UIViewController* photos = photosFactory();
    UIViewController* videos = videosFactory();
    Class dataClass = objc_getClass("T1URTViewController");
    if (!dataClass || ![photos isKindOfClass:dataClass] || ![videos isKindOfClass:dataClass] ||
        photos == videos) return photos;

    NFBProfileMediaPair* pair = [NFBProfileMediaPair new];
    pair.photos = photos;
    pair.videos = videos;
    pair.photoState = [NFBProfileMediaSource new];
    pair.videoState = [NFBProfileMediaSource new];
    [pair.photoState captureSections:MediaValue(photos, @selector(sections))];
    [pair.videoState captureSections:MediaValue(videos, @selector(sections))];
    objc_setAssociatedObject(photos, NativeMediaPairKey, pair, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(videos, NativeMediaPairKey, pair, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    SEL scrollEventsSelector = @selector(setTfn_sendContentScrollEventsToParentViewController:);
    if ([videos respondsToSelector:scrollEventsSelector]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(videos, scrollEventsSelector, NO);
    }
    [photos addChildViewController:videos];
    [photos loadViewIfNeeded];
    [videos loadViewIfNeeded];
    videos.view.frame = photos.view.bounds;
    videos.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    // Keep Videos layout-active (hidden = NO, alpha > 0.01) behind Photos so
    // UITableView lays out cells, computes contentSize and fires willDisplayCell:.
    videos.view.hidden = NO;
    videos.view.alpha = 0.02;
    videos.view.userInteractionEnabled = NO;
    videos.view.accessibilityElementsHidden = YES;
    [photos.view insertSubview:videos.view atIndex:0];
    [videos didMoveToParentViewController:photos];
    [pair schedulePublish];
    return photos;
}

static NSString* ProfileMediaEntryTitle(id entry) {
    id title = MediaValue(entry, @selector(title));
    if (![title isKindOfClass:[NSString class]]) title = MediaValue(entry, @selector(menuTitle));
    return [title isKindOfClass:[NSString class]] ? title : nil;
}

static BOOL ProfileMediaEntryIsSplitMedia(id entry, id photoEntry, id videoEntry) {
    if (entry == photoEntry || entry == videoEntry) return YES;
    NSString* title = [ProfileMediaEntryTitle(entry) lowercaseString];
    return [title isEqualToString:@"photos"] || [title isEqualToString:@"photo"] ||
           [title isEqualToString:@"videos"] || [title isEqualToString:@"video"] ||
           [title isEqualToString:@"media"];
}

static id NativeMediaEntryFactory(id entry) {
    id factory = objc_getAssociatedObject(entry, NativeMediaFactoryKey);
    if (!factory) {
        factory = MediaValue(entry, @selector(viewControllerCreateBlock));
        if (factory) objc_setAssociatedObject(entry, NativeMediaFactoryKey, factory,
                                              OBJC_ASSOCIATION_COPY_NONATOMIC);
    }
    return factory;
}

static T1ProfileContentMainEntry* ProfileMediaEntryForProvider(
    T1ProfileDisplayNormalMainContentProvider* provider) {
    id photoEntry = MediaValue(provider, @selector(photoEntry));
    id videoEntry = MediaValue(provider, @selector(videoEntry));
    if (!photoEntry || !videoEntry ||
        ![photoEntry respondsToSelector:@selector(setViewControllerCreateBlock:)]) return nil;
    if (objc_getAssociatedObject(photoEntry, NativeMediaConfiguredKey)) return photoEntry;
    id (^photosFactory)(void) = NativeMediaEntryFactory(photoEntry);
    id (^videosFactory)(void) = NativeMediaEntryFactory(videoEntry);
    if (!photosFactory || !videosFactory) return nil;
    id (^mediaFactory)(void) = ^{
        return NativeMediaViewController(photosFactory, videosFactory);
    };
    NSString* (^mediaTitle)(void) = ^NSString*{ return @"Media"; };
    MediaSetValue(photoEntry, @selector(setTitle:), @"Media");
    MediaSetValue(photoEntry, @selector(setTitleReturnBlock:), mediaTitle);
    MediaSetValue(photoEntry, @selector(setMenuTitle:), @"Media");
    MediaSetValue(photoEntry, @selector(setViewControllerCreateBlock:), mediaFactory);
    id cached = MediaValue(photoEntry, @selector(cachedViewControllerInstance));
    if (cached && !objc_getAssociatedObject(cached, NativeMediaPairKey) &&
        [photoEntry respondsToSelector:@selector(removeCachedViewControllerIfNeeded)]) {
        ((void (*)(id, SEL))objc_msgSend)(photoEntry, @selector(removeCachedViewControllerIfNeeded));
    }
    objc_setAssociatedObject(photoEntry, NativeMediaConfiguredKey, @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return photoEntry;
}

// The profile controller requires an array of entry groups, not a flat array.
static NSArray* ProfileMediaMergedMainEntries(
    T1ProfileDisplayNormalMainContentProvider* provider, id originalEntries) {
    if (![originalEntries isKindOfClass:[NSArray class]]) return originalEntries;
    for (id group in originalEntries) {
        if (![group isKindOfClass:[NSArray class]]) return originalEntries;
    }
    id mediaEntry = ProfileMediaEntryForProvider(provider);
    if (!mediaEntry) return originalEntries;
    id photoEntry = MediaValue(provider, @selector(photoEntry));
    id videoEntry = MediaValue(provider, @selector(videoEntry));
    NSMutableArray* groups = [NSMutableArray array];
    BOOL insertedMedia = NO;
    for (NSArray* group in originalEntries) {
        NSMutableArray* entries = [NSMutableArray array];
        for (id entry in group) {
            if (ProfileMediaEntryIsSplitMedia(entry, photoEntry, videoEntry)) {
                if (!insertedMedia) { [entries addObject:mediaEntry]; insertedMedia = YES; }
            } else {
                [entries addObject:entry];
            }
        }
        if (entries.count) [groups addObject:[entries copy]];
    }
    if (!insertedMedia) [groups addObject:@[mediaEntry]];
    return [groups copy];
}

%hook T1ProfileDisplayNormalMainContentProvider
- (id)contentMainEntries {
    return ProfileMediaMergedMainEntries(self, %orig);
}
%end

%hook T1ProfileHeaderViewController
- (NSArray*)profileMoreActionsBaseActionItemsWithSender:(id)sender {
    NSArray* original = %orig;
    UIViewController* profile = self;
    Class profileClass = objc_getClass("T1ProfileViewController");
    while (profile && ![profile isKindOfClass:profileClass]) profile = profile.parentViewController;
    id provider = MediaValue(profile, @selector(currentDisplayContentProvider));
    SEL photoFactory = @selector(_generatePhotoViewController);
    SEL videoFactory = @selector(_generateVideoViewController);
    if (![provider respondsToSelector:photoFactory] || ![provider respondsToSelector:videoFactory]) return original;
    id author = MediaValue(MediaValue(MediaValue(profile, @selector(viewModel)), @selector(userDataSource)), @selector(user));
    SEL privacy = @selector(protectedUser);
    if (![author respondsToSelector:privacy] || ((BOOL (*)(id, SEL))objc_msgSend)(author, privacy)) return original;
    __weak UIViewController* presenter = profile;
    __weak id weakProvider = provider;
    TFNActionItem* archive = [%c(TFNActionItem) actionItemWithTitle:@"归档全部媒体到 Google Drive"
        imageName:@"bookmark_stroke" action:^{
            dispatch_async(dispatch_get_main_queue(), ^{
                UIViewController* controller = presenter;
                id current = weakProvider;
                if (!controller || !current ||
                    MediaValue(controller, @selector(currentDisplayContentProvider)) != current) return;
                NFBArchiveProfile(controller, author, ^UIViewController*{
                    return MediaValue(current, photoFactory);
                }, ^UIViewController*{
                    return MediaValue(current, videoFactory);
                });
            });
        }];
    if (!archive) return original;
    return [(original ?: @[]) arrayByAddingObject:archive];
}
%end

%hook TFNDataViewItem
- (id)options {
    id options = objc_getAssociatedObject(self, NativeMediaOptionsKey);
    return options ?: %orig;
}
%end

%hook T1URTViewController
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    NFBProfileMediaPair* pair = objc_getAssociatedObject(self, NativeMediaPairKey);
    if (self != pair.photos) return;
    pair.visible = YES;
    if (!pair.checkedVideoInitialLoad) {
        pair.checkedVideoInitialLoad = YES;
        __weak NFBProfileMediaPair* weakPair = pair;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2),
                       dispatch_get_main_queue(), ^{
            NFBProfileMediaPair* active = weakPair;
            if (!active.visible) {
                active.checkedVideoInitialLoad = NO;
            } else if (!active.videoState.hasSections) {
                [active refreshVideos:nil];
            }
        });
    }
    [pair schedulePagingAfter:0];
}

- (void)viewWillDisappear:(BOOL)animated {
    NFBProfileMediaPair* pair = objc_getAssociatedObject(self, NativeMediaPairKey);
    if (self == pair.photos) pair.visible = NO;
    %orig;
}

- (void)scrollViewDidScroll:(UIScrollView*)scrollView {
    %orig;
    NFBProfileMediaPair* pair = objc_getAssociatedObject(self, NativeMediaPairKey);
    if (self == pair.photos) [pair schedulePagingAfter:0];
}

- (void)scrollViewWillBeginDragging:(UIScrollView*)scrollView {
    %orig;
    NFBProfileMediaPair* pair = objc_getAssociatedObject(self, NativeMediaPairKey);
    if (self != pair.photos) return;
    // Reset attempt counters on user drag, but keep exhausted flags intact
    // so already-released older posts never vanish mid-scroll.
    pair.photoState.attempts = 0;
    pair.videoState.attempts = 0;
}

- (BOOL)isVisible {
    NFBProfileMediaPair* pair = objc_getAssociatedObject(self, NativeMediaPairKey);
    if (pair && (pair.pagingSource == self || (pair.visible && self == pair.videos))) return YES;
    return %orig;
}

- (BOOL)isBottomOfScrollAreaVisible {
    NFBProfileMediaPair* pair = objc_getAssociatedObject(self, NativeMediaPairKey);
    if (pair.pagingSource == self) return YES;
    return %orig;
}
%end

%hook TFNDataViewController
- (void)viewDidLayoutSubviews {
    %orig;
    NFBProfileMediaPair* pair = objc_getAssociatedObject(self, NativeMediaPairKey);
    if (self == pair.photos && pair.videos && !CGRectIsEmpty(self.view.bounds)) {
        pair.videos.view.frame = self.view.bounds;
        [self.view sendSubviewToBack:pair.videos.view];
    }
}
- (void)_tfn_dynamic_didPullToLoadTop:(id)sender {
    NFBProfileMediaPair* pair = objc_getAssociatedObject(self, NativeMediaPairKey);
    if (self == pair.photos) [pair refreshVideos:sender];
    %orig;
}
- (void)loadTop:(id)sender {
    NFBProfileMediaPair* pair = objc_getAssociatedObject(self, NativeMediaPairKey);
    if (self == pair.photos) [pair refreshVideos:sender];
    %orig;
}
%end
