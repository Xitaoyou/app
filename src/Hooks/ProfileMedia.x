//
// ProfileMedia.x
// Merge the native Photos and Videos timelines. Each native controller keeps
// its own query, cursors and loading lifecycle. Advance each source as the
// visible timeline approaches the oldest post that source has loaded.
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

@interface NFBProfileMediaRow : NSObject
@property (nonatomic, strong) id item;
@property (nonatomic) unsigned long long order;
@property (nonatomic) NSUInteger source;
@property (nonatomic) NSUInteger position;
@property (nonatomic) BOOL isCursor;
@end
@implementation NFBProfileMediaRow
@end

@interface NFBProfileMediaSource : NSObject
@property (nonatomic, copy) NSArray* sections;
@property (nonatomic, copy) NSArray* pageSignature;
@property (nonatomic) unsigned long long oldestPost;
@property (nonatomic) NSUInteger attempts;
@property (nonatomic) NSUInteger displayDepth;
@property (nonatomic) NSTimeInterval nextAttempt;
- (void)captureSections:(NSArray*)sections;
@end

@implementation NFBProfileMediaSource
- (void)captureSections:(NSArray*)sections {
    self.sections = sections;
    NSMutableArray* signature = [NSMutableArray array];
    unsigned long long oldest = 0;
    Class cursorClass = objc_getClass("URTTimelineCursorViewModel");
    Class errorClass = objc_getClass("URTTimelineCursorErrorViewModel");
    for (id section in sections) {
        if (![section isKindOfClass:NSArray.class]) continue;
        for (id item in section) {
            unsigned long long post = NativeMediaStatusID(item);
            if (post) {
                if (!oldest || post < oldest) oldest = post;
                [signature addObject:@(post)];
            } else {
                id model = unwrapDataViewItem(item);
                if ([model isKindOfClass:cursorClass] || [model isKindOfClass:errorClass]) {
                    id cursorIdentity = [model isKindOfClass:errorClass]
                        ? MediaValue(model, @selector(entryID)) : [model description];
                    [signature addObject:cursorIdentity ?: NSStringFromClass([model class])];
                }
            }
        }
    }
    self.oldestPost = oldest;
    if (![self.pageSignature isEqualToArray:signature]) {
        self.pageSignature = signature;
        self.attempts = 0;
    }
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

- (NSArray*)mergedSections {
    NSMutableArray<NFBProfileMediaRow*>* rows = [NSMutableArray array];
    NSMutableDictionary<NSNumber*, NFBProfileMediaRow*>* posts = [NSMutableDictionary dictionary];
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
        unsigned long long previousPost = ULLONG_MAX;
        for (NSUInteger position = 0; position < sourceItems.count; position++) {
            id item = sourceItems[position];
            BOOL isCursor = NativeMediaIsCursorItem(item);
            // Do not bind a Videos pagination adapter to the Photos presentation.
            if (sourceIndex == 1 && isCursor) continue;
            unsigned long long statusID = NativeMediaStatusID(item);
            NFBProfileMediaRow* duplicate = nil;
            if (statusID) {
                previousPost = statusID;
                duplicate = posts[@(statusID)];
                // Both feeds contain native post models. Keep the more complete
                // model if hydration returned fewer attachments in one feed.
                if (duplicate && NativeMediaAttachmentCount(item) <=
                                 NativeMediaAttachmentCount(duplicate.item)) continue;
            }
            NFBProfileMediaRow* row = duplicate ?: [NFBProfileMediaRow new];
            row.item = NativeMediaWrappedItem(item, controller, sourceIndex, position, self.photos);
            row.order = statusID ? statusID :
                (previousPost == ULLONG_MAX ? ULLONG_MAX : previousPost - 1);
            row.source = sourceIndex;
            row.position = position;
            row.isCursor = isCursor;
            if (duplicate) continue;
            if (statusID) posts[@(statusID)] = row;
            [rows addObject:row];
        }
    }
    if (rows.count == 0) return self.photoState.sections ?: @[];
    [rows sortUsingComparator:^NSComparisonResult(id left, id right) {
        NFBProfileMediaRow* a = left;
        NFBProfileMediaRow* b = right;
        if (a.order != b.order) return a.order > b.order ? NSOrderedAscending : NSOrderedDescending;
        if (a.source != b.source) return a.source < b.source ? NSOrderedAscending : NSOrderedDescending;
        if (a.position == b.position) return NSOrderedSame;
        return a.position < b.position ? NSOrderedAscending : NSOrderedDescending;
    }];
    // Always display 100% of loaded posts from both timelines; never hide items.
    // Keep Photos' cursor rows at the bottom so pagination spinners stay at the tail.
    NSMutableArray* items = [NSMutableArray arrayWithCapacity:rows.count];
    NSMutableArray* cursors = [NSMutableArray array];
    for (NFBProfileMediaRow* row in rows) {
        if (row.isCursor) {
            [cursors addObject:row.item];
            continue;
        }
        [items addObject:row.item];
    }
    if (cursors.count) [items addObjectsFromArray:cursors];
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
    id table = MediaValue(photos, @selector(tableViewIfLoaded));
    if (![table isKindOfClass:UITableView.class]) return;

    UITableView* presentation = table;
    NSArray* sections = MediaValue(photos, @selector(sections));
    NSIndexPath* lastVisible = nil;
    for (NSIndexPath* visibleRow in presentation.indexPathsForVisibleRows) {
        if (!lastVisible || [lastVisible compare:visibleRow] == NSOrderedAscending) lastVisible = visibleRow;
    }
    unsigned long long prefetchedThrough = 0;
    if (lastVisible && lastVisible.section < (NSInteger)sections.count) {
        NSArray* rows = sections[lastVisible.section];
        if (![rows isKindOfClass:NSArray.class]) return;
        NSInteger limit = MIN(lastVisible.row + 5, (NSInteger)rows.count - 1);
        for (NSInteger row = limit; row >= 0 && !prefetchedThrough; row--) {
            prefetchedThrough = NativeMediaStatusID(rows[row]);
        }
    }

    UIEdgeInsets inset = presentation.adjustedContentInset;
    CGFloat remaining = presentation.contentSize.height + inset.bottom -
                        (presentation.contentOffset.y + presentation.bounds.size.height);
    BOOL nearEnd = remaining <= presentation.bounds.size.height;
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    NSTimeInterval wakeAt = 0;
    UIViewController* videos = self.videos;
    NSArray* controllers = videos ? @[photos, videos] : @[photos];
    for (UIViewController* controller in controllers) {
        NFBProfileMediaSource* state = [self stateForController:controller];
        if (!state.sections || state.attempts >= 3) continue;
        BOOL reachedFrontier = !state.oldestPost ||
            (prefetchedThrough && prefetchedThrough <= state.oldestPost);
        if (!nearEnd && !reachedFrontier) continue;

        id scrollView = MediaValue(controller, @selector(tfn_contentScrollView)) ?:
                        MediaValue(controller, @selector(tableViewIfLoaded));
        SEL scroll = @selector(scrollViewDidScroll:);
        if (![scrollView isKindOfClass:UIScrollView.class] ||
            ![controller respondsToSelector:scroll]) continue;

        if (now >= state.nextAttempt) {
            state.attempts++;
            state.nextAttempt = now + (state.attempts == 1 ? 2.0 : 5.0);
            self.pagingSource = controller;
            @try {
                // X retains its own cursor, loading-state and retry checks.
                // Supply the bottom-scroll event without moving the visible list.
                ((void (*)(id, SEL, id))objc_msgSend)(controller, scroll, scrollView);
            } @finally {
                self.pagingSource = nil;
            }
        }
        if (state.attempts < 3 && (!wakeAt || state.nextAttempt < wakeAt)) {
            wakeAt = state.nextAttempt;
        }
    }
    if (wakeAt) [self schedulePagingAfter:MAX(0.1, wakeAt - now)];
}

- (void)refreshVideos:(id)sender {
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now - self.lastRefresh < 0.25) return;
    self.lastRefresh = now;
    self.photoState.attempts = 0;
    self.videoState.attempts = 0;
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
            } else if (!active.videoState.pageSignature.count) {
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
    if (pair.photoState.attempts >= 3) pair.photoState.attempts = 0;
    if (pair.videoState.attempts >= 3) pair.videoState.attempts = 0;
}

- (BOOL)isVisible {
    NFBProfileMediaPair* pair = objc_getAssociatedObject(self, NativeMediaPairKey);
    if (pair.pagingSource == self) return YES;
    return %orig;
}

- (BOOL)isBottomOfScrollAreaVisible {
    NFBProfileMediaPair* pair = objc_getAssociatedObject(self, NativeMediaPairKey);
    if (pair.pagingSource == self) return YES;
    return %orig;
}
%end

%hook TFNDataViewController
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
