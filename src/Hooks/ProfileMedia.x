//
// ProfileMedia.x
// Clean, decoupled 3-VC Profile Media architecture backed by NFBProfileMediaEngine.
//
// Guarantees:
//   1. Official Photos and Videos entries in the Media dropdown are untouched native
//      T1URTViewController instances (zero shared state, zero section mutation, official
//      localized titles preserved).
//   2. Merged Media uses a dedicated presentation T1URTViewController (displayVC) fed
//      read-only by two untouched native source controllers (photoSourceVC, videoSourceVC).
//      Neither source controller's sections are ever overwritten.
//   3. Strict Zero-Miss Mode: never auto-exhausts a stream that still holds a bottom
//      cursor or has never loaded; stalls/errors surface a tappable Retry footer.
//

#import "HookHelpers.h"
#import "Archive/NFBDriveArchive.h"
#import "ProfileMedia/NFBProfileMediaEngine.h"

typedef NS_ENUM(NSInteger, NFBMediaControllerRole) {
    NFBMediaRoleNone = 0,
    NFBMediaRoleDisplay = 1,
    NFBMediaRolePhotos = 2,
    NFBMediaRoleVideos = 3,
};

static const void* NFBMediaCoordinatorKey = &NFBMediaCoordinatorKey;
static const void* NFBMediaRoleKey = &NFBMediaRoleKey;
static const void* NFBMediaFactoryKey = &NFBMediaFactoryKey;
static const void* NFBMediaEntryKey = &NFBMediaEntryKey;
static const void* NFBMediaOptionsKey = &NFBMediaOptionsKey;
static const void* NFBMediaFooterTagKey = &NFBMediaFooterTagKey;

// MARK: - Localization & Safe ObjC Helpers

static BOOL NFBIsChineseLocale(void) {
    NSString* lang = NSLocale.preferredLanguages.firstObject;
    return [lang hasPrefix:@"zh"];
}

static NSString* NFBLocalized(NSString* zh, NSString* en) {
    return NFBIsChineseLocale() ? zh : en;
}

static id MediaValue(id object, SEL selector) {
    if (!object || ![object respondsToSelector:selector]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(object, selector);
}

static NSString* MediaStringValue(id object, SEL selector) {
    if (!object) return nil;
    Method method = class_getInstanceMethod(object_getClass(object), selector);
    if (!method) return nil;
    const char* encoding = method_getTypeEncoding(method);
    if (!encoding || encoding[0] != '@') return nil;
    id value = ((id (*)(id, SEL))objc_msgSend)(object, selector);
    return [value isKindOfClass:[NSString class]] ? (NSString*)value : nil;
}

static void MediaSetValue(id object, SEL selector, id value) {
    if (object && [object respondsToSelector:selector]) {
        ((void (*)(id, SEL, id))objc_msgSend)(object, selector, value);
    }
}

static BOOL MediaBoolValue(id object, SEL selector) {
    if (!object || ![object respondsToSelector:selector]) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(object, selector);
}

// MARK: - Item Inspection Helpers

static uint64_t MediaItemStatusID(id item) {
    id model = unwrapDataViewItem(item);
    uint64_t value = 0;
    if ([model respondsToSelector:@selector(statusID)]) {
        value = ((unsigned long long (*)(id, SEL))objc_msgSend)(model, @selector(statusID));
    }
    if (!value) {
        id status = MediaValue(model, @selector(status));
        if (!status) {
            Class statusItemClass = objc_getClass("URTTimelineStatusItemViewModel");
            if (statusItemClass && [model isKindOfClass:statusItemClass]) {
                Ivar statusIvar = class_getInstanceVariable(statusItemClass, "status");
                if (statusIvar) status = object_getIvar(model, statusIvar);
            }
        }
        if ([status respondsToSelector:@selector(statusID)]) {
            value = ((unsigned long long (*)(id, SEL))objc_msgSend)(status, @selector(statusID));
        }
    }
    return value;
}

static BOOL MediaItemIsRetweet(id item) {
    id model = unwrapDataViewItem(item);
    if (MediaBoolValue(model, @selector(isRetweet))) return YES;
    id status = MediaValue(model, @selector(status));
    if (!status) {
        Class statusItemClass = objc_getClass("URTTimelineStatusItemViewModel");
        if (statusItemClass && [model isKindOfClass:statusItemClass]) {
            Ivar statusIvar = class_getInstanceVariable(statusItemClass, "status");
            if (statusIvar) status = object_getIvar(model, statusIvar);
        }
    }
    return MediaBoolValue(status, @selector(isRetweet));
}

static uint32_t MediaItemAttachmentCount(id item) {
    id model = unwrapDataViewItem(item);
    id entities = MediaValue(model, @selector(entities));
    Class statusItemClass = objc_getClass("URTTimelineStatusItemViewModel");
    if (!entities && statusItemClass && [model isKindOfClass:statusItemClass]) {
        Ivar statusIvar = class_getInstanceVariable(statusItemClass, "status");
        if (statusIvar) entities = MediaValue(object_getIvar(model, statusIvar), @selector(entities));
    }
    id media = MediaValue(entities, @selector(media));
    return [media isKindOfClass:[NSArray class]] ? (uint32_t)[(NSArray*)media count] : 0;
}

static BOOL MediaItemIsCursor(id item) {
    id model = unwrapDataViewItem(item);
    Class cursor = objc_getClass("URTTimelineCursorViewModel");
    Class error = objc_getClass("URTTimelineCursorErrorViewModel");
    return (cursor && [model isKindOfClass:cursor]) || (error && [model isKindOfClass:error]);
}

static BOOL MediaItemIsErrorCursor(id item) {
    id model = unwrapDataViewItem(item);
    Class error = objc_getClass("URTTimelineCursorErrorViewModel");
    return error && [model isKindOfClass:error];
}

static BOOL MediaItemIsLoading(id item) {
    id model = unwrapDataViewItem(item);
    NSString* cls = NSStringFromClass([model class]);
    return cls && ([cls containsString:@"ActivityIndicator"] || [cls containsString:@"LoadingItem"]);
}

static BOOL MediaItemIsEmptyMessage(id item) {
    id model = unwrapDataViewItem(item);
    Class msgClass = objc_getClass("URTTimelineMessageItemViewModel");
    return msgClass && [model isKindOfClass:msgClass];
}

static BOOL MediaItemIsTopCursor(id item, NSUInteger position, NSUInteger firstPostPos) {
    id model = unwrapDataViewItem(item);
    NSString* rawEntryID = MediaStringValue(model, @selector(entryID));
    if (rawEntryID.length) {
        NSString* lower = [rawEntryID lowercaseString];
        if ([lower containsString:@"top"]) return YES;
        if ([lower containsString:@"bottom"]) return NO;
    }
    return firstPostPos != NSNotFound && position < firstPostPos;
}

static NSString* MediaItemCursorIdentity(id item) {
    id model = unwrapDataViewItem(item);
    NSMutableArray* parts = [NSMutableArray array];
    for (NSString* name in @[@"entryID", @"value", @"cursor"]) {
        NSString* val = MediaStringValue(model, NSSelectorFromString(name));
        if (val.length) [parts addObject:val];
    }
    if (parts.count) return [parts componentsJoinedByString:@"|"];
    return NSStringFromClass([model class]) ?: @"cursor";
}

static BOOL MediaControllerIsLoading(UIViewController* controller) {
    if (!controller) return NO;
    return MediaBoolValue(controller, @selector(isLoadingBottom)) ||
           MediaBoolValue(controller, @selector(isLoadingTop));
}

static UIScrollView* MediaControllerScrollView(UIViewController* controller) {
    for (NSString* name in @[@"tfn_contentScrollView", @"tableViewIfLoaded", @"collectionViewIfLoaded"]) {
        id view = MediaValue(controller, NSSelectorFromString(name));
        if ([view isKindOfClass:[UIScrollView class]]) return (UIScrollView*)view;
    }
    return nil;
}

// MARK: - Display Item Wrapper

static id NFBWrapItemForDisplay(id item, UIViewController* sourceVC,
                                int sourceIndex, UIViewController* displayVC) {
    id model = unwrapDataViewItem(item);
    Class wrapperClass = objc_getClass("TFNDataViewItem");
    if (!wrapperClass) return item;
    id wrapper = ((id (*)(id, SEL, id))objc_msgSend)(
        [wrapperClass alloc], @selector(initWithItem:), model);
    if (!wrapper) return item;

    BOOL nativeWrapper = [item isKindOfClass:wrapperClass];
    id adapter = nativeWrapper ? MediaValue(item, @selector(dataViewAdapter)) : nil;
    SEL adapterSelector = @selector(registeredDataViewAdapterForItem:);
    if (!adapter && [sourceVC respondsToSelector:adapterSelector]) {
        adapter = ((id (*)(id, SEL, id))objc_msgSend)(sourceVC, adapterSelector, model);
    }

    // Videos uses ProfileVideoTableAdapter; resolve displayVC's standard tweet adapter
    // so photos and videos share one unified tweet-feed presentation.
    Class statusClass = objc_getClass("URTTimelineStatusItemViewModel");
    Class coreAdapterClass = objc_getClass("T1TwitterCoreStatusViewModelAdapter");
    Class postAdapterClass = objc_getClass("T1StatusTableRowAdapter");
    BOOL statusLike = (statusClass && [model isKindOfClass:statusClass]) ||
                      (coreAdapterClass && [model isKindOfClass:coreAdapterClass]) ||
                      (!MediaItemIsCursor(item) && MediaItemStatusID(item) > 0);
    if (sourceIndex == NFBMediaStreamVideos && statusLike &&
        postAdapterClass && [displayVC respondsToSelector:adapterSelector]) {
        id postAdapter = ((id (*)(id, SEL, id))objc_msgSend)(displayVC, adapterSelector, model);
        if ([postAdapter isKindOfClass:postAdapterClass]) adapter = postAdapter;
    }

    MediaSetValue(wrapper, @selector(setDataViewAdapter:), adapter);
    if (nativeWrapper) {
        MediaSetValue(wrapper, @selector(setSectionController:),
                      MediaValue(item, @selector(sectionController)));
    }
    id options = nativeWrapper ? MediaValue(item, @selector(options)) : nil;
    if (options) {
        objc_setAssociatedObject(wrapper, NFBMediaOptionsKey, options,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    uint64_t sid = MediaItemStatusID(item);
    NSString* identifier = sid
        ? [NSString stringWithFormat:@"nfb.media.post.%llu", (unsigned long long)sid]
        : [NSString stringWithFormat:@"nfb.media.row.%d.%p", sourceIndex, model];
    MediaSetValue(wrapper, @selector(setObjectIdentifier:), identifier);
    return wrapper;
}

// MARK: - Decoupled 3-VC Coordinator

@interface NFBProfileMediaCoordinator : NSObject {
    NFBMediaEngine _engine;
    NSTimeInterval _nextDriveAt[NFBMediaStreamCount];
}
@property (nonatomic, weak) UIViewController* displayVC;
@property (nonatomic, strong) UIViewController* photoSourceVC;
@property (nonatomic, strong) UIViewController* videoSourceVC;
@property (nonatomic, weak) UIViewController* pagingSource;
@property (nonatomic, strong) NSMutableDictionary<NSNumber*, id>* payloadStore;
@property (nonatomic) uintptr_t nextPayloadKey;
@property (nonatomic, copy) NSArray* lastPublishedSections;
@property (nonatomic) BOOL visible;
@property (nonatomic) BOOL publishing;
@property (nonatomic) BOOL publishPending;
@property (nonatomic) BOOL pagingPending;
@property (nonatomic) BOOL bootstrapped;
@property (nonatomic) NFBMediaFooterState lastFooterState;
@property (nonatomic) NSTimeInterval lastRefreshAt;
- (void)ingestSections:(NSArray*)sections fromSourceIndex:(int)sourceIndex controller:(UIViewController*)controller;
- (void)schedulePublish;
- (void)schedulePagingAfter:(NSTimeInterval)delay;
- (void)refreshAll:(id)sender;
- (void)driveBottleneckNow;
@end

@implementation NFBProfileMediaCoordinator

- (instancetype)init {
    if ((self = [super init])) {
        nfb_media_engine_init(&_engine);
        _payloadStore = [NSMutableDictionary dictionary];
        _nextPayloadKey = 1;
        _lastPublishedSections = @[];
        _lastFooterState = NFBMediaFooterNone;
    }
    return self;
}

- (void)dealloc {
    if (_photoSourceVC) objc_setAssociatedObject(_photoSourceVC, NFBMediaCoordinatorKey, nil, OBJC_ASSOCIATION_ASSIGN);
    if (_videoSourceVC) objc_setAssociatedObject(_videoSourceVC, NFBMediaCoordinatorKey, nil, OBJC_ASSOCIATION_ASSIGN);
    nfb_media_engine_destroy(&_engine);
}

- (UIViewController*)sourceControllerForIndex:(int)sourceIndex {
    return (sourceIndex == NFBMediaStreamPhotos) ? self.photoSourceVC : self.videoSourceVC;
}

- (void)ingestSections:(NSArray*)sections fromSourceIndex:(int)sourceIndex controller:(UIViewController*)controller {
    NSMutableArray* flat = [NSMutableArray array];
    for (id section in sections) {
        if ([section isKindOfClass:[NSArray class]]) [flat addObjectsFromArray:section];
    }

    NSUInteger firstPostPos = NSNotFound;
    for (NSUInteger i = 0; i < flat.count; i++) {
        if (MediaItemStatusID(flat[i]) > 0) {
            firstPostPos = i;
            break;
        }
    }

    NFBMediaInputItem* inputItems = flat.count
        ? (NFBMediaInputItem*)calloc(flat.count, sizeof(NFBMediaInputItem))
        : NULL;
    size_t inputCount = 0;
    BOOL foundBottomCursor = NO;
    BOOL foundErrorCursor = NO;
    BOOL foundLoadingItem = NO;
    BOOL foundEmptyMessage = NO;
    NSString* bottomCursorKey = nil;

    for (NSUInteger i = 0; i < flat.count; i++) {
        id item = flat[i];
        uint64_t sid = MediaItemStatusID(item);
        if (sid > 0) {
            uintptr_t key = self.nextPayloadKey++;
            self.payloadStore[@(key)] = item;
            if (inputItems) {
                inputItems[inputCount].statusID = sid;
                inputItems[inputCount].attachmentCount = MediaItemAttachmentCount(item);
                inputItems[inputCount].isRetweet = MediaItemIsRetweet(item);
                inputItems[inputCount].payloadKey = key;
                inputCount++;
            }
        } else if (MediaItemIsCursor(item)) {
            if (!MediaItemIsTopCursor(item, i, firstPostPos)) {
                foundBottomCursor = YES;
                bottomCursorKey = MediaItemCursorIdentity(item);
                if (MediaItemIsErrorCursor(item)) foundErrorCursor = YES;
            }
        } else if (MediaItemIsLoading(item)) {
            foundLoadingItem = YES;
        } else if (MediaItemIsEmptyMessage(item)) {
            foundEmptyMessage = YES;
        }
    }

    NFBMediaSnapshot snapshot;
    memset(&snapshot, 0, sizeof(snapshot));
    snapshot.items = inputItems;
    snapshot.itemCount = inputCount;
    snapshot.hasBottomCursor = foundBottomCursor;
    snapshot.hasErrorCursor = foundErrorCursor;
    snapshot.hasLoadingItem = foundLoadingItem;
    snapshot.hasEmptyMessage = foundEmptyMessage;
    snapshot.bottomCursorKey = bottomCursorKey.UTF8String;
    snapshot.isLoading = MediaControllerIsLoading(controller);
    snapshot.nowSeconds = NSProcessInfo.processInfo.systemUptime;

    nfb_media_engine_ingest_snapshot(&_engine, sourceIndex, &snapshot);
    free(inputItems);

    if (!foundBottomCursor && _engine.streams[sourceIndex].hadBottomCursor) {
        __weak NFBProfileMediaCoordinator* weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            NFBProfileMediaCoordinator* strong = weakSelf;
            if (!strong) return;
            [strong schedulePublish];
            [strong schedulePagingAfter:0];
        });
    }

    [self schedulePublish];
    [self schedulePagingAfter:0];
}

- (void)updateFooterForState:(NFBMediaFooterState)footerState {
    UIViewController* displayVC = self.displayVC;
    UIScrollView* scrollView = MediaControllerScrollView(displayVC);
    if (![scrollView isKindOfClass:[UITableView class]]) return;
    UITableView* tableView = (UITableView*)scrollView;
    UIView* existing = tableView.tableFooterView;
    BOOL isOurs = existing && objc_getAssociatedObject(existing, NFBMediaFooterTagKey) != nil;

    if (footerState == NFBMediaFooterNone) {
        if (isOurs) tableView.tableFooterView = nil;
        self.lastFooterState = footerState;
        return;
    }

    if (isOurs && self.lastFooterState == footerState) return;
    if (!isOurs && existing) return;

    CGFloat width = tableView.bounds.size.width > 0 ? tableView.bounds.size.width : 320.0;
    UIView* footer = [[UIView alloc] initWithFrame:CGRectMake(0, 0, width, 56.0)];
    footer.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    objc_setAssociatedObject(footer, NFBMediaFooterTagKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    BOOL isRetry = (footerState == NFBMediaFooterRetryPhotos || footerState == NFBMediaFooterRetryVideos);
    if (isRetry) {
        UIButton* btn = [UIButton buttonWithType:UIButtonTypeSystem];
        NSString* title = (footerState == NFBMediaFooterRetryPhotos)
            ? NFBLocalized(@"照片加载受阻，点击重试", @"Photos stalled — Tap to retry")
            : NFBLocalized(@"视频加载受阻，点击重试", @"Videos stalled — Tap to retry");
        [btn setTitle:title forState:UIControlStateNormal];
        btn.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightMedium];
        btn.frame = footer.bounds;
        btn.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        btn.tag = (footerState == NFBMediaFooterRetryPhotos) ? NFBMediaStreamPhotos : NFBMediaStreamVideos;
        [btn addTarget:self action:@selector(handleRetryButtonTap:) forControlEvents:UIControlEventTouchUpInside];
        [footer addSubview:btn];
    } else {
        UIStackView* stack = [[UIStackView alloc] init];
        stack.axis = UILayoutConstraintAxisHorizontal;
        stack.alignment = UIStackViewAlignmentCenter;
        stack.spacing = 8.0;
        stack.translatesAutoresizingMaskIntoConstraints = NO;

        UIActivityIndicatorView* spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
        [spinner startAnimating];
        [stack addArrangedSubview:spinner];

        UILabel* label = [[UILabel alloc] init];
        label.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightRegular];
        label.textColor = UIColor.secondaryLabelColor;
        if (footerState == NFBMediaFooterLoadingBoth) {
            label.text = NFBLocalized(@"正在加载照片和视频…", @"Loading photos & videos…");
        } else if (footerState == NFBMediaFooterLoadingPhotos) {
            label.text = NFBLocalized(@"正在同步更多照片…", @"Syncing more photos…");
        } else {
            label.text = NFBLocalized(@"正在同步更多视频…", @"Syncing more videos…");
        }
        [stack addArrangedSubview:label];
        [footer addSubview:stack];
        [NSLayoutConstraint activateConstraints:@[
            [stack.centerXAnchor constraintEqualToAnchor:footer.centerXAnchor],
            [stack.centerYAnchor constraintEqualToAnchor:footer.centerYAnchor],
        ]];
    }

    tableView.tableFooterView = footer;
    self.lastFooterState = footerState;
}

- (void)handleRetryButtonTap:(UIButton*)sender {
    int sourceIndex = (int)sender.tag;
    nfb_media_engine_clear_stall(&_engine, sourceIndex);
    _nextDriveAt[sourceIndex] = 0;
    [self updateFooterForState:(sourceIndex == NFBMediaStreamPhotos)
                                   ? NFBMediaFooterLoadingPhotos
                                   : NFBMediaFooterLoadingVideos];
    [self driveSourceIndex:sourceIndex force:YES];
    [self schedulePagingAfter:0.5];
}

- (void)schedulePublish {
    if (self.publishPending) return;
    self.publishPending = YES;
    __weak NFBProfileMediaCoordinator* weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        NFBProfileMediaCoordinator* strong = weakSelf;
        if (!strong) return;
        strong.publishPending = NO;
        [strong publishNow];
    });
}

- (void)publishNow {
    UIViewController* displayVC = self.displayVC;
    SEL setter = @selector(setSections:restoreScrollPosition:);
    if (!displayVC || ![displayVC respondsToSelector:setter]) return;

    double now = NSProcessInfo.processInfo.systemUptime;
    NFBMediaPlan plan;
    nfb_media_engine_compute_plan(&_engine, now, &plan);

    NSMutableArray* rows = [NSMutableArray arrayWithCapacity:plan.rowCount];
    for (size_t i = 0; i < plan.rowCount; i++) {
        const NFBMediaOutputRow* row = &plan.rows[i];
        id nativeItem = self.payloadStore[@(row->payloadKey)];
        if (!nativeItem) continue;
        UIViewController* srcVC = [self sourceControllerForIndex:row->source];
        id wrapped = NFBWrapItemForDisplay(nativeItem, srcVC, row->source, displayVC);
        if (wrapped) [rows addObject:wrapped];
    }

    NSArray* sections = rows.count ? @[[rows copy]] : @[];
    self.lastPublishedSections = sections;

    self.publishing = YES;
    @try {
        ((void (*)(id, SEL, id, BOOL))objc_msgSend)(displayVC, setter, sections, YES);
    } @finally {
        self.publishing = NO;
    }

    [self updateFooterForState:plan.footerState];
    if (!MediaBoolValue(self.photoSourceVC, @selector(isLoadingTop)) &&
        !MediaBoolValue(self.videoSourceVC, @selector(isLoadingTop))) {
        UIScrollView* sv = MediaControllerScrollView(displayVC);
        if (sv.refreshControl.refreshing) [sv.refreshControl endRefreshing];
    }
    nfb_media_plan_free(&plan);
    [self schedulePagingAfter:0];
}

- (void)schedulePagingAfter:(NSTimeInterval)delay {
    if (!self.visible || self.pagingPending || self.pagingSource) return;
    self.pagingPending = YES;
    __weak NFBProfileMediaCoordinator* weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        NFBProfileMediaCoordinator* strong = weakSelf;
        if (!strong) return;
        strong.pagingPending = NO;
        [strong advanceVisibleFrontiers];
    });
}

- (void)driveSourceIndex:(int)sourceIndex force:(BOOL)force {
    UIViewController* displayVC = self.displayVC;
    UIViewController* sourceVC = [self sourceControllerForIndex:sourceIndex];
    if (!displayVC || !sourceVC) return;

    double now = NSProcessInfo.processInfo.systemUptime;
    if (!force && now < _nextDriveAt[sourceIndex]) return;
    if (MediaControllerIsLoading(sourceVC)) return;

    _nextDriveAt[sourceIndex] = now + 1.2;
    const NFBMediaStreamState* s = &_engine.streams[sourceIndex];

    if (!s->hasReceivedSnapshot) {
        self.pagingSource = sourceVC;
        @try {
            if ([sourceVC respondsToSelector:@selector(loadTop:)]) {
                ((void (*)(id, SEL, id))objc_msgSend)(sourceVC, @selector(loadTop:), nil);
            }
        } @finally {
            self.pagingSource = nil;
        }
    } else {
        UIScrollView* scrollView = MediaControllerScrollView(sourceVC);
        if (scrollView) {
            if (!CGRectIsEmpty(displayVC.view.bounds)) sourceVC.view.frame = displayVC.view.bounds;
            [displayVC.view sendSubviewToBack:sourceVC.view];
            [sourceVC.view layoutIfNeeded];
            [scrollView layoutIfNeeded];
            UIEdgeInsets inset = scrollView.adjustedContentInset;
            CGFloat minY = -inset.top;
            CGFloat bottom = MAX(minY, ceil(scrollView.contentSize.height -
                                            scrollView.bounds.size.height + inset.bottom));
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
        self.pagingSource = sourceVC;
        @try {
            if (scrollView && [sourceVC respondsToSelector:@selector(scrollViewDidScroll:)]) {
                ((void (*)(id, SEL, id))objc_msgSend)(sourceVC, @selector(scrollViewDidScroll:), scrollView);
            }
            if (!MediaControllerIsLoading(sourceVC) && [sourceVC respondsToSelector:@selector(loadBottom:)]) {
                ((void (*)(id, SEL, id))objc_msgSend)(sourceVC, @selector(loadBottom:), nil);
            }
        } @finally {
            self.pagingSource = nil;
        }
    }

    nfb_media_engine_tick_loading(&_engine, sourceIndex, MediaControllerIsLoading(sourceVC), now);
}

- (void)advanceVisibleFrontiers {
    UIViewController* displayVC = self.displayVC;
    if (!self.visible || !displayVC.viewIfLoaded.window ||
        UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;

    UIScrollView* presentation = MediaControllerScrollView(displayVC);
    if (!presentation) return;

    double now = NSProcessInfo.processInfo.systemUptime;
    BOOL beforeFinished[2] = {
        nfb_media_engine_is_stream_finished(&_engine, NFBMediaStreamPhotos, now),
        nfb_media_engine_is_stream_finished(&_engine, NFBMediaStreamVideos, now),
    };
    BOOL beforeStalled[2] = {
        _engine.streams[NFBMediaStreamPhotos].stalled,
        _engine.streams[NFBMediaStreamVideos].stalled,
    };

    for (int src = 0; src < NFBMediaStreamCount; src++) {
        UIViewController* vc = [self sourceControllerForIndex:src];
        nfb_media_engine_tick_loading(&_engine, src, MediaControllerIsLoading(vc), now);
    }

    BOOL stateChanged = NO;
    for (int src = 0; src < NFBMediaStreamCount; src++) {
        if (nfb_media_engine_is_stream_finished(&_engine, src, now) != beforeFinished[src] ||
            _engine.streams[src].stalled != beforeStalled[src]) {
            stateChanged = YES;
        }
    }

    NFBMediaPlan plan;
    nfb_media_engine_compute_plan(&_engine, now, &plan);
    [self updateFooterForState:plan.footerState];
    int bottleneck = plan.bottleneckSource;
    nfb_media_plan_free(&plan);

    if (stateChanged) [self schedulePublish];

    // Determine visible scroll frontier on displayVC.
    NSArray* sections = MediaValue(displayVC, @selector(sections));
    NSIndexPath* lastVisible = nil;
    NSArray<NSIndexPath*>* visiblePaths = nil;
    if ([presentation isKindOfClass:[UITableView class]]) {
        visiblePaths = [(UITableView*)presentation indexPathsForVisibleRows];
    } else if ([presentation isKindOfClass:[UICollectionView class]]) {
        visiblePaths = [(UICollectionView*)presentation indexPathsForVisibleItems];
    }
    for (NSIndexPath* path in visiblePaths) {
        if (!lastVisible || [lastVisible compare:path] == NSOrderedAscending) lastVisible = path;
    }
    uint64_t prefetchedThrough = 0;
    if (lastVisible && lastVisible.section < (NSInteger)sections.count) {
        NSArray* rows = sections[lastVisible.section];
        if ([rows isKindOfClass:[NSArray class]] && rows.count > 0) {
            NSInteger limit = MIN(lastVisible.row + 5, (NSInteger)rows.count - 1);
            for (NSInteger r = limit; r >= 0 && !prefetchedThrough; r--) {
                prefetchedThrough = MediaItemStatusID(rows[r]);
            }
        }
    }

    UIEdgeInsets inset = presentation.adjustedContentInset;
    CGFloat remaining = presentation.contentSize.height + inset.bottom -
                        (presentation.contentOffset.y + presentation.bounds.size.height);
    BOOL nearEnd = remaining <= MAX(presentation.bounds.size.height, 420.0);

    NSTimeInterval wakeAt = 0;
    for (int src = 0; src < NFBMediaStreamCount; src++) {
        UIViewController* vc = [self sourceControllerForIndex:src];
        const NFBMediaStreamState* s = &_engine.streams[src];
        if (nfb_media_engine_is_stream_finished(&_engine, src, now)) continue;
        if (s->stalled || s->hasErrorCursor || s->hasLoadingItem) continue;

        if (s->hadBottomCursor && !s->hasBottomCursor && !MediaControllerIsLoading(vc)) {
            NSTimeInterval graceEnd = s->cursorMissingSince + 1.55;
            if (now < graceEnd && (!wakeAt || graceEnd < wakeAt)) wakeAt = graceEnd;
            continue;
        }

        BOOL waitingInitial = !s->hasReceivedSnapshot;
        BOOL isBottleneck = (src == bottleneck);
        BOOL reachedFrontier = waitingInitial || !s->oldestFrontier ||
            (prefetchedThrough > 0 && prefetchedThrough <= s->oldestFrontier);
        if (!waitingInitial && !(isBottleneck && nearEnd) && !reachedFrontier) continue;

        if (MediaControllerIsLoading(vc)) {
            NSTimeInterval checkAt = now + 0.7;
            if (!wakeAt || checkAt < wakeAt) wakeAt = checkAt;
            continue;
        }

        [self driveSourceIndex:src force:NO];
        NSTimeInterval nextAt = MediaControllerIsLoading(vc) ? (now + 0.7) : _nextDriveAt[src];
        if (nextAt > now && (!wakeAt || nextAt < wakeAt)) wakeAt = nextAt;
    }

    if (wakeAt > now) {
        [self schedulePagingAfter:MAX(0.15, wakeAt - now)];
    }
}

- (void)driveBottleneckNow {
    double now = NSProcessInfo.processInfo.systemUptime;
    NFBMediaPlan plan;
    nfb_media_engine_compute_plan(&_engine, now, &plan);
    int bottleneck = plan.bottleneckSource;
    nfb_media_plan_free(&plan);
    if (bottleneck >= 0 && bottleneck < NFBMediaStreamCount) {
        [self driveSourceIndex:bottleneck force:YES];
        [self schedulePagingAfter:0.5];
    }
}

- (void)refreshAll:(id)sender {
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (now - self.lastRefreshAt < 0.25) return;
    self.lastRefreshAt = now;
    nfb_media_engine_reset_for_refresh(&_engine);
    [self.payloadStore removeAllObjects];
    _nextDriveAt[NFBMediaStreamPhotos] = 0;
    _nextDriveAt[NFBMediaStreamVideos] = 0;

    for (int src = 0; src < NFBMediaStreamCount; src++) {
        UIViewController* vc = [self sourceControllerForIndex:src];
        if (!vc || MediaBoolValue(vc, @selector(isLoadingTop))) continue;
        if ([vc respondsToSelector:@selector(loadTop:)]) {
            ((void (*)(id, SEL, id))objc_msgSend)(vc, @selector(loadTop:), sender);
        }
    }
    [self schedulePublish];
    [self schedulePagingAfter:0.3];
}

@end

// MARK: - Bridge Called from Timeline.x

NSArray* BHProfileMediaNativeSections(id controller, NSArray* sections) {
    NFBArchiveCaptureSections(controller, sections);
    NFBProfileMediaCoordinator* coordinator = objc_getAssociatedObject(controller, NFBMediaCoordinatorKey);
    if (!coordinator) return nil;

    NSNumber* roleNum = objc_getAssociatedObject(controller, NFBMediaRoleKey);
    NFBMediaControllerRole role = (NFBMediaControllerRole)roleNum.integerValue;

    if (role == NFBMediaRoleDisplay) {
        if (coordinator.publishing) return sections ?: @[];
        return coordinator.lastPublishedSections ?: @[];
    }

    if (role == NFBMediaRolePhotos || role == NFBMediaRoleVideos) {
        int srcIndex = (role == NFBMediaRolePhotos) ? NFBMediaStreamPhotos : NFBMediaStreamVideos;
        [coordinator ingestSections:sections ?: @[] fromSourceIndex:srcIndex controller:controller];
        // Return source controller's native sections 100% unmodified.
        return sections ?: @[];
    }
    return nil;
}

id BHProfileMediaReconfigureIdentifiers(NSArray* sections, id nativeIdentifiers) {
    if (!nativeIdentifiers) return nil;
    NSMutableArray* identifiers = [NSMutableArray array];
    for (id section in sections) {
        if (![section isKindOfClass:[NSArray class]]) continue;
        for (id item in (NSArray*)section) {
            id identifier = MediaValue(item, @selector(objectIdentifier));
            if (identifier) [identifiers addObject:identifier];
        }
    }
    return [nativeIdentifiers isKindOfClass:[NSSet class]]
        ? (id)[NSSet setWithArray:identifiers]
        : (id)[identifiers copy];
}

// MARK: - Merged Media Controller Factory

static void NFBAttachHiddenSource(UIViewController* displayVC, UIViewController* sourceVC) {
    SEL scrollEventsSelector = @selector(setTfn_sendContentScrollEventsToParentViewController:);
    if ([sourceVC respondsToSelector:scrollEventsSelector]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(sourceVC, scrollEventsSelector, NO);
    }
    [displayVC addChildViewController:sourceVC];
    [sourceVC loadViewIfNeeded];
    sourceVC.view.frame = displayVC.view.bounds;
    sourceVC.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    sourceVC.view.hidden = NO;
    sourceVC.view.alpha = 0.01;
    sourceVC.view.userInteractionEnabled = NO;
    sourceVC.view.accessibilityElementsHidden = YES;
    [displayVC.view insertSubview:sourceVC.view atIndex:0];
    [sourceVC didMoveToParentViewController:displayVC];
}

static UIViewController* NFBCreateMergedMediaViewController(id (^photosFactory)(void),
                                                            id (^videosFactory)(void)) {
    UIViewController* displayVC = photosFactory();
    UIViewController* photoSourceVC = photosFactory();
    UIViewController* videoSourceVC = videosFactory();
    Class urtClass = objc_getClass("T1URTViewController");
    if (!urtClass ||
        ![displayVC isKindOfClass:urtClass] ||
        ![photoSourceVC isKindOfClass:urtClass] ||
        ![videoSourceVC isKindOfClass:urtClass] ||
        displayVC == photoSourceVC ||
        photoSourceVC == videoSourceVC) {
        return displayVC;
    }

    NFBProfileMediaCoordinator* coordinator = [NFBProfileMediaCoordinator new];
    coordinator.displayVC = displayVC;
    coordinator.photoSourceVC = photoSourceVC;
    coordinator.videoSourceVC = videoSourceVC;

    objc_setAssociatedObject(displayVC, NFBMediaCoordinatorKey, coordinator, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(displayVC, NFBMediaRoleKey, @(NFBMediaRoleDisplay), OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    objc_setAssociatedObject(photoSourceVC, NFBMediaCoordinatorKey, coordinator, OBJC_ASSOCIATION_ASSIGN);
    objc_setAssociatedObject(photoSourceVC, NFBMediaRoleKey, @(NFBMediaRolePhotos), OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    objc_setAssociatedObject(videoSourceVC, NFBMediaCoordinatorKey, coordinator, OBJC_ASSOCIATION_ASSIGN);
    objc_setAssociatedObject(videoSourceVC, NFBMediaRoleKey, @(NFBMediaRoleVideos), OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    [displayVC loadViewIfNeeded];
    NFBAttachHiddenSource(displayVC, photoSourceVC);
    NFBAttachHiddenSource(displayVC, videoSourceVC);

    // Seed any pre-populated cache if present on the source controllers.
    NSArray* initialPhotos = MediaValue(photoSourceVC, @selector(sections));
    if ([initialPhotos isKindOfClass:[NSArray class]] && initialPhotos.count > 0) {
        [coordinator ingestSections:initialPhotos fromSourceIndex:NFBMediaStreamPhotos controller:photoSourceVC];
    }
    NSArray* initialVideos = MediaValue(videoSourceVC, @selector(sections));
    if ([initialVideos isKindOfClass:[NSArray class]] && initialVideos.count > 0) {
        [coordinator ingestSections:initialVideos fromSourceIndex:NFBMediaStreamVideos controller:videoSourceVC];
    }

    [coordinator schedulePublish];
    return displayVC;
}

// MARK: - Profile Tab Bar Dropdown (Official Photos & Videos + Merged Media)

static NSString* NFBResolveEntryTitle(id entry, NSString* zhFallback, NSString* enFallback) {
    NSString* t = MediaStringValue(entry, @selector(title));
    if (t.length) return t;
    id block = MediaValue(entry, @selector(titleReturnBlock));
    if (block) {
        NSString* (^fn)(void) = (NSString* (^)(void))block;
        id result = fn();
        if ([result isKindOfClass:[NSString class]] && [(NSString*)result length]) {
            return (NSString*)result;
        }
    }
    NSString* mt = MediaStringValue(entry, @selector(menuTitle));
    if (mt.length) return mt;
    return NFBLocalized(zhFallback, enFallback);
}

static void NFBEnsureEntryTitles(id entry, NSString* resolvedTitle) {
    if (!entry || !resolvedTitle.length) return;
    if (!MediaStringValue(entry, @selector(title)).length) {
        MediaSetValue(entry, @selector(setTitle:), resolvedTitle);
    }
    if (!MediaStringValue(entry, @selector(menuTitle)).length) {
        MediaSetValue(entry, @selector(setMenuTitle:), resolvedTitle);
    }
    if (!MediaValue(entry, @selector(titleReturnBlock))) {
        NSString* captured = [resolvedTitle copy];
        NSString* (^titleBlock)(void) = ^NSString*{ return captured; };
        MediaSetValue(entry, @selector(setTitleReturnBlock:), titleBlock);
    }
}

static BOOL NFBEntryIsSplitMedia(id entry, id photoEntry, id videoEntry) {
    if (entry == photoEntry || entry == videoEntry) return YES;
    NSString* title = [NFBResolveEntryTitle(entry, @"", @"") lowercaseString];
    return [title isEqualToString:@"photos"] || [title isEqualToString:@"photo"] ||
           [title isEqualToString:@"videos"] || [title isEqualToString:@"video"] ||
           [title isEqualToString:@"media"] ||
           [title isEqualToString:@"照片"] || [title isEqualToString:@"视频"] ||
           [title isEqualToString:@"媒体"];
}

static id NFBEntryFactory(id entry) {
    id factory = objc_getAssociatedObject(entry, NFBMediaFactoryKey);
    if (!factory) {
        factory = MediaValue(entry, @selector(viewControllerCreateBlock));
        if (factory) {
            objc_setAssociatedObject(entry, NFBMediaFactoryKey, factory, OBJC_ASSOCIATION_COPY_NONATOMIC);
        }
    }
    return factory;
}

static id NFBCloneProfileEntry(id sourceEntry) {
    if (!sourceEntry) return nil;
    id copy = nil;
    if ([sourceEntry conformsToProtocol:@protocol(NSCopying)]) {
        copy = [sourceEntry copy];
    } else {
        copy = [[[sourceEntry class] alloc] init];
        if (!copy) return nil;
        NSSet* skipped = [NSSet setWithArray:@[
            @"cachedViewControllerInstance", @"viewController",
            @"viewControllerCreateBlock", @"hasCachedViewController"
        ]];
        Class cls = [sourceEntry class];
        while (cls && cls != [NSObject class]) {
            unsigned int propCount = 0;
            objc_property_t* props = class_copyPropertyList(cls, &propCount);
            for (unsigned int i = 0; i < propCount; i++) {
                const char* rawName = property_getName(props[i]);
                if (!rawName) continue;
                NSString* name = [NSString stringWithUTF8String:rawName];
                if (!name.length || [skipped containsObject:name]) continue;
                char* readonlyAttr = property_copyAttributeValue(props[i], "R");
                if (readonlyAttr) {
                    free(readonlyAttr);
                    continue;
                }
                char* customGetter = property_copyAttributeValue(props[i], "G");
                SEL getter = NSSelectorFromString(customGetter ? [NSString stringWithUTF8String:customGetter] : name);
                if (customGetter) free(customGetter);

                char* customSetter = property_copyAttributeValue(props[i], "S");
                NSString* setterName = customSetter
                    ? [NSString stringWithUTF8String:customSetter]
                    : [NSString stringWithFormat:@"set%@%@:",
                       [[name substringToIndex:1] uppercaseString],
                       [name substringFromIndex:1]];
                if (customSetter) free(customSetter);
                SEL setter = NSSelectorFromString(setterName);

                Method gMethod = class_getInstanceMethod(cls, getter);
                Method sMethod = class_getInstanceMethod(cls, setter);
                if (!gMethod || !sMethod) continue;
                const char* enc = method_getTypeEncoding(gMethod);
                if (!enc) continue;
                switch (enc[0]) {
                    case '@': {
                        id val = ((id (*)(id, SEL))objc_msgSend)(sourceEntry, getter);
                        ((void (*)(id, SEL, id))objc_msgSend)(copy, setter, val);
                        break;
                    }
                    case 'B': {
                        BOOL val = ((BOOL (*)(id, SEL))objc_msgSend)(sourceEntry, getter);
                        ((void (*)(id, SEL, BOOL))objc_msgSend)(copy, setter, val);
                        break;
                    }
                    case 'c': {
                        signed char val = ((signed char (*)(id, SEL))objc_msgSend)(sourceEntry, getter);
                        ((void (*)(id, SEL, signed char))objc_msgSend)(copy, setter, val);
                        break;
                    }
                    case 'i': {
                        int val = ((int (*)(id, SEL))objc_msgSend)(sourceEntry, getter);
                        ((void (*)(id, SEL, int))objc_msgSend)(copy, setter, val);
                        break;
                    }
                    case 'I': {
                        unsigned int val = ((unsigned int (*)(id, SEL))objc_msgSend)(sourceEntry, getter);
                        ((void (*)(id, SEL, unsigned int))objc_msgSend)(copy, setter, val);
                        break;
                    }
                    case 'q': {
                        long long val = ((long long (*)(id, SEL))objc_msgSend)(sourceEntry, getter);
                        ((void (*)(id, SEL, long long))objc_msgSend)(copy, setter, val);
                        break;
                    }
                    case 'Q': {
                        unsigned long long val = ((unsigned long long (*)(id, SEL))objc_msgSend)(sourceEntry, getter);
                        ((void (*)(id, SEL, unsigned long long))objc_msgSend)(copy, setter, val);
                        break;
                    }
                    case 'f': {
                        float val = ((float (*)(id, SEL))objc_msgSend)(sourceEntry, getter);
                        ((void (*)(id, SEL, float))objc_msgSend)(copy, setter, val);
                        break;
                    }
                    case 'd': {
                        double val = ((double (*)(id, SEL))objc_msgSend)(sourceEntry, getter);
                        ((void (*)(id, SEL, double))objc_msgSend)(copy, setter, val);
                        break;
                    }
                    default:
                        break;
                }
            }
            if (props) free(props);
            cls = class_getSuperclass(cls);
        }
    }
    if ([copy respondsToSelector:@selector(removeCachedViewControllerIfNeeded)]) {
        ((void (*)(id, SEL))objc_msgSend)(copy, @selector(removeCachedViewControllerIfNeeded));
    }
    return copy;
}

static T1ProfileContentMainEntry* NFBMergedEntryForProvider(
    T1ProfileDisplayNormalMainContentProvider* provider) {
    id photoEntry = MediaValue(provider, @selector(photoEntry));
    id videoEntry = MediaValue(provider, @selector(videoEntry));
    if (!photoEntry || !videoEntry ||
        ![photoEntry respondsToSelector:@selector(setViewControllerCreateBlock:)]) return nil;

    // Preserve official Photos and Videos entries 100% unmodified in behavior,
    // while ensuring their official localized titles are always populated for
    // both the dropdown menu and the active tab header.
    NSString* photoTitle = NFBResolveEntryTitle(photoEntry, @"照片", @"Photos");
    NSString* videoTitle = NFBResolveEntryTitle(videoEntry, @"视频", @"Videos");
    NFBEnsureEntryTitles(photoEntry, photoTitle);
    NFBEnsureEntryTitles(videoEntry, videoTitle);

    id cachedEntry = objc_getAssociatedObject(provider, NFBMediaEntryKey);
    if (cachedEntry) return cachedEntry;

    id (^photosFactory)(void) = NFBEntryFactory(photoEntry);
    id (^videosFactory)(void) = NFBEntryFactory(videoEntry);
    if (!photosFactory || !videosFactory) return nil;

    T1ProfileContentMainEntry* mediaEntry = NFBCloneProfileEntry(photoEntry);
    if (!mediaEntry) return nil;

    NSString* mergedTitle = NFBLocalized(@"媒体", @"Media");
    NSString* (^titleBlock)(void) = ^NSString*{ return mergedTitle; };
    id (^mediaFactory)(void) = ^{
        return NFBCreateMergedMediaViewController(photosFactory, videosFactory);
    };
    MediaSetValue(mediaEntry, @selector(setTitle:), mergedTitle);
    MediaSetValue(mediaEntry, @selector(setTitleReturnBlock:), titleBlock);
    MediaSetValue(mediaEntry, @selector(setMenuTitle:), mergedTitle);
    if (!MediaStringValue(mediaEntry, @selector(iconName)).length) {
        MediaSetValue(mediaEntry, @selector(setIconName:), @"photo_stroke");
    }
    MediaSetValue(mediaEntry, @selector(setViewControllerCreateBlock:), mediaFactory);
    objc_setAssociatedObject(provider, NFBMediaEntryKey, mediaEntry, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return mediaEntry;
}

static NSArray* NFBMergedContentMainEntries(
    T1ProfileDisplayNormalMainContentProvider* provider, id originalEntries) {
    if (![originalEntries isKindOfClass:[NSArray class]]) return originalEntries;
    for (id group in originalEntries) {
        if (![group isKindOfClass:[NSArray class]]) return originalEntries;
    }
    id mediaEntry = NFBMergedEntryForProvider(provider);
    if (!mediaEntry) return originalEntries;

    id photoEntry = MediaValue(provider, @selector(photoEntry));
    id videoEntry = MediaValue(provider, @selector(videoEntry));
    NSArray* dropdownGroup = @[mediaEntry, photoEntry, videoEntry];

    NSMutableArray* groups = [NSMutableArray array];
    BOOL inserted = NO;
    for (NSArray* group in originalEntries) {
        NSMutableArray* entries = [NSMutableArray array];
        for (id entry in group) {
            if (NFBEntryIsSplitMedia(entry, photoEntry, videoEntry)) {
                if (!inserted) {
                    [entries addObjectsFromArray:dropdownGroup];
                    inserted = YES;
                }
            } else {
                [entries addObject:entry];
            }
        }
        if (entries.count) [groups addObject:[entries copy]];
    }
    if (!inserted) [groups addObject:dropdownGroup];
    return [groups copy];
}

// MARK: - Hooks

%hook T1ProfileDisplayNormalMainContentProvider
- (id)contentMainEntries {
    return NFBMergedContentMainEntries(self, %orig);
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
    NSString* authorID = [author respondsToSelector:@selector(userID)]
        ? [NSString stringWithFormat:@"%ld", (long)((NSInteger (*)(id, SEL))objc_msgSend)(author, @selector(userID))]
        : nil;
    NSUInteger archivedCount = NFBArchiveAuthorArchivedCount(authorID);
    NSString* title = archivedCount > 0
        ? [NSString stringWithFormat:@"归档全部媒体到 Google Drive（已存 %lu 条）", (unsigned long)archivedCount]
        : @"归档全部媒体到 Google Drive";
    __weak UIViewController* presenter = profile;
    __weak id weakProvider = provider;
    TFNActionItem* archive = [%c(TFNActionItem) actionItemWithTitle:title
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
    id options = objc_getAssociatedObject(self, NFBMediaOptionsKey);
    return options ?: %orig;
}
%end

%hook T1URTViewController
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    NFBProfileMediaCoordinator* coordinator = objc_getAssociatedObject(self, NFBMediaCoordinatorKey);
    if (!coordinator || self != coordinator.displayVC) return;
    coordinator.visible = YES;
    if (!coordinator.bootstrapped) {
        coordinator.bootstrapped = YES;
        [coordinator driveSourceIndex:NFBMediaStreamPhotos force:YES];
        [coordinator driveSourceIndex:NFBMediaStreamVideos force:YES];
    }
    [coordinator schedulePagingAfter:0.1];
}

- (void)viewWillDisappear:(BOOL)animated {
    NFBProfileMediaCoordinator* coordinator = objc_getAssociatedObject(self, NFBMediaCoordinatorKey);
    if (coordinator && self == coordinator.displayVC) {
        coordinator.visible = NO;
    }
    %orig;
}

- (void)scrollViewDidScroll:(UIScrollView*)scrollView {
    %orig;
    NFBProfileMediaCoordinator* coordinator = objc_getAssociatedObject(self, NFBMediaCoordinatorKey);
    if (coordinator && self == coordinator.displayVC) {
        [coordinator schedulePagingAfter:0];
    }
}

- (BOOL)isVisible {
    NFBProfileMediaCoordinator* coordinator = objc_getAssociatedObject(self, NFBMediaCoordinatorKey);
    if (coordinator &&
        (coordinator.pagingSource == self ||
         (coordinator.visible && (self == coordinator.photoSourceVC || self == coordinator.videoSourceVC)))) {
        return YES;
    }
    return %orig;
}

- (BOOL)isBottomOfScrollAreaVisible {
    NFBProfileMediaCoordinator* coordinator = objc_getAssociatedObject(self, NFBMediaCoordinatorKey);
    if (coordinator && coordinator.pagingSource == self) return YES;
    return %orig;
}
%end

%hook TFNDataViewController
- (void)viewDidLayoutSubviews {
    %orig;
    NFBProfileMediaCoordinator* coordinator = objc_getAssociatedObject(self, NFBMediaCoordinatorKey);
    if (coordinator && self == coordinator.displayVC && !CGRectIsEmpty(self.view.bounds)) {
        coordinator.photoSourceVC.view.frame = self.view.bounds;
        coordinator.videoSourceVC.view.frame = self.view.bounds;
        [self.view sendSubviewToBack:coordinator.photoSourceVC.view];
        [self.view sendSubviewToBack:coordinator.videoSourceVC.view];
    }
}

- (void)_tfn_dynamic_didPullToLoadTop:(id)sender {
    NFBProfileMediaCoordinator* coordinator = objc_getAssociatedObject(self, NFBMediaCoordinatorKey);
    if (coordinator && self == coordinator.displayVC) {
        [coordinator refreshAll:sender];
        return;
    }
    %orig;
}

- (void)loadTop:(id)sender {
    NFBProfileMediaCoordinator* coordinator = objc_getAssociatedObject(self, NFBMediaCoordinatorKey);
    if (coordinator && self == coordinator.displayVC) {
        [coordinator refreshAll:sender];
        return;
    }
    %orig;
}

- (void)loadBottom:(id)sender {
    NFBProfileMediaCoordinator* coordinator = objc_getAssociatedObject(self, NFBMediaCoordinatorKey);
    if (coordinator && self == coordinator.displayVC) {
        [coordinator driveBottleneckNow];
        return;
    }
    %orig;
}
%end
