//
//  MediaDownloads.x
//  NeoFreeBird
//

#import <objc/runtime.h>
#import "HookHelpers.h"
#import "Archive/NFBDriveArchive.h"

static NSURL* nfbLastCapturedVoiceURL = nil;

static BOOL IsVoiceMediaURL(NSURL* url) {
    if (url == nil) {
        return NO;
    }
    if ([url.path containsString:@"/decrypted-media-v2/"]) {
        return YES;
    }
    static NSSet* audioExtensions = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        audioExtensions = [NSSet setWithArray:@[@"m4a", @"aac", @"caf", @"wav", @"mp3"]];
    });
    return [audioExtensions containsObject:url.pathExtension.lowercaseString];
}

static void CaptureVoiceURL(NSURL* url, NSString* source) {
    if (![BHTSettings boolForKey:@"download_voice_messages"]) {
        return;
    }
    BOOL kept = IsVoiceMediaURL(url);
    NSLog(@"[NFB] voice capture (%@) %@: %@", source, kept ? @"kept" : @"ignored", url);
    if (kept) {
        nfbLastCapturedVoiceURL = url;
    }
}

%hook AVURLAsset
- (id)initWithURL:(NSURL*)url options:(NSDictionary*)options {
    CaptureVoiceURL(url, @"AVURLAsset");
    return %orig;
}
%end

// AVAudioPlayer is covered as well as AVURLAsset because the Chat stack no
// longer has to build an AVPlayer to play a short local note.
%hook AVAudioPlayer
- (id)initWithContentsOfURL:(NSURL*)url error:(NSError**)outError {
    CaptureVoiceURL(url, @"AVAudioPlayer");
    return %orig;
}
- (id)initWithContentsOfURL:(NSURL*)url
               fileTypeHint:(NSString*)utiString
                      error:(NSError**)outError {
    CaptureVoiceURL(url, @"AVAudioPlayer/fileTypeHint");
    return %orig;
}
%end

// DM voice notes are pre-decrypted straight to disk (Documents/dm/.../
// decrypted-media-v2/.../*.m4a), so the captured URL is normally a local
// file URL already -- just copy it out and hand it to the share sheet. The
// network branch is kept as a fallback in case that ever changes.
static void DownloadVoiceMessage(NSURL* sourceURL) {
    NSString* extension = sourceURL.pathExtension.length ? sourceURL.pathExtension : @"m4a";
    NSURL* destination = [[NSURL fileURLWithPath:NSTemporaryDirectory()]
        URLByAppendingPathComponent:[NSString
                                        stringWithFormat:@"%@.%@", NSUUID.UUID.UUIDString, extension]];

    if (sourceURL.isFileURL) {
        NSError* copyError = nil;
        [[NSFileManager defaultManager] copyItemAtURL:sourceURL toURL:destination error:&copyError];
        if (copyError) {
            NSLog(@"[NFB] DownloadVoiceMessage copy failed: %@", copyError);
            return;
        }
        [BHTManager showSaveVC:destination];
        return;
    }

    TFNHUD* hud = [[objc_getClass("TFNHUD") alloc]
        initWithText:[[BHTBundle sharedBundle]
                         localizedStringForKey:@"DOWNLOAD_LIVE_ACTIVITY_DOWNLOADING"]];
    [hud show];
    NSURLSessionDownloadTask* task = [[NSURLSession sharedSession]
        downloadTaskWithURL:sourceURL
          completionHandler:^(NSURL* location, NSURLResponse* response, NSError* error) {
              dispatch_async(dispatch_get_main_queue(), ^{
                  [hud hide];
                  if (!location || error) {
                      return;
                  }
                  NSError* moveError = nil;
                  [[NSFileManager defaultManager] moveItemAtURL:location toURL:destination error:&moveError];
                  if (moveError) {
                      return;
                  }
                  [BHTManager showSaveVC:destination];
              });
          }];
    [task resume];
}

// MARK: - DM video download

// The DM UI is Swift now: media messages live in DMConversation.MessageAttachmentView,
// which hosts a shared TweetMediaAttachments media view exposing its models through
// -inlineMediaInfos. Collect the entities from whichever descendant carries them.
static NSArray* DMVideoEntities(UIView* attachmentView) {
    NSMutableArray* entities = [NSMutableArray new];

    EnumerateSubviewsRecursively(attachmentView, ^(UIView* view) {
        if (![view respondsToSelector:@selector(inlineMediaInfos)]) {
            return;
        }

        for (TFSTwitterMediaInfo* info in
             [(_TtC21TweetMediaAttachments14MultiMediaView*)view inlineMediaInfos]) {
            TFSTwitterEntityMedia* media = info.mediaEntity;
            if (media.videoInfo.variants.count > 0) {
                [entities addObject:media];
            }
        }
    });

    return [entities copy];
}

%hook _TtC14DMConversation21MessageAttachmentView
%property (nonatomic, strong) UIContextMenuInteraction* downloadMenuInteraction;
%property (nonatomic, strong) DownloadInlineButton* downloadHandler;
- (void)layoutSubviews {
    %orig;

    if ([BHTSettings boolForKey:@"download_videos"] && self.downloadMenuInteraction == nil) {
        self.downloadMenuInteraction = [[UIContextMenuInteraction alloc] initWithDelegate:self];
        [self addInteraction:self.downloadMenuInteraction];
    }
}
%new
- (UIContextMenuConfiguration*)contextMenuInteraction:(UIContextMenuInteraction*)interaction
                       configurationForMenuAtLocation:(CGPoint)location {
    NSArray* videoEntities = DMVideoEntities(self);
    if (videoEntities.count == 0) {
        return nil;
    }

    return [UIContextMenuConfiguration
        configurationWithIdentifier:nil
                    previewProvider:nil
                     actionProvider:^UIMenu* _Nullable(
                         NSArray<UIMenuElement*>* _Nonnull suggestedActions) {
                         UIAction* saveAction = [UIAction
                             actionWithTitle:
                                 [[BHTBundle sharedBundle]
                                     localizedTwitterStringForKey:@"DOWNLOAD_ACTIVITY_VIEW_LABEL"]
                                       image:[UIImage systemImageNamed:@"square.and.arrow.down"]
                                  identifier:nil
                                     handler:^(__kindof UIAction* _Nonnull action) {
                                         if (self.downloadHandler == nil) {
                                             self.downloadHandler = [%c(DownloadInlineButton) new];
                                         }
                                         [self.downloadHandler
                                             presentDownloadOptionsForMediaEntities:videoEntities];
                                     }];
                         return [UIMenu menuWithTitle:@"" children:@[saveAction]];
                     }];
}
%end

// MARK: - Chat voice bubble
//
// The audio view sits inside MessageAttachmentView but carries its own gesture
// rather than sharing the video download menu above, so that a long press on a
// voice note wins over the stock chat context menu.

static const void* kVoiceDownloadLongPressKey = &kVoiceDownloadLongPressKey;

static UILongPressGestureRecognizer* VoiceDownloadLongPressRecognizer(UIView* view) {
    return objc_getAssociatedObject(view, kVoiceDownloadLongPressKey);
}

static void SetVoiceDownloadLongPressRecognizer(UIView* view,
                                                UILongPressGestureRecognizer* recognizer) {
    objc_setAssociatedObject(view, kVoiceDownloadLongPressKey, recognizer,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

%hook _TtC6ChatUI26MessageAttachmentAudioView

- (void)layoutSubviews {
    %orig;

    if (![BHTSettings boolForKey:@"download_voice_messages"] ||
        VoiceDownloadLongPressRecognizer(self) != nil) {
        return;
    }

    UILongPressGestureRecognizer* longPress = [[UILongPressGestureRecognizer alloc]
        initWithTarget:self
                action:@selector(nfb_handleVoiceDownloadLongPress:)];
    longPress.minimumPressDuration = 0.5;
    longPress.numberOfTouchesRequired = 2;
    longPress.cancelsTouchesInView = NO;

    [self addGestureRecognizer:longPress];
    SetVoiceDownloadLongPressRecognizer(self, longPress);
}

// The view overrides -gestureRecognizerShouldBegin: for its own waveform pan
// gesture, and UIKit routes that override through for *every* recognizer
// attached to the view -- ours included. Without this passthrough the long
// press installs cleanly and then never begins.
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer*)gestureRecognizer {
    if (gestureRecognizer == VoiceDownloadLongPressRecognizer(self)) {
        return YES;
    }
    return %orig;
}

%new
- (void)nfb_handleVoiceDownloadLongPress:(UILongPressGestureRecognizer*)recognizer {
    if (recognizer.state != UIGestureRecognizerStateBegan) {
        return;
    }

    NSURL* voiceURL = nfbLastCapturedVoiceURL;
    if (voiceURL == nil) {
        return;
    }

    TFNActionItem* downloadItem = [objc_getClass("TFNActionItem")
        actionItemWithTitle:[[BHTBundle sharedBundle]
                                localizedStringForKey:@"DOWNLOAD_ACTIVITY_VIEW_LABEL"]
                  imageName:@"arrow_down_circle_stroke"
                     action:^{
                         DownloadVoiceMessage(voiceURL);
                     }];

    TFNMenuSheetViewController* sheet = [[objc_getClass("TFNMenuSheetViewController") alloc]
        initWithActionItems:@[downloadItem]];

    [sheet tfnPresentedCustomPresentFromViewController:topMostController()
                                              animated:YES
                                            completion:nil];
}

%end

// MARK: - Upload custom voice

// Overwrites the recording at the attachment's existing file path, so the
// composer picks up the replacement without any model changes.
%hook T1MediaAttachmentsViewCell
%property (nonatomic, strong) UIButton* uploadButton;
- (void)updateCellElements {
    %orig;

    BOOL isVoiceRecording = [self.attachment isKindOfClass:%c(TTMAssetVoiceRecording)];

    if (isVoiceRecording && self.uploadButton == nil) {
        TFNButton* removeButton = [self valueForKey:@"_removeButton"];
        if (removeButton == nil) {
            return;
        }

        self.uploadButton = [UIButton buttonWithType:UIButtonTypeCustom];
        UIImageSymbolConfiguration* smallConfig =
            [UIImageSymbolConfiguration configurationWithScale:UIImageSymbolScaleSmall];
        UIImage* arrowUpImage = [UIImage systemImageNamed:@"arrow.up" withConfiguration:smallConfig];
        [self.uploadButton setImage:arrowUpImage forState:UIControlStateNormal];
        [self.uploadButton addTarget:self
                              action:@selector(handleUploadButton:)
                    forControlEvents:UIControlEventTouchUpInside];
        [self.uploadButton setTintColor:UIColor.labelColor];
        [self.uploadButton setBackgroundColor:[UIColor blackColor]];
        [self.uploadButton.layer setCornerRadius:29 / 2];
        [self.uploadButton setTranslatesAutoresizingMaskIntoConstraints:false];

        [self addSubview:self.uploadButton];
        [NSLayoutConstraint activateConstraints:@[
            [self.uploadButton.trailingAnchor constraintEqualToAnchor:removeButton.leadingAnchor
                                                             constant:-10],
            [self.uploadButton.topAnchor constraintEqualToAnchor:removeButton.topAnchor],
            [self.uploadButton.widthAnchor constraintEqualToConstant:29],
            [self.uploadButton.heightAnchor constraintEqualToConstant:29],
        ]];
    }

    self.uploadButton.hidden = !isVoiceRecording;
}
%new
- (void)handleUploadButton:(UIButton*)sender {
    UIImagePickerController* videoPicker = [[UIImagePickerController alloc] init];
    videoPicker.mediaTypes = @[(NSString*)kUTTypeMovie];
    videoPicker.delegate = self;

    [topMostController() presentViewController:videoPicker animated:YES completion:nil];
}
%new
- (void)imagePickerController:(UIImagePickerController*)picker
    didFinishPickingMediaWithInfo:(NSDictionary<UIImagePickerControllerInfoKey, id>*)info {
    NSURL* videoURL = info[UIImagePickerControllerMediaURL];
    TTMAssetVoiceRecording* attachment = self.attachment;
    NSURL* recorder_url = [NSURL fileURLWithPath:attachment.filePath];

    if (recorder_url != nil) {
        NSFileManager* fileManager = [NSFileManager defaultManager];

        NSError* error = nil;
        if ([fileManager fileExistsAtPath:[recorder_url path]]) {
            [fileManager removeItemAtURL:recorder_url error:&error];
            if (error) {
                NSLog(@"[NFB] Error removing existing file: %@", error);
            }
        }

        [fileManager copyItemAtURL:videoURL toURL:recorder_url error:&error];
        if (error) {
            NSLog(@"[NFB] Error copying file: %@", error);
        }
    }

    [picker dismissViewControllerAnimated:true completion:nil];
}
%new
- (void)imagePickerControllerDidCancel:(UIImagePickerController*)picker {
    [picker dismissViewControllerAnimated:true completion:nil];
}
%end

// MARK: - Save tweet as an image

%hook TTAStatusInlineShareButton
- (void)didLongPressActionButton:(UILongPressGestureRecognizer*)gestureRecognizer {
    if ([BHTSettings boolForKey:@"tweet_to_image"]) {
        if (gestureRecognizer.state == UIGestureRecognizerStateBegan) {
            UIView* statusView = self.superview;
            while (statusView && ![statusView respondsToSelector:@selector(eventHandler)]) {
                statusView = statusView.superview;
            }

            UIView* tweetView = nil;
            id eventHandler = [(T1StandardStatusView*)statusView eventHandler];
            if ([eventHandler isKindOfClass:UIView.class]) {
                tweetView = eventHandler;
            }

            if (tweetView == nil) {
                UIView* ancestor = self.superview;
                while (ancestor && ![ancestor isKindOfClass:UITableViewCell.class] &&
                       ![ancestor isKindOfClass:UICollectionViewCell.class]) {
                    ancestor = ancestor.superview;
                }
                tweetView = ancestor;
            }

            if (tweetView == nil) {
                return %orig;
            }

            UIImage* tweetImage = imageFromView(tweetView);
            NSData* pngData = UIImagePNGRepresentation(tweetImage);
            NSURL* pngURL = [[NSURL fileURLWithPath:NSTemporaryDirectory()]
                URLByAppendingPathComponent:[NSString
                                                stringWithFormat:@"%@.png", [[NSUUID UUID] UUIDString]]];
            [pngData writeToURL:pngURL atomically:YES];
            UIActivityViewController* acVC =
                [[UIActivityViewController alloc] initWithActivityItems:@[pngURL]
                                                  applicationActivities:nil];
            if (is_iPad()) {
                acVC.popoverPresentationController.sourceView = self;
                acVC.popoverPresentationController.sourceRect = self.frame;
            }
            [topMostController() presentViewController:acVC animated:true completion:nil];
            return;
        }
    }
    return %orig;
}
%end

// MARK: - Post sharing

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
            id ivarVal = nfb_objectIvar(card, ivarName.UTF8String);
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

static NSArray* NFBInjectDriveActionIfNeeded(NSArray* items, id targetStatus, UIViewController* presenter) {
    if (!targetStatus || !%c(TFNActionItem)) return items;
    for (id existing in items) {
        if ([existing respondsToSelector:@selector(title)]) {
            NSString* title = ((id (*)(id, SEL))objc_msgSend)(existing, @selector(title));
            if ([title isKindOfClass:NSString.class] &&
                ([title containsString:@"Drive"] || [title containsString:@"云收藏"])) return items;
        }
    }
    NFBArchivePostState state = NFBArchiveStateForStatus(targetStatus);
    __weak UIViewController* weakPresenter = presenter;
    TFNActionItem* archiveItem = [%c(TFNActionItem)
        actionItemWithTitle:NFBDriveActionTitle(state, NO)
                  imageName:NFBDriveActionIcon(state)
                     action:^{
            dispatch_async(dispatch_get_main_queue(), ^{
                UIViewController* controller = weakPresenter;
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
                } else {
                    [shown dismissViewControllerAnimated:YES completion:presentArchive];
                }
            });
        }];
    if (!archiveItem) return items;
    NSMutableArray* mutable = items ? [items mutableCopy] : [NSMutableArray array];
    [mutable insertObject:archiveItem atIndex:mutable.count ? mutable.count - 1 : 0];
    return [mutable copy];
}

// The recipient tray uses this action list for the buttons along its bottom edge.
%group NFBPostShareTray
%hook UIViewController
- (NSArray*)_t1_shareSheetInAppActionItemsForShareable:(id)shareable
                                              account:(id)account
                                          actionItems:(id)actionItems {
    NSArray* original = %orig;
    if (original && ![original isKindOfClass:NSArray.class]) return original;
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
            dispatch_async(dispatch_get_main_queue(), ^{
                UIViewController* controller = presenter;
                if (!controller.viewIfLoaded.window) controller = topMostController();
                if (!controller.viewIfLoaded.window) return;
                void (^afterDismissal)(void) = ^{
                    UIViewController* host = controller.viewIfLoaded.window ? controller : topMostController();
                    if (host.viewIfLoaded.window && !host.presentedViewController) {
                        NFBArchivePost(host, targetStatus);
                    }
                };

                UIViewController* shown = controller.presentedViewController;
                if (!shown) {
                    afterDismissal();
                } else if (shown.isBeingDismissed && shown.transitionCoordinator) {
                    [shown.transitionCoordinator animateAlongsideTransition:nil
                        completion:^(id<UIViewControllerTransitionCoordinatorContext> context) {
                            dispatch_async(dispatch_get_main_queue(), afterDismissal);
                        }];
                } else {
                    [shown dismissViewControllerAnimated:YES completion:afterDismissal];
                }
            });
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

// _t1_actionItemsForStatus:... is a category method on UIViewController, so the
// older post action sheet can keep its existing archive and download actions.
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
    if (archiveStatus && %c(TFNActionItem)) {
        NFBArchivePostState state = NFBArchiveStateForStatus(archiveStatus);
        __weak UIViewController* presenter = self;
        TFNActionItem* archiveItem = [%c(TFNActionItem)
            actionItemWithTitle:NFBDriveActionTitle(state, NO)
                      imageName:NFBDriveActionIcon(state)
                         action:^{
                dispatch_async(dispatch_get_main_queue(), ^{
                    UIViewController* controller = presenter;
                    if (!controller.viewIfLoaded.window) controller = topMostController();
                    if (controller.viewIfLoaded.window) NFBArchivePost(controller, archiveStatus);
                });
            }];
        if (archiveItem) {
            NSMutableArray* items = origItems ? [origItems mutableCopy] : [NSMutableArray array];
            [items insertObject:archiveItem atIndex:items.count ? items.count - 1 : 0];
            origItems = [items copy];
        }
    }

    if (![BHTSettings boolForKey:@"download_videos"] ||
        ![status respondsToSelector:@selector(entities)]) {
        return origItems;
    }

    NSArray* mediaEntities = [[status entities] media];
    BOOL hasVideo = NO;
    // mediaType 2 = GIF, 3 = video
    for (TFSTwitterEntityMedia* media in mediaEntities) {
        if ([media isKindOfClass:%c(TFSTwitterEntityMedia)] &&
            (media.mediaType == 2 || media.mediaType == 3)) {
            hasVideo = YES;
            break;
        }
    }
    if (!hasVideo) {
        return origItems;
    }

    static char downloaderKey;
    DownloadInlineButton* downloader = objc_getAssociatedObject(self, &downloaderKey);
    if (!downloader) {
        downloader = [%c(DownloadInlineButton) new];
        objc_setAssociatedObject(self, &downloaderKey, downloader, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    TFNActionItem* downloadItem = [%c(TFNActionItem)
        actionItemWithTitle:[[BHTBundle sharedBundle] localizedStringForKey:@"DOWNLOAD_VIDEOS_TITLE"]
                  imageName:@"arrow_down_circle_stroke"
                     action:^{
                         [downloader presentDownloadOptionsForMediaEntities:mediaEntities];
                     }];

    NSMutableArray* newItems = origItems ? [origItems mutableCopy] : [NSMutableArray array];
    NSUInteger insertIndex = newItems.count > 0 ? newItems.count - 1 : 0;
    [newItems insertObject:downloadItem atIndex:insertIndex];
    return newItems;
}
%end

// MARK: - Live Cloud Archive Native UI Indicators

extern UIColor* CurrentAccentColor(void);

typedef NS_ENUM(NSInteger, NFBArchiveIndicatorStyle) {
    NFBArchiveIndicatorStyleInlineIcon = 0,
    NFBArchiveIndicatorStyleFlatMeta = 1,
    NFBArchiveIndicatorStyleImmersiveGlass = 2,
};

@interface NFBArchiveStatusBadgeView : UIView
@property (nonatomic) NFBArchiveIndicatorStyle indicatorStyle;
@property (nonatomic, strong) UIVisualEffectView* blurView;
@property (nonatomic, strong) UIImageView* iconView;
@property (nonatomic, strong) UILabel* label;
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

- (instancetype)initWithStyle:(NFBArchiveIndicatorStyle)style {
    if ((self = [super initWithFrame:CGRectZero])) {
        _indicatorStyle = style;
        self.userInteractionEnabled = NO;
        self.accessibilityElementsHidden = YES;
        self.hidden = YES;

        if (style == NFBArchiveIndicatorStyleImmersiveGlass) {
            UIBlurEffect* blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark];
            _blurView = [[UIVisualEffectView alloc] initWithEffect:blur];
            _blurView.layer.cornerRadius = 11.0;
            _blurView.layer.masksToBounds = YES;
            [self addSubview:_blurView];
        }

        _iconView = [[UIImageView alloc] init];
        _iconView.contentMode = UIViewContentModeScaleAspectFit;
        [self addSubview:_iconView];

        if (style != NFBArchiveIndicatorStyleInlineIcon) {
            _label = [[UILabel alloc] init];
            _label.font = (style == NFBArchiveIndicatorStyleImmersiveGlass)
                ? [UIFont systemFontOfSize:12.0 weight:UIFontWeightMedium]
                : [UIFont systemFontOfSize:12.5 weight:UIFontWeightRegular];
            [self addSubview:_label];
        }

        [NFBActiveArchiveBadges() addObject:self];
    }
    return self;
}

- (void)refreshState {
    NFBArchivePostState state = NFBArchiveStateForStatusID(self.statusID);
    if (state == NFBArchivePostStateNone) {
        self.hidden = YES;
        return;
    }

    NSString* symbol = @"icloud";
    NSString* text = @"";
    UIColor* accent = CurrentAccentColor() ?: UIColor.systemBlueColor;
    UIColor* tint = accent;
    switch (state) {
        case NFBArchivePostStateComplete:
            symbol = @"checkmark.icloud.fill";
            text = @"已云收藏";
            tint = accent;
            break;
        case NFBArchivePostStateQueued:
            symbol = @"icloud.and.arrow.up";
            text = @"云收藏中";
            tint = accent;
            break;
        case NFBArchivePostStatePaused:
            symbol = @"pause.circle.fill";
            text = @"收藏已暂停";
            tint = UIColor.systemOrangeColor;
            break;
        case NFBArchivePostStateFailed:
            symbol = @"exclamationmark.icloud.fill";
            text = @"收藏失败";
            tint = UIColor.systemRedColor;
            break;
        case NFBArchivePostStateRemoving:
            symbol = @"trash.circle.fill";
            text = @"删除未完成";
            tint = UIColor.secondaryLabelColor;
            break;
        default:
            self.hidden = YES;
            return;
    }

    self.hidden = NO;
    self.iconView.image = [UIImage systemImageNamed:symbol];

    if (self.indicatorStyle == NFBArchiveIndicatorStyleInlineIcon) {
        self.iconView.tintColor = tint;
        self.bounds = CGRectMake(0, 0, 13.0, 13.0);
        self.iconView.frame = self.bounds;
        return;
    }

    if (self.indicatorStyle == NFBArchiveIndicatorStyleFlatMeta) {
        self.iconView.tintColor = tint;
        self.label.text = text;
        self.label.textColor = tint;
        CGSize textSize = [text sizeWithAttributes:@{NSFontAttributeName: self.label.font}];
        CGFloat width = ceil(textSize.width) + 18.0;
        CGFloat height = 18.0;
        self.bounds = CGRectMake(0, 0, width, height);
        self.iconView.frame = CGRectMake(0.0, 2.5, 13.0, 13.0);
        self.label.frame = CGRectMake(17.0, 0.0, width - 17.0, height);
        return;
    }

    // Immersive frosted dark glass
    UIColor* glassTint = (state == NFBArchivePostStateComplete || state == NFBArchivePostStateQueued)
        ? UIColor.whiteColor : tint;
    self.iconView.tintColor = glassTint;
    self.label.text = text;
    self.label.textColor = UIColor.whiteColor;
    CGSize textSize = [text sizeWithAttributes:@{NSFontAttributeName: self.label.font}];
    CGFloat width = ceil(textSize.width) + 28.0;
    CGFloat height = 22.0;
    self.bounds = CGRectMake(0, 0, width, height);
    self.blurView.frame = self.bounds;
    self.iconView.frame = CGRectMake(8.0, 4.5, 13.0, 13.0);
    self.label.frame = CGRectMake(24.0, 0.0, width - 30.0, height);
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

static NFBArchiveStatusBadgeView* NFBStatusBadgeForView(UIView* host, NFBArchiveIndicatorStyle style) {
    NFBArchiveStatusBadgeView* badge = objc_getAssociatedObject(host, NFBStatusBadgeKey);
    if (!badge) {
        badge = [[NFBArchiveStatusBadgeView alloc] initWithStyle:style];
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
        id ivarVM = nfb_objectIvar(current, "viewModel");
        if (ivarVM) return ivarVM;
        current = current.superview;
    }
    return nil;
}

static void NFBUpdateShareButtonBadge(UIView* shareButton) {
    NFBArchiveStatusBadgeView* badge = NFBStatusBadgeForView(shareButton, NFBArchiveIndicatorStyleInlineIcon);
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

%hook T1ConversationFocalStatusView
- (void)layoutSubviews {
    %orig;
    NFBArchiveStatusBadgeView* badge = NFBStatusBadgeForView(self, NFBArchiveIndicatorStyleFlatMeta);
    [badge applyStatus:NFBStatusViewModelFromView(self)];
    if (badge.hidden) return;
    CGSize size = badge.bounds.size;
    CGFloat x = MAX(12.0, self.bounds.size.width - size.width - 16.0);
    CGFloat y = MAX(8.0, self.bounds.size.height - size.height - 48.0);
    badge.frame = CGRectMake(x, y, size.width, size.height);
    [self bringSubviewToFront:badge];
}
%end

%hook T1TweetDetailsFocalStatusView
- (void)layoutSubviews {
    %orig;
    NFBArchiveStatusBadgeView* badge = NFBStatusBadgeForView(self, NFBArchiveIndicatorStyleFlatMeta);
    [badge applyStatus:NFBStatusViewModelFromView(self)];
    if (badge.hidden) return;
    CGSize size = badge.bounds.size;
    CGFloat x = MAX(12.0, self.bounds.size.width - size.width - 16.0);
    CGFloat y = MAX(8.0, self.bounds.size.height - size.height - 48.0);
    badge.frame = CGRectMake(x, y, size.width, size.height);
    [self bringSubviewToFront:badge];
}
%end

%hook T1ImmersiveViewController
- (void)viewWillLayoutSubviews {
    %orig;
    NFBArchiveStatusBadgeView* badge = NFBStatusBadgeForView(self.view, NFBArchiveIndicatorStyleImmersiveGlass);
    [badge applyStatus:NFBResolveImmersiveStatus(self)];
    if (badge.hidden) return;
    CGSize size = badge.bounds.size;
    badge.frame = CGRectMake(16.0, self.view.safeAreaInsets.top + 54.0, size.width, size.height);
    [self.view bringSubviewToFront:badge];
}
%end

%hook T1ImmersiveViewControllerV2
- (void)viewWillLayoutSubviews {
    %orig;
    NFBArchiveStatusBadgeView* badge = NFBStatusBadgeForView(self.view, NFBArchiveIndicatorStyleImmersiveGlass);
    [badge applyStatus:NFBResolveImmersiveStatus(self)];
    if (badge.hidden) return;
    CGSize size = badge.bounds.size;
    badge.frame = CGRectMake(16.0, self.view.safeAreaInsets.top + 54.0, size.width, size.height);
    [self.view bringSubviewToFront:badge];
}
%end

%ctor {
    %init;
    SEL shareActions = @selector(_t1_shareSheetInAppActionItemsForShareable:account:actionItems:);
    if (class_getInstanceMethod(UIViewController.class, shareActions) &&
        [objc_getClass("TFNActionItem") respondsToSelector:@selector(actionItemWithTitle:imageName:action:)]) {
        %init(NFBPostShareTray);
    }
}
