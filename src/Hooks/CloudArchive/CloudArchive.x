//
// CloudArchive.x
// Self-contained Google Drive cloud archive hooks on top of vanilla NeoFreeBird.
//
// Zero modifications to upstream MediaDownloads or Timeline hooks:
//   - Single-post & immersive player Google Drive archive menu items
//   - Profile header "归档全部媒体到 Google Drive" batch archive entry
//   - Read-only section capture for the profile archive scanner
//   - Compact 13pt cloud status icon on inline share buttons
//

#import "../HookHelpers.h"
#import "Archive/NFBDriveArchive.h"

// MARK: - Helpers

static id NFBValue(id object, SEL selector) {
    if (!object || ![object respondsToSelector:selector]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(object, selector);
}

static id NFBResolveArchivableStatusDepth(id candidate, NSUInteger depth) {
    if (!candidate || depth > 2) return nil;
    id model = unwrapDataViewItem(candidate);
    if (!model) return nil;
    if ([model respondsToSelector:@selector(statusID)] &&
        ([model respondsToSelector:@selector(fromUser)] ||
         [model respondsToSelector:@selector(author)] ||
         [model respondsToSelector:@selector(fromUserID)])) {
        return model;
    }
    for (NSString* key in @[@"status", @"statusViewModel", @"representedStatus",
                            @"viewModel", @"tweet", @"model", @"item"]) {
        SEL sel = NSSelectorFromString(key);
        if ([model respondsToSelector:sel]) {
            id nested = ((id (*)(id, SEL))objc_msgSend)(model, sel);
            id resolved = NFBResolveArchivableStatusDepth(nested, depth + 1);
            if (resolved) return resolved;
        }
    }
    return nil;
}

static id NFBResolveArchivableStatus(id candidate) {
    return NFBResolveArchivableStatusDepth(candidate, 0);
}

static UIViewController* NFBImmersiveControllerFrom(UIViewController* vc) {
    Class v1 = objc_getClass("T1ImmersiveViewController");
    Class v2 = objc_getClass("T1ImmersiveViewControllerV2");
    UIViewController* current = vc;
    while (current) {
        if ((v1 && [current isKindOfClass:v1]) || (v2 && [current isKindOfClass:v2])) {
            return current;
        }
        current = current.parentViewController;
    }
    return nil;
}

static id NFBResolveImmersiveStatus(UIViewController* vc) {
    UIViewController* immersive = NFBImmersiveControllerFrom(vc);
    if (!immersive) return nil;
    id resolved = NFBResolveArchivableStatus(immersive);
    if (resolved) return resolved;
    SEL cardSel = @selector(getCurrentCardView);
    if ([immersive respondsToSelector:cardSel]) {
        id card = ((id (*)(id, SEL))objc_msgSend)(immersive, cardSel);
        resolved = NFBResolveArchivableStatus(card);
        if (resolved) return resolved;
        for (NSString* ivarName in @[@"viewModel", @"statusViewModel", @"status", @"tweet"]) {
            id ivarVal = objectIvar(card, ivarName.UTF8String);
            resolved = NFBResolveArchivableStatus(ivarVal);
            if (resolved) return resolved;
        }
    }
    for (NSString* key in @[@"currentStatus", @"currentCardViewModel", @"currentStatusViewModel"]) {
        SEL sel = NSSelectorFromString(key);
        if ([immersive respondsToSelector:sel]) {
            id val = ((id (*)(id, SEL))objc_msgSend)(immersive, sel);
            resolved = NFBResolveArchivableStatus(val);
            if (resolved) return resolved;
        }
    }
    return nil;
}

static NSString* NFBDriveActionTitle(NFBArchivePostState state, BOOL compact) {
    switch (state) {
        case NFBArchivePostStateComplete:
            return compact ? @"已云收藏" : @"已云收藏（Google Drive）";
        case NFBArchivePostStateQueued:
            return compact ? @"云收藏中" : @"云收藏上传中（查看）";
        case NFBArchivePostStatePaused:
            return compact ? @"收藏已暂停" : @"云收藏已暂停（继续）";
        case NFBArchivePostStateFailed:
            return compact ? @"收藏失败" : @"云收藏失败（重试）";
        case NFBArchivePostStateRemoving:
            return compact ? @"删除未完成" : @"云收藏删除未完成";
        case NFBArchivePostStateNone:
        default:
            return compact ? @"收藏到 Drive" : @"收藏到 Google Drive";
    }
}

static NSString* NFBDriveActionIcon(NFBArchivePostState state) {
    return state == NFBArchivePostStateNone ? @"bookmark_stroke" : @"bookmark";
}

static void NFBPresentArchiveFrom(UIViewController* presenter, id targetStatus) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController* controller = presenter;
        if (!controller.viewIfLoaded.window) controller = topMostController();
        if (!controller.viewIfLoaded.window) return;

        void (^presentArchive)(void) = ^{
            UIViewController* host = controller.viewIfLoaded.window ? controller : topMostController();
            if (host.viewIfLoaded.window && !host.presentedViewController) {
                NFBArchivePost(host, targetStatus);
            }
        };

        UIViewController* shown = controller.presentedViewController;
        if (!shown) {
            presentArchive();
        } else if (shown.isBeingDismissed && shown.transitionCoordinator) {
            [shown.transitionCoordinator animateAlongsideTransition:nil
                completion:^(id<UIViewControllerTransitionCoordinatorContext> context) {
                    dispatch_async(dispatch_get_main_queue(), presentArchive);
                }];
        } else {
            [shown dismissViewControllerAnimated:YES completion:presentArchive];
        }
    });
}

static NSArray* NFBInjectDriveActionIfNeeded(NSArray* items, id targetStatus, UIViewController* presenter) {
    if (!targetStatus || !%c(TFNActionItem)) return items;
    for (id existing in items) {
        if ([existing respondsToSelector:@selector(title)]) {
            NSString* title = ((id (*)(id, SEL))objc_msgSend)(existing, @selector(title));
            if ([title isKindOfClass:[NSString class]] &&
                ([title containsString:@"Drive"] || [title containsString:@"云收藏"])) {
                return items;
            }
        }
    }
    NFBArchivePostState state = NFBArchiveStateForStatus(targetStatus);
    __weak UIViewController* weakPresenter = presenter;
    TFNActionItem* archiveItem = [%c(TFNActionItem)
        actionItemWithTitle:NFBDriveActionTitle(state, NO)
                  imageName:NFBDriveActionIcon(state)
                     action:^{
            NFBPresentArchiveFrom(weakPresenter, targetStatus);
        }];
    if (!archiveItem) return items;
    NSMutableArray* mutable = items ? [items mutableCopy] : [NSMutableArray array];
    [mutable insertObject:archiveItem atIndex:mutable.count ? mutable.count - 1 : 0];
    return [mutable copy];
}

// MARK: - Single-Post & Immersive Archive Menus

%group NFBCloudArchiveShareTray
%hook UIViewController
- (NSArray*)_t1_shareSheetInAppActionItemsForShareable:(id)shareable
                                              account:(id)account
                                          actionItems:(id)actionItems {
    NSArray* original = %orig;
    if (original && ![original isKindOfClass:[NSArray class]]) return original;
    id targetStatus = NFBResolveArchivableStatus(shareable) ?:
                      NFBResolveImmersiveStatus(self) ?:
                      NFBResolveImmersiveStatus(topMostController());
    if (!targetStatus) return original;

    NFBArchivePostState state = NFBArchiveStateForStatus(targetStatus);
    __weak UIViewController* presenter = self;
    TFNActionItem* archive = [%c(TFNActionItem)
        actionItemWithTitle:NFBDriveActionTitle(state, YES)
                  imageName:NFBDriveActionIcon(state)
                     action:^{
            NFBPresentArchiveFrom(presenter, targetStatus);
        }];
    if (!archive) return original;

    NSMutableArray* items = [original mutableCopy] ?: [NSMutableArray array];
    [items insertObject:archive atIndex:MIN((NSUInteger)1, items.count)];
    return [items copy];
}
%end
%end

%hook TFNMenuSheetViewController
- (instancetype)initWithTitle:(id)title actionItems:(NSArray*)actionItems {
    id target = NFBResolveImmersiveStatus(topMostController());
    if (target) {
        actionItems = NFBInjectDriveActionIfNeeded(actionItems, target, topMostController());
    }
    return %orig(title, actionItems);
}

- (instancetype)initWithActionItems:(NSArray*)actionItems {
    id target = NFBResolveImmersiveStatus(topMostController());
    if (target) {
        actionItems = NFBInjectDriveActionIfNeeded(actionItems, target, topMostController());
    }
    return %orig(actionItems);
}
%end

%hook UIViewController
- (NSArray*)_t1_actionItemsForStatus:(__unsafe_unretained id)status
                             account:(__unsafe_unretained id)account
                     shareableEntity:(__unsafe_unretained id)shareableEntity
                           entityURL:(__unsafe_unretained id)entityURL
                              source:(__unsafe_unretained id)source
                             options:(NSUInteger)options
                     scribeComponent:(__unsafe_unretained id)scribeComponent
                           doneBlock:(__unsafe_unretained id)doneBlock {
    NSArray* origItems = %orig;
    id archiveStatus = NFBResolveArchivableStatus(status) ?:
                       NFBResolveArchivableStatus(shareableEntity) ?:
                       NFBResolveImmersiveStatus(self) ?:
                       NFBResolveImmersiveStatus(topMostController());
    return NFBInjectDriveActionIfNeeded(origItems, archiveStatus, self);
}
%end

// MARK: - Profile Batch Archive Entry & Read-Only Scanner Capture

%hook T1ProfileHeaderViewController
- (NSArray*)profileMoreActionsBaseActionItemsWithSender:(id)sender {
    NSArray* original = %orig;
    UIViewController* profile = self;
    Class profileClass = objc_getClass("T1ProfileViewController");
    while (profile && ![profile isKindOfClass:profileClass]) profile = profile.parentViewController;
    id provider = NFBValue(profile, @selector(currentDisplayContentProvider));
    SEL photoFactory = @selector(_generatePhotoViewController);
    SEL videoFactory = @selector(_generateVideoViewController);
    if (![provider respondsToSelector:photoFactory] || ![provider respondsToSelector:videoFactory]) return original;

    id author = NFBValue(NFBValue(NFBValue(profile, @selector(viewModel)), @selector(userDataSource)), @selector(user));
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
                    NFBValue(controller, @selector(currentDisplayContentProvider)) != current) return;
                NFBArchiveProfile(controller, author, ^UIViewController*{
                    return NFBValue(current, photoFactory);
                }, ^UIViewController*{
                    return NFBValue(current, videoFactory);
                });
            });
        }];
    if (!archive) return original;
    return [(original ?: @[]) arrayByAddingObject:archive];
}
%end

%hook TFNItemsDataViewController
- (void)setSections:(NSArray*)sections restoreScrollPosition:(BOOL)restoreScrollPosition {
    NFBArchiveCaptureSections(self, sections);
    %orig;
}

- (void)updateSections:(NSArray*)sections
    reconfigureItemIdentifiers:(NSArray*)identifiers
              withRowAnimation:(long long)animation
                    completion:(id)completion {
    NFBArchiveCaptureSections(self, sections);
    %orig;
}
%end

// MARK: - Inline Share-Button Cloud Status Indicator

@interface NFBArchiveStatusBadgeView : UIView
@property (nonatomic, strong) UIImageView* iconView;
@property (nonatomic) unsigned long long statusID;
- (void)refreshState;
- (void)applyStatus:(id)status;
@end

static NSHashTable<NFBArchiveStatusBadgeView*>* NFBActiveArchiveBadges(void) {
    static NSHashTable* badges;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        badges = [NSHashTable weakObjectsHashTable];
        [NSNotificationCenter.defaultCenter addObserverForName:NFBDriveArchiveChangedNotification
                                                        object:nil
                                                         queue:NSOperationQueue.mainQueue
                                                    usingBlock:^(NSNotification* note) {
            for (NFBArchiveStatusBadgeView* badge in badges.allObjects) {
                [badge refreshState];
            }
        }];
    });
    return badges;
}

@implementation NFBArchiveStatusBadgeView

- (instancetype)init {
    if ((self = [super initWithFrame:CGRectZero])) {
        self.userInteractionEnabled = NO;
        self.accessibilityElementsHidden = YES;
        self.hidden = YES;

        _iconView = [[UIImageView alloc] init];
        _iconView.contentMode = UIViewContentModeScaleAspectFit;
        [self addSubview:_iconView];

        [NFBActiveArchiveBadges() addObject:self];
    }
    return self;
}

static UIColor* NFBResolveAccentColor(void) {
    Class settingsCls = objc_getClass("TAEColorSettings");
    if ([settingsCls respondsToSelector:@selector(sharedSettings)]) {
        id settings = ((id (*)(id, SEL))objc_msgSend)(settingsCls, @selector(sharedSettings));
        if ([settings respondsToSelector:@selector(currentColorPalette)]) {
            id info = ((id (*)(id, SEL))objc_msgSend)(settings, @selector(currentColorPalette));
            if ([info respondsToSelector:@selector(colorPalette)]) {
                id palette = ((id (*)(id, SEL))objc_msgSend)(info, @selector(colorPalette));
                if ([palette respondsToSelector:@selector(primaryColor)]) {
                    id color = ((id (*)(id, SEL))objc_msgSend)(palette, @selector(primaryColor));
                    if ([color isKindOfClass:[UIColor class]]) return (UIColor*)color;
                }
            }
        }
    }
    return UIColor.systemBlueColor;
}

- (void)refreshState {
    NFBArchivePostState state = NFBArchiveStateForStatusID(self.statusID);
    if (state == NFBArchivePostStateNone) {
        self.hidden = YES;
        return;
    }

    NSString* symbol = @"icloud";
    UIColor* accent = NFBResolveAccentColor();
    UIColor* tint = accent;
    switch (state) {
        case NFBArchivePostStateComplete:
            symbol = @"checkmark.icloud.fill";
            tint = accent;
            break;
        case NFBArchivePostStateQueued:
            symbol = @"icloud.and.arrow.up";
            tint = accent;
            break;
        case NFBArchivePostStatePaused:
            symbol = @"pause.circle.fill";
            tint = UIColor.systemOrangeColor;
            break;
        case NFBArchivePostStateFailed:
            symbol = @"exclamationmark.icloud.fill";
            tint = UIColor.systemRedColor;
            break;
        case NFBArchivePostStateRemoving:
            symbol = @"trash.circle.fill";
            tint = UIColor.secondaryLabelColor;
            break;
        default:
            self.hidden = YES;
            return;
    }

    self.hidden = NO;
    self.iconView.image = [UIImage systemImageNamed:symbol];
    self.iconView.tintColor = tint;
    self.bounds = CGRectMake(0, 0, 13.0, 13.0);
    self.iconView.frame = self.bounds;
}

- (void)applyStatus:(id)status {
    id resolved = NFBResolveArchivableStatus(status);
    unsigned long long sid = 0;
    if ([resolved respondsToSelector:@selector(statusID)]) {
        sid = ((unsigned long long (*)(id, SEL))objc_msgSend)(resolved, @selector(statusID));
    }
    if (sid != self.statusID) {
        self.statusID = sid;
    }
    [self refreshState];
}

@end

static const void* NFBStatusBadgeKey = &NFBStatusBadgeKey;

static NFBArchiveStatusBadgeView* NFBStatusBadgeForView(UIView* host) {
    if (!host) return nil;
    NFBArchiveStatusBadgeView* badge = objc_getAssociatedObject(host, NFBStatusBadgeKey);
    if (!badge) {
        badge = [[NFBArchiveStatusBadgeView alloc] init];
        [host addSubview:badge];
        objc_setAssociatedObject(host, NFBStatusBadgeKey, badge, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return badge;
}

static id NFBStatusViewModelFromView(UIView* view) {
    UIView* current = view;
    for (NSUInteger depth = 0; current && depth < 6; depth++) {
        if ([current respondsToSelector:@selector(viewModel)]) {
            id vm = ((id (*)(id, SEL))objc_msgSend)(current, @selector(viewModel));
            if (vm) return vm;
        }
        id ivarVM = objectIvar(current, "viewModel");
        if (ivarVM) return ivarVM;
        current = current.superview;
    }
    return nil;
}

static void NFBUpdateShareButtonBadge(UIView* shareButton) {
    NFBArchiveStatusBadgeView* badge = NFBStatusBadgeForView(shareButton);
    [badge applyStatus:NFBStatusViewModelFromView(shareButton)];
    if (badge.hidden) return;
    shareButton.clipsToBounds = NO;
    CGSize size = badge.bounds.size;
    badge.frame = CGRectMake(CGRectGetMidX(shareButton.bounds) + 3.0,
                             CGRectGetMidY(shareButton.bounds) - 12.0,
                             size.width, size.height);
    [shareButton bringSubviewToFront:badge];
}

%hook TTAStatusInlineShareButton
- (void)layoutSubviews {
    %orig;
    NFBUpdateShareButtonBadge(self);
}
%end

%hook T1StatusInlineActionsView
- (void)layoutSubviews {
    %orig;
    Class shareClass = %c(TTAStatusInlineShareButton);
    if (!shareClass) return;
    EnumerateSubviewsRecursively(self, ^(UIView* current) {
        if ([current isKindOfClass:shareClass]) {
            NFBUpdateShareButtonBadge(current);
        }
    });
}
%end

%hook TTAStatusInlineActionsView
- (void)layoutSubviews {
    %orig;
    Class shareClass = %c(TTAStatusInlineShareButton);
    if (!shareClass) return;
    EnumerateSubviewsRecursively(self, ^(UIView* current) {
        if ([current isKindOfClass:shareClass]) {
            NFBUpdateShareButtonBadge(current);
        }
    });
}
%end

%ctor {
    %init;
    SEL shareActions = @selector(_t1_shareSheetInAppActionItemsForShareable:account:actionItems:);
    if (class_getInstanceMethod(UIViewController.class, shareActions) &&
        [objc_getClass("TFNActionItem") respondsToSelector:@selector(actionItemWithTitle:imageName:action:)]) {
        %init(NFBCloudArchiveShareTray);
    }
}
