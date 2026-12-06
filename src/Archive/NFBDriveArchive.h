#import <UIKit/UIKit.h>

typedef NS_ENUM(NSInteger, NFBArchivePostState) {
    NFBArchivePostStateNone = 0,
    NFBArchivePostStateQueued = 1,
    NFBArchivePostStateComplete = 2,
    NFBArchivePostStatePaused = 3,
    NFBArchivePostStateFailed = 4,
    NFBArchivePostStateRemoving = 5,
};

extern NSString * const NFBDriveArchiveChangedNotification;

void NFBArchivePost(UIViewController *presenter, id status);
UIViewController *NFBArchiveGallery(void);
void NFBArchiveProfile(UIViewController *presenter, id author,
                       UIViewController *(^photos)(void), UIViewController *(^videos)(void));
void NFBArchiveCaptureSections(id controller, NSArray *sections);

NFBArchivePostState NFBArchiveStateForStatusID(unsigned long long statusID);
NFBArchivePostState NFBArchiveStateForStatus(id status);
NSUInteger NFBArchiveAuthorArchivedCount(NSString *authorID);
void NFBShowArchiveToast(NSString *text, NSString *symbolName, UIColor *tintColor, BOOL openTasksOnTap);
