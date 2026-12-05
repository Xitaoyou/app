//
// ProfileMedia.x
// Merge the native Photos and Videos timelines. Each native controller keeps
// its own query, cursor objects, adapters and loading lifecycle.
//
// The Videos controller is hosted layout-active (alpha = 0.02, behind Photos)
// so UIKit lays out its cells, computes real contentSize, and fires
// willDisplayCell: when the pair drives its bottom pagination and aligns both
// streams to a shared time watermark.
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

static BOOL NativeMediaSectionsHaveCursor(NSArray* sections) {
    for (id section in sections) {
        if (![section isKindOfClass:[NSArray class]]) continue;
        for (id item in section) {
            if (NativeMediaIsCursorItem(item)) return YES;
        }
    }
    return NO;
}

static NSArray<NSString*>* NativeMediaSignature(NSArray* sections) {
    NSMutableArray<NSString*>* sig = [NSMutableArray array];
    for (id section in sections) {
        if (![section isKindOfClass:[NSArray class]]) continue;
        for (id item in section) {
            unsigned long long identifier = NativeMediaStatusID(item);
            if (identifier) {
                [sig addObject:[NSString stringWithFormat:@"s:%llu", identifier]];
            } else if (NativeMediaIsCursorItem(item)) {
                id model = unwrapDataViewItem(item);
                [sig addObject:[NSString stringWithFormat:@"c:%@", [model description] ?: @""]];
            }
        }
    }
    return [sig copy];
}

static unsigned long long NativeMediaMinStatusID(NSArray* sections, NSUInteger* count) {
    unsigned long long minimum = ULLONG_MAX;
    NSUInteger total = 0;
    for (id section in sections) {
        if (![section isKindOfClass:[NSArray class]]) continue;
        for (id item in section) {
            total++;
            unsigned long long identifier = NativeMediaStatusID(item);
            if (identifier && identifier < minimum) minimum = identifier;
        }
    }
    if (count) *count = total;
    return minimum;
}

static UIScrollView* NativeMediaScrollView(UIViewController* controller) {
    for (NSString* name in @[@"tfn_contentScrollView", @"tableViewIfLoaded", @"collectionViewIfLoaded"]) {
        id view = MediaValue(controller, NSSelectorFromString(name));
        if ([view isKindOfClass:[UIScrollView class]]) return view;
    }
    return nil;
}

static BOOL NativeMediaIsLoading(UIViewController* controller) {
    for (NSString* name in @[@"isLoadingBottom", @"isLoadingTop"]) {
        SEL selector = NSSelectorFromString(name);
        if ([controller respondsToSelector:selector] &&
            ((BOOL (*)(id, SEL))objc_msgSend)(controller, selector)) return YES;
    }
    return NO;
}

@interface NFBProfileMediaRow : NSObject
@property (nonatomic, strong) id item;
@property (nonatomic) unsigned long long order;
@property (nonatomic) NSUInteger source;
@property (nonatomic) NSUInteger position;
@property (nonatomic) BOOL isPost;
@property (nonatomic) BOOL isCursor;
@end
@implementation NFBProfileMediaRow
@end

@interface NFBProfileMediaPair : NSObject
@property (nonatomic, weak) UIViewController* photos;
@property (nonatomic, weak) UIViewController* videos;
@property (nonatomic, copy) NSArray* photoSections;
@property (nonatomic, copy) NSArray* videoSections;
@property (nonatomic) BOOL hasPhotoSections;
@property (nonatomic) BOOL hasVideoSections;
@property (nonatomic) BOOL publishing;
@property (nonatomic) BOOL publishPending;
// Only Photos' own presentation is guarded; Videos updates are never dropped.
@property (nonatomic) NSUInteger photosDisplayDepth;
@property (nonatomic) unsigned long long minPhotoID;
@property (nonatomic) unsigned long long minVideoID;
@property (nonatomic, copy) NSArray* lastPhotoSignature;
@property (nonatomic) NSUInteger photoStallCount;
@property (nonatomic) BOOL photoExhausted;
@property (nonatomic, copy) NSArray* lastVideoSignature;
@property (nonatomic) NSUInteger videoStallCount;
@property (nonatomic) BOOL videoExhausted;
@property (nonatomic) NSTimeInterval lastVideoPageTime;
@property (nonatomic) NSTimeInterval lastVideoExhaustedProbe;
@property (nonatomic) BOOL catchUpScheduled;
@property (nonatomic) NSTimeInterval lastRefresh;
- (NSArray*)mergedSections;
- (void)schedulePublish;
- (void)refreshVideos:(id)sender;
- (void)scheduleCatchUpAfter:(NSTimeInterval)delay;
- (void)advanceVideosIfNeeded:(unsigned long long)floorID force:(BOOL)force;
- (void)notePhotosNearBottom;
- (void)resetVideoPaging;
- (void)resetPhotoPaging;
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

- (instancetype)init {
    if ((self = [super init])) {
        _minPhotoID = ULLONG_MAX;
        _minVideoID = ULLONG_MAX;
    }
    return self;
}

- (NSArray*)mergedSections {
    NSMutableArray<NFBProfileMediaRow*>* rows = [NSMutableArray array];
    NSMutableSet<NSNumber*>* seenPosts = [NSMutableSet set];
    NSArray* sources = @[self.photoSections ?: @[], self.videoSections ?: @[]];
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
            // The hidden Videos controller owns its cursors; rendering them in
            // the Photos table would bind loaders to the wrong controller.
            if (sourceIndex == 1 && isCursor) continue;
            unsigned long long statusID = NativeMediaStatusID(item);
            // Preserve every native row, including source-specific media and
            // pagination models. Only a known duplicate post ID is removed.
            if (statusID) {
                previousPost = statusID;
                NSNumber* key = @(statusID);
                if ([seenPosts containsObject:key]) continue;
                [seenPosts addObject:key];
            }
            NFBProfileMediaRow* row = [NFBProfileMediaRow new];
            row.item = NativeMediaWrappedItem(item, controller, sourceIndex, position, self.photos);
            row.order = statusID ? statusID :
                (previousPost == ULLONG_MAX ? ULLONG_MAX : previousPost - 1);
            row.source = sourceIndex;
            row.position = position;
            row.isPost = statusID > 0;
            row.isCursor = isCursor;
            [rows addObject:row];
        }
    }
    if (rows.count == 0) return self.photoSections ?: @[];
    [rows sortUsingComparator:^NSComparisonResult(id left, id right) {
        NFBProfileMediaRow* a = left;
        NFBProfileMediaRow* b = right;
        if (a.order != b.order) return a.order > b.order ? NSOrderedAscending : NSOrderedDescending;
        if (a.source != b.source) return a.source < b.source ? NSOrderedAscending : NSOrderedDescending;
        if (a.position == b.position) return NSOrderedSame;
        return a.position < b.position ? NSOrderedAscending : NSOrderedDescending;
    }];

    // Hold back items deeper than the lagging stream's watermark so neither
    // stream's bottom cursor gets buried mid-list and no time window is skipped.
    BOOL clampToHorizon = self.hasPhotoSections && self.hasVideoSections &&
                          self.minPhotoID < ULLONG_MAX && self.minVideoID < ULLONG_MAX &&
                          !self.photoExhausted && !self.videoExhausted;
    unsigned long long safeHorizon = clampToHorizon ? MAX(self.minPhotoID, self.minVideoID) : 0;

    NSMutableArray* items = [NSMutableArray arrayWithCapacity:rows.count];
    NSMutableArray* cursors = [NSMutableArray array];
    NSUInteger keptPostCount = 0;
    for (NFBProfileMediaRow* row in rows) {
        if (clampToHorizon && row.isCursor) {
            [cursors addObject:row.item];
            continue;
        }
        if (clampToHorizon && row.order < safeHorizon && keptPostCount >= 8) {
            continue;
        }
        [items addObject:row.item];
        if (row.isPost) keptPostCount++;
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
        pair.publishing = YES;
        ((void (*)(id, SEL, id, BOOL))objc_msgSend)(photos, setter, [pair mergedSections], YES);
        pair.publishing = NO;
    });
}

- (void)refreshVideos:(id)sender {
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now - self.lastRefresh < 0.25) return;
    self.lastRefresh = now;
    id videos = self.videos;
    SEL loadingSelector = @selector(isLoadingTop);
    if ([videos respondsToSelector:loadingSelector] &&
        ((BOOL (*)(id, SEL))objc_msgSend)(videos, loadingSelector)) return;
    SEL loadSelector = @selector(loadTop:);
    if ([videos respondsToSelector:loadSelector]) {
        ((void (*)(id, SEL, id))objc_msgSend)(videos, loadSelector, sender);
    }
}

- (void)resetVideoPaging {
    self.videoExhausted = NO;
    self.videoStallCount = 0;
}

- (void)resetPhotoPaging {
    self.photoExhausted = NO;
    self.photoStallCount = 0;
}

- (void)notePhotosNearBottom {
    UIViewController* photos = self.photos;
    if (!photos || !self.hasPhotoSections || self.photoExhausted || NativeMediaIsLoading(photos)) return;

    // If Videos already loaded older posts, nudge Photos to load its next page.
    if (self.hasVideoSections && self.minVideoID < self.minPhotoID) {
        SEL loadBottom = @selector(loadBottom:);
        if ([photos respondsToSelector:loadBottom]) {
            ((void (*)(id, SEL, id))objc_msgSend)(photos, loadBottom, nil);
        }
    }

    if (!NativeMediaSectionsHaveCursor(self.photoSections)) {
        self.photoExhausted = YES;
        [self schedulePublish];
        return;
    }

    self.photoStallCount++;
    if (self.photoStallCount >= 4) {
        self.photoExhausted = YES;
        [self schedulePublish];
    }
}

- (void)scheduleCatchUpAfter:(NSTimeInterval)delay {
    if (self.catchUpScheduled || self.videoExhausted) return;
    self.catchUpScheduled = YES;
    __weak NFBProfileMediaPair* weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        NFBProfileMediaPair* pair = weakSelf;
        if (!pair) return;
        pair.catchUpScheduled = NO;
        [pair advanceVideosIfNeeded:0 force:NO];
    });
}

// Pull the next Videos page when it trails the Photos timeline (or the part of
// the list currently on screen). Throttled so scrolling cannot hammer X.
- (void)advanceVideosIfNeeded:(unsigned long long)floorID force:(BOOL)force {
    UIViewController* videos = self.videos;
    UIViewController* photos = self.photos;
    if (!videos || !photos || NativeMediaIsLoading(videos)) return;

    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (self.videoExhausted) {
        // Allow periodic re-probing on explicit bottom scroll so transient
        // network stalls never freeze Videos forever.
        if (force && now - self.lastVideoExhaustedProbe >= 6.0) {
            self.lastVideoExhaustedProbe = now;
            [self resetVideoPaging];
        } else {
            return;
        }
    }

    BOOL lagging = force || !self.hasVideoSections || self.minVideoID == ULLONG_MAX ||
                   (floorID > 0 && floorID < self.minVideoID) ||
                   (self.minPhotoID < ULLONG_MAX && self.minVideoID > self.minPhotoID);
    if (!lagging) return;

    NSTimeInterval wait = 1.2 - (now - self.lastVideoPageTime);
    if (wait > 0) {
        [self scheduleCatchUpAfter:wait + 0.05];
        return;
    }
    self.lastVideoPageTime = now;

    if (self.hasVideoSections) {
        NSUInteger limit = NativeMediaSectionsHaveCursor(self.videoSections) ? 10 : 5;
        if (self.videoStallCount >= limit) {
            self.videoExhausted = YES;
            [self schedulePublish];
            return;
        }
        self.videoStallCount++;
    }

    if (!CGRectIsEmpty(photos.view.bounds)) videos.view.frame = photos.view.bounds;
    [photos.view sendSubviewToBack:videos.view];
    [videos.view layoutIfNeeded];
    UIScrollView* content = NativeMediaScrollView(videos);
    if (content) {
        [content layoutIfNeeded];
        UIEdgeInsets inset = content.adjustedContentInset;
        CGFloat minY = -inset.top;
        CGFloat bottom = MAX(minY, ceil(content.contentSize.height -
                                        content.bounds.size.height + inset.bottom));
        if (bottom > minY + 1.0 && fabs(content.contentOffset.y - bottom) <= 0.5) {
            // Jiggle off and back onto bottom so UITableView re-fires willDisplayCell:
            // on the bottom cursor cell.
            [content setContentOffset:CGPointMake(content.contentOffset.x, bottom - 2.0) animated:NO];
            [content layoutIfNeeded];
            [content setContentOffset:CGPointMake(content.contentOffset.x, bottom) animated:NO];
            [content layoutIfNeeded];
        } else if (fabs(content.contentOffset.y - bottom) > 0.5) {
            [content setContentOffset:CGPointMake(content.contentOffset.x, bottom) animated:NO];
            [content layoutIfNeeded];
        }
        SEL scroll = @selector(scrollViewDidScroll:);
        if ([videos respondsToSelector:scroll]) {
            ((void (*)(id, SEL, id))objc_msgSend)(videos, scroll, content);
        }
    }
    SEL loadBottom = @selector(loadBottom:);
    if (!NativeMediaIsLoading(videos) && [videos respondsToSelector:loadBottom]) {
        ((void (*)(id, SEL, id))objc_msgSend)(videos, loadBottom, nil);
    }
    // Keep catching up across pages until Videos reaches the Photos watermark.
    [self scheduleCatchUpAfter:1.6];
}
@end

// nil means this is not one of the two native Media sources. Native input
// sections are retained separately from the visible merged presentation.
NSArray* BHProfileMediaNativeSections(id controller, NSArray* sections) {
    NFBArchiveCaptureSections(controller, sections);
    NFBProfileMediaPair* pair = objc_getAssociatedObject(controller, NativeMediaPairKey);
    if (!pair) return nil;
    if (controller == pair.photos) {
        if (pair.publishing || pair.photosDisplayDepth > 0) return sections ?: @[];
        pair.photoSections = sections ?: @[];
        pair.minPhotoID = NativeMediaMinStatusID(pair.photoSections, NULL);
        BOOL photoHasCursor = NativeMediaSectionsHaveCursor(pair.photoSections);
        if (pair.minPhotoID < ULLONG_MAX || photoHasCursor) pair.hasPhotoSections = YES;
        NSArray* signature = NativeMediaSignature(pair.photoSections);
        if (![signature isEqualToArray:pair.lastPhotoSignature]) {
            pair.lastPhotoSignature = signature;
            [pair resetPhotoPaging];
        }
        if (pair.hasPhotoSections && !photoHasCursor && !pair.photoExhausted) {
            __weak NFBProfileMediaPair* weakPair = pair;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                NFBProfileMediaPair* current = weakPair;
                if (current && current.hasPhotoSections && !current.photoExhausted &&
                    !NativeMediaSectionsHaveCursor(current.photoSections) &&
                    !NativeMediaIsLoading(current.photos)) {
                    current.photoExhausted = YES;
                    [current schedulePublish];
                }
            });
        }
        [pair scheduleCatchUpAfter:1.0];
        return [pair mergedSections];
    }
    // Videos updates are always recorded, even while Photos is presenting.
    pair.videoSections = sections ?: @[];
    pair.minVideoID = NativeMediaMinStatusID(pair.videoSections, NULL);
    if (pair.minVideoID < ULLONG_MAX || NativeMediaSectionsHaveCursor(pair.videoSections)) {
        pair.hasVideoSections = YES;
    }
    NSArray* signature = NativeMediaSignature(pair.videoSections);
    if (![signature isEqualToArray:pair.lastVideoSignature]) {
        pair.lastVideoSignature = signature;
        [pair resetVideoPaging];
    }
    [pair schedulePublish];
    [pair scheduleCatchUpAfter:1.0];
    return sections ?: @[];
}

void BHProfileMediaWillApplySections(id controller) {
    NFBProfileMediaPair* pair = objc_getAssociatedObject(controller, NativeMediaPairKey);
    if (pair && controller == pair.photos) pair.photosDisplayDepth++;
}

void BHProfileMediaDidApplySections(id controller) {
    NFBProfileMediaPair* pair = objc_getAssociatedObject(controller, NativeMediaPairKey);
    if (pair && controller == pair.photos && pair.photosDisplayDepth > 0) pair.photosDisplayDepth--;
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
    Class dataClass = objc_getClass("TFNItemsDataViewController");
    if (!dataClass || ![photos isKindOfClass:dataClass] || ![videos isKindOfClass:dataClass] ||
        photos == videos) return photos;

    NFBProfileMediaPair* pair = [NFBProfileMediaPair new];
    pair.photos = photos;
    pair.videos = videos;
    pair.photoSections = MediaValue(photos, @selector(sections)) ?: @[];
    pair.videoSections = MediaValue(videos, @selector(sections)) ?: @[];
    pair.minPhotoID = NativeMediaMinStatusID(pair.photoSections, NULL);
    pair.minVideoID = NativeMediaMinStatusID(pair.videoSections, NULL);
    pair.hasPhotoSections = pair.minPhotoID < ULLONG_MAX || NativeMediaSectionsHaveCursor(pair.photoSections);
    pair.hasVideoSections = pair.minVideoID < ULLONG_MAX || NativeMediaSectionsHaveCursor(pair.videoSections);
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

%hook TFNDataViewController
- (void)_tfn_dynamic_didPullToLoadTop:(id)sender {
    NFBProfileMediaPair* pair = objc_getAssociatedObject(self, NativeMediaPairKey);
    if (self == pair.photos) {
        [pair resetPhotoPaging];
        [pair resetVideoPaging];
        [pair refreshVideos:sender];
    }
    %orig;
}
- (void)loadTop:(id)sender {
    NFBProfileMediaPair* pair = objc_getAssociatedObject(self, NativeMediaPairKey);
    if (self == pair.photos) {
        [pair resetPhotoPaging];
        [pair resetVideoPaging];
        [pair refreshVideos:sender];
    }
    %orig;
}
- (void)loadBottom:(id)sender {
    NFBProfileMediaPair* pair = objc_getAssociatedObject(self, NativeMediaPairKey);
    if (self == pair.photos) [pair advanceVideosIfNeeded:0 force:YES];
    %orig;
}
- (void)viewDidLayoutSubviews {
    %orig;
    NFBProfileMediaPair* pair = objc_getAssociatedObject(self, NativeMediaPairKey);
    if (self == pair.photos && pair.videos && !CGRectIsEmpty(self.view.bounds)) {
        pair.videos.view.frame = self.view.bounds;
        [self.view sendSubviewToBack:pair.videos.view];
    }
}
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    NFBProfileMediaPair* pair = objc_getAssociatedObject(self, NativeMediaPairKey);
    if (self == pair.photos) {
        __weak NFBProfileMediaPair* weakPair = pair;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            NFBProfileMediaPair* current = weakPair;
            if (current && !current.hasVideoSections && !NativeMediaIsLoading(current.videos)) {
                [current refreshVideos:nil];
            }
        });
    }
}
- (void)scrollViewDidScroll:(UIScrollView*)scrollView {
    %orig;
    NFBProfileMediaPair* pair = objc_getAssociatedObject(self, NativeMediaPairKey);
    if (!pair || self != pair.photos || ![scrollView isKindOfClass:[UIScrollView class]]) return;
    CGFloat height = scrollView.bounds.size.height;
    BOOL nearBottom = scrollView.contentSize.height > 0 &&
        scrollView.contentOffset.y + height >=
            scrollView.contentSize.height - MAX(height * 1.5, 600.0);
    unsigned long long floorID = 0;
    SEL itemSelector = @selector(itemAtIndexPath:);
    if ([scrollView isKindOfClass:[UITableView class]] && [self respondsToSelector:itemSelector]) {
        unsigned long long minimum = ULLONG_MAX;
        for (NSIndexPath* path in [(UITableView*)scrollView indexPathsForVisibleRows]) {
            id item = ((id (*)(id, SEL, id))objc_msgSend)(self, itemSelector, path);
            unsigned long long identifier = NativeMediaStatusID(item);
            if (identifier && identifier < minimum) minimum = identifier;
        }
        if (minimum != ULLONG_MAX) floorID = minimum;
    }
    if (nearBottom) [pair notePhotosNearBottom];
    [pair advanceVideosIfNeeded:floorID force:nearBottom];
}
%end
