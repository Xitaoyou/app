//
// ProfileMedia.x
// Expand X's unmodified native Photos and Videos controllers under a single
// Media tab with a native-style "照片 | 视频" segmented switcher.
// Zero section merging or filtering: both timelines retain 100% of their
// native data, layout, adapters, cursors, and pagination behavior.
//

#import "HookHelpers.h"
#import "Archive/NFBDriveArchive.h"

static const void* NativeMediaPairKey = &NativeMediaPairKey;
static const void* NativeMediaFactoryKey = &NativeMediaFactoryKey;
static const void* NativeMediaConfiguredKey = &NativeMediaConfiguredKey;
static const void* NativeMediaSpacerAppliedKey = &NativeMediaSpacerAppliedKey;

static const CGFloat kNativeMediaSwitcherHeight = 44.0;

static id MediaValue(id object, SEL selector) {
    if (!object || ![object respondsToSelector:selector]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(object, selector);
}

static void MediaSetValue(id object, SEL selector, id value) {
    if (object && [object respondsToSelector:selector]) {
        ((void (*)(id, SEL, id))objc_msgSend)(object, selector, value);
    }
}

static void MediaSetBool(id object, SEL selector, BOOL value) {
    if (object && [object respondsToSelector:selector]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(object, selector, value);
    }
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

static UIViewController* NativeMediaFindHeaderViewController(UIViewController* root) {
    Class headerClass = objc_getClass("T1ProfileHeaderViewController");
    if (!headerClass || !root) return nil;
    if ([root isKindOfClass:headerClass]) return root;
    for (UIViewController* child in root.childViewControllers) {
        UIViewController* found = NativeMediaFindHeaderViewController(child);
        if (found) return found;
    }
    return nil;
}

@interface NFBProfileMediaSwitcher : NSObject
@property (nonatomic, weak) UIViewController* photos;
@property (nonatomic, weak) UIViewController* videos;
@property (nonatomic, strong) UIView* barContainer;
@property (nonatomic, strong) UIView* bottomHairline;
@property (nonatomic, strong) UISegmentedControl* segmentedControl;
@property (nonatomic) NSInteger selectedIndex;
@property (nonatomic) BOOL visible;
@property (nonatomic) BOOL videosLoadedOnce;
- (void)setupUI;
- (void)layoutSwitcher;
- (void)selectSegment:(NSInteger)index;
@end

@implementation NFBProfileMediaSwitcher

- (void)setupUI {
    UIViewController* photos = self.photos;
    if (!photos || self.barContainer) return;

    UIView* bar = [[UIView alloc] initWithFrame:CGRectMake(0, 0, photos.view.bounds.size.width, kNativeMediaSwitcherHeight)];
    bar.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    bar.backgroundColor = UIColor.systemBackgroundColor;

    UIView* hairline = [[UIView alloc] initWithFrame:CGRectMake(0, kNativeMediaSwitcherHeight - 0.5, photos.view.bounds.size.width, 0.5)];
    hairline.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleTopMargin;
    hairline.backgroundColor = UIColor.separatorColor;
    [bar addSubview:hairline];

    UISegmentedControl* seg = [[UISegmentedControl alloc] initWithItems:@[@"照片", @"视频"]];
    seg.selectedSegmentIndex = 0;
    seg.translatesAutoresizingMaskIntoConstraints = NO;
    [seg addTarget:self action:@selector(segmentChanged:) forControlEvents:UIControlEventValueChanged];
    [bar addSubview:seg];

    [NSLayoutConstraint activateConstraints:@[
        [seg.leadingAnchor constraintEqualToAnchor:bar.leadingAnchor constant:16.0],
        [seg.trailingAnchor constraintEqualToAnchor:bar.trailingAnchor constant:-16.0],
        [seg.centerYAnchor constraintEqualToAnchor:bar.centerYAnchor],
        [seg.heightAnchor constraintEqualToConstant:30.0],
    ]];

    [photos.view addSubview:bar];
    self.barContainer = bar;
    self.bottomHairline = hairline;
    self.segmentedControl = seg;
    self.selectedIndex = 0;
    [self ensureTableSpacerForController:photos];
    [self ensureTableSpacerForController:self.videos];
}

- (void)ensureTableSpacerForController:(UIViewController*)controller {
    UIScrollView* scroll = NativeMediaScrollView(controller);
    if (![scroll isKindOfClass:[UITableView class]]) return;
    UITableView* table = (UITableView*)scroll;
    if (objc_getAssociatedObject(table, NativeMediaSpacerAppliedKey)) return;
    if (!table.tableHeaderView) {
        UIView* spacer = [[UIView alloc] initWithFrame:CGRectMake(0, 0, MAX(1.0, table.bounds.size.width), kNativeMediaSwitcherHeight)];
        spacer.backgroundColor = UIColor.clearColor;
        spacer.userInteractionEnabled = NO;
        table.tableHeaderView = spacer;
        objc_setAssociatedObject(table, NativeMediaSpacerAppliedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

- (void)segmentChanged:(UISegmentedControl*)sender {
    [self selectSegment:sender.selectedSegmentIndex];
}

- (void)selectSegment:(NSInteger)index {
    if (index != 0 && index != 1) return;
    self.selectedIndex = index;
    if (self.segmentedControl.selectedSegmentIndex != index) {
        self.segmentedControl.selectedSegmentIndex = index;
    }

    UIViewController* photos = self.photos;
    UIViewController* videos = self.videos;
    UIScrollView* photoScroll = NativeMediaScrollView(photos);
    UIScrollView* videoScroll = NativeMediaScrollView(videos);
    SEL scrollEventsSelector = @selector(setTfn_sendContentScrollEventsToParentViewController:);

    if (index == 0) {
        videos.view.hidden = YES;
        videos.view.userInteractionEnabled = NO;
        videos.view.accessibilityElementsHidden = YES;
        if (photoScroll) {
            photoScroll.userInteractionEnabled = YES;
            photoScroll.scrollsToTop = YES;
        }
        if (videoScroll) {
            videoScroll.scrollsToTop = NO;
        }
        MediaSetBool(videos, scrollEventsSelector, NO);
        MediaSetBool(photos, scrollEventsSelector, YES);
    } else {
        if (videos) {
            videos.view.frame = photos.view.bounds;
            videos.view.hidden = NO;
            videos.view.alpha = 1.0;
            videos.view.userInteractionEnabled = YES;
            videos.view.accessibilityElementsHidden = NO;
            if (photoScroll && videos.view.superview == photos.view) {
                [photos.view insertSubview:videos.view aboveSubview:photoScroll];
            } else {
                [photos.view bringSubviewToFront:videos.view];
            }
        }
        if (photoScroll) {
            photoScroll.userInteractionEnabled = NO;
            photoScroll.scrollsToTop = NO;
        }
        if (videoScroll) {
            videoScroll.scrollsToTop = YES;
        }
        MediaSetBool(photos, scrollEventsSelector, NO);
        MediaSetBool(videos, scrollEventsSelector, YES);

        [self ensureTableSpacerForController:videos];
        [self syncVideoInsets];

        if (!self.videosLoadedOnce) {
            self.videosLoadedOnce = YES;
            NSArray* sections = MediaValue(videos, @selector(sections));
            if (sections.count == 0 && !NativeMediaIsLoading(videos)) {
                SEL loadTop = @selector(loadTop:);
                if ([videos respondsToSelector:loadTop]) {
                    ((void (*)(id, SEL, id))objc_msgSend)(videos, loadTop, nil);
                }
            }
        }
    }

    [self layoutSwitcher];
}

- (void)syncVideoInsets {
    UIScrollView* photoScroll = NativeMediaScrollView(self.photos);
    UIScrollView* videoScroll = NativeMediaScrollView(self.videos);
    if (!photoScroll || !videoScroll) return;
    if (photoScroll.contentInset.top > 0 && videoScroll.contentInset.top < photoScroll.contentInset.top) {
        UIEdgeInsets inset = videoScroll.contentInset;
        inset.top = photoScroll.contentInset.top;
        videoScroll.contentInset = inset;
        UIEdgeInsets indicator = videoScroll.scrollIndicatorInsets;
        indicator.top = photoScroll.scrollIndicatorInsets.top;
        videoScroll.scrollIndicatorInsets = indicator;
        if (videoScroll.contentOffset.y > -inset.top) {
            [videoScroll setContentOffset:CGPointMake(videoScroll.contentOffset.x, -inset.top) animated:NO];
        }
    }
}

- (void)layoutSwitcher {
    UIViewController* photos = self.photos;
    UIViewController* videos = self.videos;
    if (!photos || !photos.viewIfLoaded) return;

    [self ensureTableSpacerForController:photos];
    if (videos) {
        if (!CGRectIsEmpty(photos.view.bounds)) {
            videos.view.frame = photos.view.bounds;
        }
        [self ensureTableSpacerForController:videos];
    }

    if (self.selectedIndex == 1) {
        [self syncVideoInsets];
    }

    if (!self.barContainer) return;

    UIScrollView* photoScroll = NativeMediaScrollView(photos);
    UIScrollView* activeScroll = (self.selectedIndex == 1 ? NativeMediaScrollView(videos) : nil) ?: photoScroll;
    if (photoScroll.backgroundColor && ![photoScroll.backgroundColor isEqual:UIColor.clearColor]) {
        self.barContainer.backgroundColor = photoScroll.backgroundColor;
    } else if (photos.view.backgroundColor && ![photos.view.backgroundColor isEqual:UIColor.clearColor]) {
        self.barContainer.backgroundColor = photos.view.backgroundColor;
    }

    CGFloat barY = photos.view.safeAreaInsets.top;
    UIViewController* profile = photos;
    Class profileClass = objc_getClass("T1ProfileViewController");
    while (profile && (!profileClass || ![profile isKindOfClass:profileClass])) {
        profile = profile.parentViewController;
    }
    UIViewController* headerVC = NativeMediaFindHeaderViewController(profile);
    if (headerVC && headerVC.viewIfLoaded.window && photos.view.window) {
        CGRect converted = [photos.view convertRect:headerVC.view.bounds fromView:headerVC.view];
        barY = CGRectGetMaxY(converted);
    } else if (activeScroll) {
        barY = MAX(photos.view.safeAreaInsets.top, activeScroll.scrollIndicatorInsets.top);
    }

    CGFloat minY = photos.view.safeAreaInsets.top;
    CGFloat maxY = MAX(minY, photos.view.bounds.size.height - kNativeMediaSwitcherHeight - 44.0);
    barY = MIN(maxY, MAX(minY, barY));

    self.barContainer.frame = CGRectMake(0, barY, photos.view.bounds.size.width, kNativeMediaSwitcherHeight);
    [photos.view bringSubviewToFront:self.barContainer];
}

@end

// Keep Timeline.x from filtering native Photos/Videos timelines inside Media,
// while still feeding raw sections to NFBArchiveCaptureSections for Drive scan.
NSArray* BHProfileMediaNativeSections(id controller, NSArray* sections) {
    NFBArchiveCaptureSections(controller, sections);
    NFBProfileMediaSwitcher* switcher = objc_getAssociatedObject(controller, NativeMediaPairKey);
    return switcher ? (sections ?: @[]) : nil;
}

void BHProfileMediaWillApplySections(id controller) {}
void BHProfileMediaDidApplySections(id controller) {}
id BHProfileMediaReconfigureIdentifiers(NSArray* sections, id nativeIdentifiers) {
    return nativeIdentifiers;
}

static UIViewController* NativeMediaViewController(id (^photosFactory)(void),
                                                  id (^videosFactory)(void)) {
    UIViewController* photos = photosFactory();
    UIViewController* videos = videosFactory();
    Class dataClass = objc_getClass("T1URTViewController");
    if (!dataClass || ![photos isKindOfClass:dataClass] || ![videos isKindOfClass:dataClass] ||
        photos == videos) return photos;

    NFBProfileMediaSwitcher* switcher = [NFBProfileMediaSwitcher new];
    switcher.photos = photos;
    switcher.videos = videos;
    objc_setAssociatedObject(photos, NativeMediaPairKey, switcher, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(videos, NativeMediaPairKey, switcher, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    MediaSetBool(videos, @selector(setTfn_sendContentScrollEventsToParentViewController:), NO);

    [photos addChildViewController:videos];
    [photos loadViewIfNeeded];
    [videos loadViewIfNeeded];
    videos.view.frame = photos.view.bounds;
    videos.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    videos.view.hidden = YES;
    videos.view.userInteractionEnabled = NO;
    videos.view.accessibilityElementsHidden = YES;
    [photos.view insertSubview:videos.view atIndex:0];
    [videos didMoveToParentViewController:photos];

    [switcher setupUI];
    [switcher layoutSwitcher];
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

%hook T1URTViewController
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    NFBProfileMediaSwitcher* switcher = objc_getAssociatedObject(self, NativeMediaPairKey);
    if (self != switcher.photos) return;
    switcher.visible = YES;
    [switcher layoutSwitcher];
}

- (void)viewWillDisappear:(BOOL)animated {
    NFBProfileMediaSwitcher* switcher = objc_getAssociatedObject(self, NativeMediaPairKey);
    if (self == switcher.photos) switcher.visible = NO;
    %orig;
}

- (void)scrollViewDidScroll:(UIScrollView*)scrollView {
    %orig;
    NFBProfileMediaSwitcher* switcher = objc_getAssociatedObject(self, NativeMediaPairKey);
    if (switcher) [switcher layoutSwitcher];
}

- (BOOL)isVisible {
    NFBProfileMediaSwitcher* switcher = objc_getAssociatedObject(self, NativeMediaPairKey);
    if (switcher) {
        return switcher.visible &&
               ((self == switcher.photos && switcher.selectedIndex == 0) ||
                (self == switcher.videos && switcher.selectedIndex == 1));
    }
    return %orig;
}
%end

%hook TFNDataViewController
- (void)viewDidLayoutSubviews {
    %orig;
    NFBProfileMediaSwitcher* switcher = objc_getAssociatedObject(self, NativeMediaPairKey);
    if (switcher && (self == switcher.photos || self == switcher.videos)) {
        [switcher layoutSwitcher];
    }
}
%end
