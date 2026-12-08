#import "NFBDriveArchive.h"
#import "NFBDriveAuth.h"
#import "Core/BHTManager.h"
#import "Headers/TFNHeaders.h"
#import <objc/message.h>
#import <objc/runtime.h>
#include <string.h>
#import "Hooks/HookHelpers.h"

NSString * const NFBDriveArchiveChangedNotification = @"NFBDriveArchiveChanged";
static NSString * const Changed = @"NFBDriveArchiveChanged";
static NSString * const OriginalPhotoPolicy = @"orig-v1";
static const NSUInteger ChunkSize = 4 * 1024 * 1024;
static UIViewController *ArchiveTaskList(void);

static const char *ReturnType(id object, SEL selector) {
    Method method = object ? class_getInstanceMethod(object_getClass(object), selector) : NULL;
    return method ? method_getTypeEncoding(method) : "";
}

static id ObjectValue(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    return ReturnType(object, selector)[0] == '@' ? ((id (*)(id, SEL))objc_msgSend)(object, selector) : nil;
}

static NSNumber *IntegerValue(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    switch (ReturnType(object, selector)[0]) {
        case 'B': return @(((BOOL (*)(id, SEL))objc_msgSend)(object, selector));
        case 'c': return @(((signed char (*)(id, SEL))objc_msgSend)(object, selector));
        case 'q': return @(((long long (*)(id, SEL))objc_msgSend)(object, selector));
        case 'Q': return @(((unsigned long long (*)(id, SEL))objc_msgSend)(object, selector));
        default: return nil;
    }
}

static NSString *StringValue(id object, NSArray<NSString *> *names) {
    for (NSString *name in names) {
        id value = ObjectValue(object, name);
        if ([value isKindOfClass:NSString.class]) return value;
        if ([value isKindOfClass:NSAttributedString.class]) return [value string];
    }
    return nil;
}

static NSString *SafeName(NSString *value, NSUInteger limit) {
    NSMutableCharacterSet *invalid = [NSMutableCharacterSet controlCharacterSet];
    [invalid addCharactersInString:@"<>:\"/\\|?*"];
    NSString *clean = [[value componentsSeparatedByCharactersInSet:invalid] componentsJoinedByString:@" "];
    clean = [clean stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (clean.length <= limit) return clean;
    NSRange last = [clean rangeOfComposedCharacterSequenceAtIndex:limit];
    return [clean substringToIndex:last.location];
}

static NSString *ArchiveNamePrefix(NSString *value, NSUInteger byteLimit) {
    NSUInteger end = 0, bytes = 0;
    while (end < value.length) {
        NSRange character = [value rangeOfComposedCharacterSequenceAtIndex:end];
        NSUInteger length = [[value substringWithRange:character] lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
        if (length > byteLimit - bytes) break;
        bytes += length;
        end = NSMaxRange(character);
    }
    return [[value substringToIndex:end] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

static NSURL *MediaURL(NSString *string) {
    NSURL *url = string.length ? [NSURL URLWithString:string] : nil;
    NSSet *hosts = [NSSet setWithArray:@[@"pbs.twimg.com", @"video.twimg.com"]];
    return [url.scheme isEqualToString:@"https"] && [hosts containsObject:url.host.lowercaseString] ? url : nil;
}

static NSURL *OriginalPhotoURL(NSURL *url) {
    if (![url.scheme isEqualToString:@"https"] || ![url.host.lowercaseString isEqualToString:@"pbs.twimg.com"] ||
        url.user || url.password || url.port) return nil;
    NSURLComponents *parts = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    NSArray *path = [parts.path componentsSeparatedByString:@"/"];
    if (path.count != 3 || ![path[1] isEqualToString:@"media"]) return nil;
    NSString *filename = [[path[2] componentsSeparatedByString:@":"] firstObject];
    NSString *format = filename.pathExtension.lowercaseString;
    NSString *identifier = format.length ? filename.stringByDeletingPathExtension : filename;
    NSCharacterSet *invalid = [[NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"] invertedSet];
    if (!identifier.length || [identifier rangeOfCharacterFromSet:invalid].location != NSNotFound) return nil;
    NSMutableArray<NSURLQueryItem *> *query = [NSMutableArray array];
    for (NSURLQueryItem *item in parts.queryItems) {
        if ([item.name isEqualToString:@"format"]) {
            if (item.value.length) format = item.value.lowercaseString;
        } else if (![item.name isEqualToString:@"name"]) {
            [query addObject:item];
        }
    }
    if ([format isEqualToString:@"jpeg"]) format = @"jpg";
    if (![@[@"jpg", @"png", @"webp", @"gif", @"avif"] containsObject:format ?: @""]) return nil;
    [query addObject:[NSURLQueryItem queryItemWithName:@"format" value:format]];
    [query addObject:[NSURLQueryItem queryItemWithName:@"name" value:@"orig"]];
    parts.path = [@"/media/" stringByAppendingString:identifier];
    parts.queryItems = query;
    parts.fragment = nil;
    return parts.URL;
}

static BOOL IsOriginalPhotoResponse(NSURL *requested, NSURL *actual) {
    NSURL *canonical = OriginalPhotoURL(actual);
    if (!canonical || ![requested.path isEqualToString:canonical.path]) return NO;
    for (NSURLQueryItem *item in [NSURLComponents componentsWithURL:actual resolvingAgainstBaseURL:NO].queryItems) {
        if ([item.name isEqualToString:@"name"]) return [item.value isEqualToString:@"orig"];
    }
    return [actual.path hasSuffix:@":orig"];
}

static BOOL BetterVideo(long long pixels, long long bitrate, long long bestPixels, long long bestBitrate) {
    if (pixels != bestPixels) return pixels > bestPixels;
    return bitrate > bestBitrate;
}

static long long VideoPixels(NSString *url) {
    NSArray *size = [[BHTManager getVideoQuality:url] componentsSeparatedByString:@"x"];
    return size.count == 2 ? [size[0] longLongValue] * [size[1] longLongValue] : 0;
}

static id UnderlyingStatus(id status) {
    if (!status) return nil;
    if (ObjectValue(status, @"entities")) return status;
    id inner = ObjectValue(status, @"status");
    if (inner) return inner;
    Class statusItemClass = objc_getClass("URTTimelineStatusItemViewModel");
    if (statusItemClass && [status isKindOfClass:statusItemClass]) {
        Ivar statusIvar = class_getInstanceVariable(statusItemClass, "status");
        if (statusIvar) return object_getIvar(status, statusIvar);
    }
    return nil;
}

static NSArray *MediaFiles(id status) {
    id entities = ObjectValue(status, @"entities") ?: ObjectValue(UnderlyingStatus(status), @"entities");
    NSArray *media = ObjectValue(entities, @"media");
    if (!entities || ![entities respondsToSelector:@selector(media)] ||
        (media && ![media isKindOfClass:NSArray.class])) return nil;
    NSMutableArray *files = [NSMutableArray array];
    for (TFSTwitterEntityMedia *item in media) {
        if (![item isKindOfClass:objc_getClass("TFSTwitterEntityMedia")]) {
            [files addObject:[@{@"source": @"", @"type": @0} mutableCopy]];
            continue;
        }
        NSURL *url = nil;
        NSURL *playlist = nil;
        long long bestPixels = 0, bestBitrate = 0;
        NSInteger type = [IntegerValue(item, @"mediaType") integerValue];
        if (type == 1) {
            url = OriginalPhotoURL(MediaURL(item.mediaURL));
        } else if (type == 2 || type == 3) {
            for (TFSTwitterEntityMediaVideoVariant *variant in item.videoInfo.variants) {
                NSURL *candidate = MediaURL(variant.url);
                if (!candidate) continue;
                if ([candidate.pathExtension.lowercaseString isEqualToString:@"m3u8"] && !playlist) playlist = candidate;
                if (![variant.contentType isEqualToString:@"video/mp4"]) continue;
                long long pixels = VideoPixels(variant.url);
                long long bitrate = [IntegerValue(variant, @"bitrate") longLongValue];
                if (!url || BetterVideo(pixels, bitrate, bestPixels, bestBitrate)) {
                    bestPixels = pixels;
                    bestBitrate = bitrate;
                    url = candidate;
                }
            }
        }
        if (!playlist && (type == 2 || type == 3)) {
            NSURL *primary = MediaURL(item.videoInfo.primaryUrl);
            if ([primary.pathExtension.lowercaseString isEqualToString:@"m3u8"]) playlist = primary;
        }
        NSString *identity = StringValue(item, @[@"mediaKey"]);
        if (!identity.length) {
            NSNumber *mediaID = IntegerValue(item, @"mediaID");
            if (mediaID.unsignedLongLongValue > 0) identity = mediaID.stringValue;
        }
        [files addObject:[@{@"source": (url ?: playlist).absoluteString ?: @"", @"type": @(type),
                            @"mediaID": identity ?: @"",
                            @"playlistSource": playlist.absoluteString ?: @"",
                            @"videoPixels": @(bestPixels), @"videoBitrate": @(bestBitrate),
                            @"playlist": @(!url && playlist != nil)} mutableCopy]];
    }
    return files;
}

static NSDictionary *Snapshot(id status) {
    id inner = UnderlyingStatus(status);
    if ([IntegerValue(status, @"isRetweet") boolValue] || [IntegerValue(inner, @"isRetweet") boolValue]) return nil;
    id author = ObjectValue(status, @"fromUser") ?: ObjectValue(status, @"author") ?:
                ObjectValue(inner, @"fromUser") ?: ObjectValue(inner, @"author");
    NSNumber *protected = IntegerValue(author, @"protectedUser") ?:
                          IntegerValue(status, @"isFromUserProtected") ?: IntegerValue(author, @"isProtected") ?:
                          IntegerValue(inner, @"isFromUserProtected");
    NSNumber *authorID = IntegerValue(author, @"userID") ?: IntegerValue(status, @"fromUserID") ?:
                         IntegerValue(inner, @"fromUserID");
    NSNumber *postID = IntegerValue(status, @"statusID") ?: IntegerValue(inner, @"statusID");
    NSString *handle = StringValue(author, @[@"username", @"screenName"]) ?:
                       StringValue(status, @[@"fromUserName"]) ?: StringValue(inner, @[@"fromUserName"]);
    NSString *name = StringValue(status, @[@"fromUserFullName"]) ?:
                     StringValue(inner, @[@"fromUserFullName"]) ?:
                     StringValue(author, @[@"displayFullName", @"fullName", @"name"]) ?: handle;
    id note = ObjectValue(status, @"noteTweet") ?: ObjectValue(inner, @"noteTweet");
    NSString *body = (note ? StringValue(note, @[@"text", @"fullText"]) : nil) ?:
                     StringValue(status, @[@"originalText", @"fullText", @"text"]) ?:
                     StringValue(inner, @[@"originalText", @"fullText", @"text"]);
    NSArray *assets = MediaFiles(status);
    if (!assets) return nil;
    if (!body) {
        if (assets.count > 0) body = @"";
        else return nil;
    }
    if (!protected || protected.boolValue || authorID.longLongValue <= 0 || postID.longLongValue <= 0 ||
        !handle.length) return nil;
    handle = [handle stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"@"]];
    if ([handle rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_"] invertedSet]].location != NSNotFound || !handle.length) return nil;

    NSDate *date = ObjectValue(status, @"date") ?: ObjectValue(status, @"createdAt");
    if (![date isKindOfClass:NSDate.class]) {
        date = [NSDate dateWithTimeIntervalSince1970:((postID.unsignedLongLongValue >> 22) + 1288834974657ULL) / 1000.0];
    }
    NSISO8601DateFormatter *formatter = [NSISO8601DateFormatter new];
    formatter.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
    NSString *timestamp = [formatter stringFromDate:date];
    if (timestamp.length < 20) return nil;
    NSString *link = [NSString stringWithFormat:@"https://x.com/i/status/%@", postID];
    NSString *fileTime = [[[[timestamp substringToIndex:19] stringByReplacingOccurrencesOfString:@"T" withString:@" "]
                           stringByReplacingOccurrencesOfString:@":" withString:@"-"] stringByAppendingString:@"Z"];
    NSString *authorAndPost = [NSString stringWithFormat:@" (@%@) [%@]", handle, postID];
    NSString *longestExtension = [NSString stringWithFormat:@" - %02lu.avif", (unsigned long)MAX(1, assets.count)];
    NSUInteger overhead = [[NSString stringWithFormat:@"%@ %@%@", fileTime, authorAndPost, longestExtension]
                           lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    NSUInteger titleBudget = 240 - MIN(240, overhead);
    NSString *safeBody = SafeName(body, body.length);
    BOOL nameFits = [body isEqualToString:safeBody] &&
                    [body lengthOfBytesUsingEncoding:NSUTF8StringEncoding] <= titleBudget;
    BOOL hasDownloadableMedia = NO;
    for (NSDictionary *asset in assets) {
        if ([asset[@"source"] length]) {
            hasDownloadableMedia = YES;
            break;
        }
    }
    BOOL needsTextFile = !hasDownloadableMedia || !nameFits;
    NSString *title = nameFits ? body : ArchiveNamePrefix(safeBody, titleBudget);
    if (!title.length) {
        NSArray *types = @[@"媒体", @"照片", @"GIF", @"视频"];
        NSUInteger type = [assets.firstObject[@"type"] unsignedIntegerValue];
        title = !assets.count ? @"帖子" : type < types.count ? types[type] : @"媒体";
    }
    NSString *prefix = [NSString stringWithFormat:@"%@ %@%@", fileTime, title, authorAndPost];
    NSString *content = [NSString stringWithFormat:@"%@ (@%@)\n%@\n%@\n\n%@\n", name, handle, timestamp, link, body];
    NSMutableArray *files = [NSMutableArray array];
    if (needsTextFile) {
        [files addObject:[@{@"name": [prefix stringByAppendingString:@".txt"],
                            @"text": content, @"mime": @"text/plain"} mutableCopy]];
    }
    [files addObjectsFromArray:assets];
    return @{@"post": postID.stringValue, @"author": authorID.stringValue, @"prefix": prefix, @"files": files,
             @"body": body, @"timestamp": timestamp, @"link": link, @"hasTextFile": @(needsTextFile),
             @"folderName": [NSString stringWithFormat:@"%@ (@%@)", SafeName(name, 48), handle]};
}

// Older jobs always had a text file at index zero. Keep the Drive keys and
// attachment numbers stable even when a new job omits that file.
static BOOL HasTextFile(NSDictionary *job) {
    return !job[@"hasTextFile"] || [job[@"hasTextFile"] boolValue];
}

static NSUInteger DriveFileIndex(NSDictionary *job, NSUInteger index) {
    return HasTextFile(job) ? index : index + 1;
}

static NSString *DriveFileKey(NSDictionary *job, NSUInteger index) {
    return [NSString stringWithFormat:@"post-%@-%lu", job[@"post"], (unsigned long)DriveFileIndex(job, index)];
}

static NSString *DriveFileQuery(NSString *key, NSString *parent) {
    return [NSString stringWithFormat:@"trashed = false and '%@' in parents and appProperties has { key='nfbArchiveKey' and value='%@' }", parent, key];
}

static BOOL ValidDriveID(NSString *identifier) {
    if (![identifier isKindOfClass:NSString.class] || !identifier.length) return NO;
    NSCharacterSet *invalid = [[NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-"] invertedSet];
    return [identifier rangeOfCharacterFromSet:invalid].location == NSNotFound;
}

static NSURL *API(NSString *path, NSDictionary *query) {
    NSURLComponents *parts = [NSURLComponents componentsWithString:[@"https://www.googleapis.com" stringByAppendingString:path]];
    NSMutableArray *items = [NSMutableArray array];
    for (NSString *key in query) [items addObject:[NSURLQueryItem queryItemWithName:key value:query[key]]];
    parts.queryItems = items.count ? items : nil;
    return parts.URL;
}

static NSDictionary *MediaExtensions(void) {
    return @{@"image/jpeg": @"jpg", @"image/png": @"png", @"image/webp": @"webp",
             @"image/gif": @"gif", @"image/avif": @"avif", @"video/mp4": @"mp4"};
}

// A .data file is only installed after a completed download or FFmpeg export.
// Read its signature to recover downloads installed before queue.json was updated.
static NSString *DownloadedMediaType(NSURL *url) {
    NSFileHandle *handle = [NSFileHandle fileHandleForReadingFromURL:url error:nil];
    NSData *header = [handle readDataUpToLength:32 error:nil];
    [handle closeFile];
    const unsigned char *bytes = header.bytes;
    NSUInteger count = header.length;
    if (count >= 3 && bytes[0] == 0xff && bytes[1] == 0xd8 && bytes[2] == 0xff) return @"image/jpeg";
    if (count >= 8 && memcmp(bytes, "\x89PNG\r\n\x1a\n", 8) == 0) return @"image/png";
    if (count >= 6 && (!memcmp(bytes, "GIF87a", 6) || !memcmp(bytes, "GIF89a", 6))) return @"image/gif";
    if (count >= 12 && !memcmp(bytes, "RIFF", 4) && !memcmp(bytes + 8, "WEBP", 4)) return @"image/webp";
    if (count >= 12 && !memcmp(bytes + 4, "ftyp", 4)) {
        if (!memcmp(bytes + 8, "avif", 4) || !memcmp(bytes + 8, "avis", 4)) return @"image/avif";
        return @"video/mp4";
    }
    return nil;
}

typedef void (^DriveReply)(NSDictionary *, NSHTTPURLResponse *, NSError *);

@interface NFBArchiveQueue : NSObject <NSURLSessionTaskDelegate>
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *jobs;
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *batches;
@property (nonatomic, strong) NSURL *directory;
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) NSMutableDictionary *active;
@property (nonatomic, strong) NSMutableDictionary *removing;
@property (nonatomic, strong) NSURLSessionTask *network;
@property (nonatomic, strong) AbstractSession *mediaSession;
@property (nonatomic) NSUInteger generation;
@property (nonatomic) NSUInteger retries;
@property (nonatomic) BOOL retriedAuth;
@property (nonatomic) BOOL recoveringExpiredUpload;
@property (nonatomic, strong) NSMutableDictionary *folderCache;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *postStateIndex;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *authorCountIndex;
@property (nonatomic) UIBackgroundTaskIdentifier backgroundTask;
+ (instancetype)shared;
- (void)rebuildStateIndex;
- (BOOL)save;
- (void)run;
- (void)pause:(NSMutableDictionary *)job;
- (void)resume:(NSMutableDictionary *)job;
- (NSString *)removalBlocker:(NSMutableDictionary *)job;
- (BOOL)removeRecord:(NSMutableDictionary *)job;
- (void)trashArchive:(NSMutableDictionary *)job completion:(void (^)(NSString *error))completion;
- (NSArray<NSMutableDictionary *> *)recordsForAuthor:(NSDictionary *)author;
- (BOOL)removeAuthor:(NSDictionary *)author;
- (NSString *)authorRemovalBlocker:(NSDictionary *)author;
- (void)trashAuthor:(NSDictionary *)author completion:(void (^)(NSString *error))completion;
@end

@implementation NFBArchiveQueue
+ (instancetype)shared {
    static NFBArchiveQueue *queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = [self new]; });
    return queue;
}

- (instancetype)init {
    if ((self = [super init])) {
        NSURL *support = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
        self.directory = [support URLByAppendingPathComponent:@"NeoFreeBirdDriveArchive" isDirectory:YES];
        [NSFileManager.defaultManager createDirectoryAtURL:self.directory withIntermediateDirectories:YES attributes:nil error:nil];
        NSURL *cache = self.directory;
        [cache setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
        NSData *data = [NSData dataWithContentsOfURL:[self.directory URLByAppendingPathComponent:@"queue.json"]];
        id saved = data ? [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:nil] : nil;
        if ([saved isKindOfClass:NSDictionary.class]) {
            self.jobs = saved[@"jobs"];
            self.batches = saved[@"batches"];
        }
        if (!self.jobs) self.jobs = [saved isKindOfClass:NSMutableArray.class] ? saved : [NSMutableArray array];
        if (!self.batches) self.batches = [NSMutableArray array];
        for (NSMutableDictionary *batch in self.batches) {
            if ([@[@"scanning", @"paused"] containsObject:batch[@"state"] ?: @""]) batch[@"state"] = @"interrupted";
        }
        for (NSMutableDictionary *job in self.jobs) {
            if ([job[@"state"] isEqualToString:@"running"]) job[@"state"] = @"waiting";
        }
        NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
        config.HTTPCookieStorage = nil;
        config.URLCredentialStorage = nil;
        config.HTTPShouldSetCookies = NO;
        self.session = [NSURLSession sessionWithConfiguration:config delegate:self delegateQueue:nil];
        self.backgroundTask = UIBackgroundTaskInvalid;
        [self rebuildStateIndex];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(appDidEnterBackground:)
            name:UIApplicationDidEnterBackgroundNotification object:nil];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(appWillEnterForeground:)
            name:UIApplicationWillEnterForegroundNotification object:nil];
    }
    return self;
}

+ (NFBArchivePostState)stateForJob:(NSDictionary *)job {
    if (![job isKindOfClass:NSDictionary.class]) return NFBArchivePostStateNone;
    if ([job[@"driveRemovalPending"] boolValue]) return NFBArchivePostStateRemoving;
    NSString *state = job[@"state"];
    if ([state isEqualToString:@"complete"]) return NFBArchivePostStateComplete;
    if ([state isEqualToString:@"waiting"] || [state isEqualToString:@"running"]) return NFBArchivePostStateQueued;
    if ([state isEqualToString:@"paused"]) return NFBArchivePostStatePaused;
    if ([state isEqualToString:@"failed"]) return NFBArchivePostStateFailed;
    return NFBArchivePostStateNone;
}

- (void)rebuildStateIndex {
    NSMutableDictionary<NSString *, NSNumber *> *posts = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSNumber *> *authors = [NSMutableDictionary dictionary];
    NSString *activeAccount = NFBDriveAuth.shared.account;
    for (NSDictionary *job in self.jobs) {
        if (activeAccount.length && ![job[@"account"] isEqualToString:activeAccount]) continue;
        NSString *post = [job[@"post"] description];
        NFBArchivePostState state = [NFBArchiveQueue stateForJob:job];
        if (post.length && state != NFBArchivePostStateNone && !posts[post]) {
            posts[post] = @(state);
        }
        NSString *author = [job[@"author"] description];
        if (author.length && state == NFBArchivePostStateComplete) {
            authors[author] = @([authors[author] unsignedIntegerValue] + 1);
        }
    }
    if (!activeAccount.length) {
        // Already scanned all jobs above when no account is connected.
    } else {
        // Keep fallback visibility for posts archived under another account only if not in active account.
        for (NSDictionary *job in self.jobs) {
            NSString *post = [job[@"post"] description];
            NFBArchivePostState state = [NFBArchiveQueue stateForJob:job];
            if (post.length && state != NFBArchivePostStateNone && !posts[post]) {
                posts[post] = @(state);
            }
        }
    }
    self.postStateIndex = posts;
    self.authorCountIndex = authors;
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
    willPerformHTTPRedirection:(NSHTTPURLResponse *)response
                    newRequest:(NSURLRequest *)request
             completionHandler:(void (^)(NSURLRequest *))completionHandler {
    BOOL mediaRedirect = MediaURL(task.originalRequest.URL.absoluteString) &&
                         MediaURL(request.URL.absoluteString);
    NSURL *original = OriginalPhotoURL(task.originalRequest.URL);
    if (mediaRedirect && original && [original isEqual:task.originalRequest.URL]) {
        mediaRedirect = IsOriginalPhotoResponse(original, request.URL);
    }
    completionHandler(mediaRedirect ? request : nil);
}

- (BOOL)save {
    [self rebuildStateIndex];
    NSData *data = [NSJSONSerialization dataWithJSONObject:@{@"jobs": self.jobs, @"batches": self.batches} options:0 error:nil];
    BOOL saved = [data writeToURL:[self.directory URLByAppendingPathComponent:@"queue.json"]
                          options:NSDataWritingAtomic | NSDataWritingFileProtectionCompleteUntilFirstUserAuthentication error:nil];
    [NSNotificationCenter.defaultCenter postNotificationName:Changed object:nil];
    return saved;
}

- (void)stop:(NSString *)state message:(NSString *)message {
    self.active[@"state"] = state;
    self.active[@"message"] = message ?: @"";
    self.active = nil;
    if ([self save]) {
        if ([state isEqualToString:@"complete"]) {
            BOOL hasMoreWaiting = NO;
            for (NSDictionary *job in self.jobs) {
                if ([job[@"state"] isEqualToString:@"waiting"] && ![job[@"driveRemovalPending"] boolValue]) {
                    hasMoreWaiting = YES;
                    break;
                }
            }
            BOOL scanning = NO;
            for (NSDictionary *batch in self.batches) {
                if ([batch[@"state"] isEqualToString:@"scanning"]) {
                    scanning = YES;
                    break;
                }
            }
            if (!hasMoreWaiting && !scanning) {
                NFBShowArchiveToast(@"已云收藏到 Google Drive", @"checkmark.icloud.fill", UIColor.systemGreenColor, YES);
            }
        } else if ([state isEqualToString:@"failed"]) {
            NFBShowArchiveToast([NSString stringWithFormat:@"云收藏失败：%@", message.length ? message : @"请查看任务重试"],
                                @"exclamationmark.icloud.fill", UIColor.systemRedColor, YES);
        }
        dispatch_async(dispatch_get_main_queue(), ^{ [self run]; });
    }
}

- (void)pause:(NSMutableDictionary *)job {
    if (![job[@"state"] isEqualToString:@"running"] && ![job[@"state"] isEqualToString:@"waiting"]) return;
    job[@"state"] = @"paused";
    job[@"message"] = @"已暂停";
    if (job == self.active) {
        self.generation++;
        if ([self.network isKindOfClass:NSURLSessionDownloadTask.class]) {
            NSURLSessionDownloadTask *download = (NSURLSessionDownloadTask *)self.network;
            NSUInteger index = [job[@"fileIndex"] unsignedIntegerValue];
            [download cancelByProducingResumeData:^(NSData *data) {
                if (!data.length) return;
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (![job[@"state"] isEqualToString:@"paused"] || index >= [job[@"files"] count]) return;
                    job[@"files"][index][@"downloadResume"] = [data base64EncodedStringWithOptions:0];
                    [self save];
                });
            }];
        } else {
            [self.network cancel];
        }
        if (self.mediaSession) {
            [FFmpegKit cancel:[self.mediaSession getSessionId]];
            self.mediaSession = nil;
        }
        self.network = nil;
        self.active = nil;
    }
    [self save];
    [self run];
}

- (void)resume:(NSMutableDictionary *)job {
    if (job == self.active || [job[@"state"] isEqualToString:@"complete"] || [job[@"driveRemovalPending"] boolValue]) return;
    job[@"state"] = @"waiting";
    job[@"message"] = @"等待上传";
    if ([self save]) [self run];
}

- (NSString *)removalBlocker:(NSMutableDictionary *)job {
    if (![self.jobs containsObject:job]) return @"这条收藏记录已删除。";
    if (self.removing) return @"请等待当前的 Drive 删除操作完成。";
    if (job == self.active || [job[@"state"] isEqualToString:@"running"] || [job[@"state"] isEqualToString:@"waiting"]) {
        return @"请先在「任务」里暂停这条收藏，再删除。";
    }
    for (NSDictionary *batch in self.batches) {
        if ([batch[@"state"] isEqualToString:@"scanning"] &&
            [batch[@"account"] isEqual:job[@"account"]] && [batch[@"author"] isEqual:job[@"author"]]) {
            return @"请先结束该博主正在进行的归档扫描。";
        }
    }
    return nil;
}

- (NSArray<NSMutableDictionary *> *)recordsForAuthor:(NSDictionary *)author {
    NSMutableArray *jobs = [NSMutableArray array];
    for (NSMutableDictionary *job in self.jobs) {
        if ([job[@"account"] isEqual:author[@"account"]] && [job[@"author"] isEqual:author[@"author"]]) [jobs addObject:job];
    }
    return jobs;
}

- (NSString *)authorRemovalBlocker:(NSDictionary *)author {
    if (self.removing) return @"请等待当前的 Drive 删除操作完成。";
    for (NSDictionary *batch in self.batches) {
        if ([batch[@"account"] isEqual:author[@"account"]] && [batch[@"author"] isEqual:author[@"author"]] &&
            [@[@"scanning", @"paused"] containsObject:batch[@"state"] ?: @""]) {
            return @"请先结束该博主正在进行的归档扫描。";
        }
    }
    for (NSDictionary *job in [self recordsForAuthor:author]) {
        if (job == self.active || [@[@"running", @"waiting"] containsObject:job[@"state"] ?: @""]) {
            return @"请先在「任务」里暂停该博主的上传，再删除。";
        }
    }
    return nil;
}

- (BOOL)removeAuthor:(NSDictionary *)author {
    NSArray *jobs = [self recordsForAuthor:author];
    NSArray *previousJobs = [self.jobs copy];
    NSArray *previousBatches = [self.batches copy];
    [self.jobs removeObjectsInArray:jobs];
    NSIndexSet *matching = [self.batches indexesOfObjectsPassingTest:^BOOL(NSDictionary *batch, NSUInteger index, BOOL *stop) {
        return [batch[@"account"] isEqual:author[@"account"]] && [batch[@"author"] isEqual:author[@"author"]];
    }];
    [self.batches removeObjectsAtIndexes:matching];
    if (![self save]) {
        [self.jobs setArray:previousJobs];
        [self.batches setArray:previousBatches];
        [NSNotificationCenter.defaultCenter postNotificationName:Changed object:nil];
        return NO;
    }
    for (NSDictionary *job in jobs) {
        for (NSUInteger index = 0; index < [job[@"files"] count]; index++) {
            [NSFileManager.defaultManager removeItemAtURL:[self localFileForJob:job index:index] error:nil];
        }
    }
    return YES;
}

- (BOOL)removeRecord:(NSMutableDictionary *)job {
    NSUInteger index = [self.jobs indexOfObjectIdenticalTo:job];
    if (index == NSNotFound) return YES;
    NSMutableDictionary *affectedBatch = nil;
    for (NSMutableDictionary *batch in self.batches) {
        if ([batch[@"account"] isEqual:job[@"account"]] && [batch[@"author"] isEqual:job[@"author"]]) {
            affectedBatch = batch;
            break;
        }
    }
    NSArray *oldPosts = affectedBatch[@"posts"];
    NSArray *oldUnreadable = affectedBatch[@"unreadable"];
    if (affectedBatch) {
        NSMutableArray *posts = [oldPosts mutableCopy];
        NSMutableArray *unreadable = [oldUnreadable mutableCopy];
        [posts removeObject:job[@"post"]];
        [unreadable removeObject:job[@"post"]];
        affectedBatch[@"posts"] = posts;
        affectedBatch[@"unreadable"] = unreadable;
    }
    [self.jobs removeObjectAtIndex:index];
    if (![self save]) {
        [self.jobs insertObject:job atIndex:index];
        affectedBatch[@"posts"] = oldPosts;
        affectedBatch[@"unreadable"] = oldUnreadable;
        [NSNotificationCenter.defaultCenter postNotificationName:Changed object:nil];
        return NO;
    }
    for (NSUInteger file = 0; file < [job[@"files"] count]; file++) {
        [NSFileManager.defaultManager removeItemAtURL:[self localFileForJob:job index:file] error:nil];
    }
    return YES;
}

- (void)trashRequest:(NSMutableURLRequest *)request account:(NSString *)account retry:(BOOL)retry
          completion:(void (^)(NSDictionary *, NSString *))completion {
    if (![NFBDriveAuth.shared.account isEqualToString:account]) { completion(nil, @"请连接收藏时使用的 Google 账号。"); return; }
    [NFBDriveAuth.shared token:^(NSString *token, NSString *error) {
        if (!token.length || ![NFBDriveAuth.shared.account isEqualToString:account]) {
            completion(nil, error ?: @"Google 账号已切换。");
            return;
        }
        [request setValue:[@"Bearer " stringByAppendingString:token] forHTTPHeaderField:@"Authorization"];
        [[self.session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *networkError) {
            NSInteger code = [(NSHTTPURLResponse *)response statusCode];
            id decoded = data.length && code == 200 ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (![NFBDriveAuth.shared.account isEqualToString:account]) { completion(nil, @"Google 账号已切换。"); return; }
                if (code == 401 && retry) {
                    [NFBDriveAuth.shared invalidateAccessToken];
                    [self trashRequest:request account:account retry:NO completion:completion];
                } else if (code == 404 && [request.HTTPMethod isEqualToString:@"GET"] &&
                           ![request.URL.path isEqualToString:@"/drive/v3/files"]) {
                    completion(@{}, nil);
                } else if ([decoded isKindOfClass:NSDictionary.class]) {
                    completion(decoded, nil);
                } else {
                    completion(nil, code ? [NSString stringWithFormat:@"Drive 请求失败（%ld）。", (long)code] : @"无法连接 Google Drive。");
                }
            });
        }] resume];
    }];
}

- (void)collectTrashIDs:(NSMutableOrderedSet<NSString *> *)ids matches:(BOOL (^)(NSString *))matches
                 query:(NSString *)query page:(NSString *)page account:(NSString *)account
            completion:(void (^)(NSString *error))completion {
    NSMutableDictionary *params = [@{@"q": query, @"pageSize": @"100",
        @"fields": @"nextPageToken,incompleteSearch,files(id,ownedByMe,appProperties)"} mutableCopy];
    if (page.length) params[@"pageToken"] = page;
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:API(@"/drive/v3/files", params)];
    [self trashRequest:request account:account retry:YES completion:^(NSDictionary *result, NSString *error) {
        if (error || [result[@"incompleteSearch"] boolValue] || ![result[@"files"] isKindOfClass:NSArray.class]) {
            completion(error ?: @"Drive 未返回完整的归档文件列表。");
            return;
        }
        for (NSDictionary *item in result[@"files"]) {
            NSString *fileID = item[@"id"];
            if ([item[@"ownedByMe"] boolValue] && matches(item[@"appProperties"][@"nfbArchiveKey"]) &&
                ValidDriveID(fileID)) [ids addObject:fileID];
        }
        NSString *next = result[@"nextPageToken"];
        if (next.length && ![next isEqualToString:page]) {
            [self collectTrashIDs:ids matches:matches query:query page:next account:account completion:completion];
        } else {
            completion(next.length ? @"Drive 文件列表分页未完成。" : nil);
        }
    }];
}

- (void)includeRecentUploads:(NSDictionary *)job index:(NSUInteger)index found:(NSMutableOrderedSet<NSString *> *)ids
                  completion:(void (^)(NSString *error))completion {
    NSArray *files = job[@"files"];
    while (index < files.count) {
        NSString *fileID = files[index][@"driveID"];
        if (!ValidDriveID(fileID) || [ids containsObject:fileID]) { index++; continue; }
        // Drive search can lag immediately after an upload. Confirm known IDs
        // directly before reporting that all archived files are gone.
        NSURL *url = API([@"/drive/v3/files/" stringByAppendingString:fileID],
                        @{@"fields": @"id,ownedByMe,trashed,mimeType,appProperties"});
        [self trashRequest:[NSMutableURLRequest requestWithURL:url] account:job[@"account"] retry:YES
                completion:^(NSDictionary *result, NSString *error) {
            if (error) { completion(error); return; }
            if ([result[@"id"] isEqualToString:fileID] && [result[@"ownedByMe"] boolValue] &&
                ![result[@"trashed"] boolValue] && ![result[@"mimeType"] isEqualToString:@"application/vnd.google-apps.folder"] &&
                [result[@"appProperties"][@"nfbArchiveKey"] isEqualToString:DriveFileKey(job, index)]) [ids addObject:fileID];
            [self includeRecentUploads:job index:index + 1 found:ids completion:completion];
        }];
        return;
    }
    completion(nil);
}

- (void)trashIDs:(NSArray<NSString *> *)ids index:(NSUInteger)index account:(NSString *)account
      completion:(void (^)(NSString *error))completion {
    if (index == ids.count) { completion(nil); return; }
    NSString *fileID = ids[index];
    NSURL *url = API([@"/drive/v3/files/" stringByAppendingString:fileID], @{@"fields": @"id,trashed"});
    NSMutableURLRequest *request = [self JSONRequest:url method:@"PATCH" body:@{@"trashed": @YES}];
    [self trashRequest:request account:account retry:YES completion:^(NSDictionary *result, NSString *error) {
        if (error || ![result[@"id"] isEqualToString:fileID] || ![result[@"trashed"] boolValue]) {
            completion([NSString stringWithFormat:@"已移到回收站 %lu/%lu 个文件。%@", (unsigned long)index,
                        (unsigned long)ids.count, error ?: @"Drive 未确认其余文件。"]);
            return;
        }
        [self trashIDs:ids index:index + 1 account:account completion:completion];
    }];
}

- (void)trashArchive:(NSMutableDictionary *)job completion:(void (^)(NSString *error))completion {
    NSString *blocked = [self removalBlocker:job];
    if (blocked) { completion(blocked); return; }
    NSString *account = job[@"account"];
    if (![NFBDriveAuth.shared.account isEqualToString:account]) { completion(@"请连接收藏时使用的 Google 账号。"); return; }
    self.removing = job;
    [self.folderCache removeAllObjects];
    BOOL wasPending = [job[@"driveRemovalPending"] boolValue];
    job[@"driveRemovalPending"] = @YES;
    if (![self save]) {
        if (!wasPending) [job removeObjectForKey:@"driveRemovalPending"];
        self.removing = nil;
        completion(@"无法保存删除状态，本次未对 Drive 发出删除请求。");
        return;
    }
    NSMutableSet *keys = [NSMutableSet set];
    NSMutableArray *terms = [NSMutableArray array];
    // Include slot zero (legacy TXT) plus the media slots from both file layouts.
    NSUInteger lastSlot = MAX((NSUInteger)4, [job[@"files"] count]);
    for (NSUInteger slot = 0; slot <= lastSlot; slot++) {
        NSString *key = [NSString stringWithFormat:@"post-%@-%lu", job[@"post"], (unsigned long)slot];
        [keys addObject:key];
        [terms addObject:[NSString stringWithFormat:@"appProperties has { key='nfbArchiveKey' and value='%@' }", key]];
    }
    NSString *query = [NSString stringWithFormat:@"trashed = false and mimeType != 'application/vnd.google-apps.folder' and (%@)",
        [terms componentsJoinedByString:@" or "]];
    NSMutableOrderedSet *ids = [NSMutableOrderedSet orderedSet];
    void (^finish)(NSString *) = ^(NSString *error) {
        if (!error && ![self removeRecord:job]) error = @"Drive 已处理，但无法移除本机记录。请重试。";
        self.removing = nil;
        if (error) [NSNotificationCenter.defaultCenter postNotificationName:Changed object:nil];
        completion(error);
    };
    [self collectTrashIDs:ids matches:^BOOL(NSString *key) { return key && [keys containsObject:key]; }
                    query:query page:nil account:account completion:^(NSString *error) {
        if (error) { finish(error); return; }
        [self includeRecentUploads:job index:0 found:ids completion:^(NSString *lookupError) {
            if (lookupError) finish(lookupError);
            else [self trashIDs:ids.array index:0 account:account completion:finish];
        }];
    }];
}

- (void)collectAuthorFiles:(NSArray<NSString *> *)folders index:(NSUInteger)index excluding:(NSSet<NSString *> *)otherPosts
                 account:(NSString *)account found:(NSMutableOrderedSet<NSString *> *)ids
              completion:(void (^)(NSString *error))completion {
    if (index == folders.count) { completion(nil); return; }
    NSString *query = [NSString stringWithFormat:@"trashed = false and '%@' in parents and mimeType != 'application/vnd.google-apps.folder'",
                       folders[index]];
    NSRegularExpression *archiveKey = [NSRegularExpression regularExpressionWithPattern:@"^post-[0-9]+-[0-9]+$" options:0 error:nil];
    [self collectTrashIDs:ids matches:^BOOL(NSString *key) {
        if (![key isKindOfClass:NSString.class] ||
            [archiveKey numberOfMatchesInString:key options:0 range:NSMakeRange(0, key.length)] != 1) return NO;
        return ![otherPosts containsObject:[key componentsSeparatedByString:@"-"][1]];
    } query:query page:nil account:account completion:^(NSString *error) {
        if (error) completion(error);
        else [self collectAuthorFiles:folders index:index + 1 excluding:otherPosts account:account found:ids completion:completion];
    }];
}

- (void)includeAuthorUploads:(NSArray<NSDictionary *> *)jobs index:(NSUInteger)index
                       found:(NSMutableOrderedSet<NSString *> *)ids completion:(void (^)(NSString *error))completion {
    // Yield between records so a large gallery with cached IDs cannot grow the stack.
    if (index == jobs.count) { completion(nil); return; }
    [self includeRecentUploads:jobs[index] index:0 found:ids completion:^(NSString *error) {
        if (error) { completion(error); return; }
        dispatch_async(dispatch_get_main_queue(), ^{ [self includeAuthorUploads:jobs index:index + 1 found:ids completion:completion]; });
    }];
}

- (void)trashAuthor:(NSDictionary *)author completion:(void (^)(NSString *error))completion {
    NSString *blocked = [self authorRemovalBlocker:author];
    if (blocked) { completion(blocked); return; }
    NSString *account = author[@"account"], *authorID = author[@"author"];
    if (![NFBDriveAuth.shared.account isEqualToString:account] ||
        ![authorID length] || [authorID rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:@"0123456789"] invertedSet]].location != NSNotFound) {
        completion(@"无法确认该博主或收藏时使用的 Google 账号。");
        return;
    }
    NSArray<NSMutableDictionary *> *jobs = [self recordsForAuthor:author];
    NSMutableSet *otherPosts = [NSMutableSet set];
    for (NSDictionary *job in self.jobs) {
        if ([job[@"account"] isEqualToString:account] && ![job[@"author"] isEqualToString:authorID]) {
            [otherPosts addObject:job[@"post"]];
        }
    }
    NSMutableArray *newlyPending = [NSMutableArray array];
    for (NSMutableDictionary *job in jobs) {
        if (![job[@"driveRemovalPending"] boolValue]) [newlyPending addObject:job];
        job[@"driveRemovalPending"] = @YES;
    }
    self.removing = [author mutableCopy];
    [self.folderCache removeAllObjects];
    if (![self save]) {
        for (NSMutableDictionary *job in newlyPending) [job removeObjectForKey:@"driveRemovalPending"];
        self.removing = nil;
        [NSNotificationCenter.defaultCenter postNotificationName:Changed object:nil];
        completion(@"无法保存删除状态，本次未对 Drive 发出删除请求。");
        return;
    }

    void (^finish)(NSString *) = ^(NSString *error) {
        if (!error && ![self removeAuthor:author]) error = @"Drive 已处理，但无法移除本机记录。请重试。";
        self.removing = nil;
        if (error) [NSNotificationCenter.defaultCenter postNotificationName:Changed object:nil];
        completion(error);
    };
    NSString *key = [@"author-" stringByAppendingString:authorID];
    NSString *query = [NSString stringWithFormat:@"trashed = false and mimeType = 'application/vnd.google-apps.folder' and appProperties has { key='nfbArchiveKey' and value='%@' }", key];
    NSMutableOrderedSet *folders = [NSMutableOrderedSet orderedSet];
    [self collectTrashIDs:folders matches:^BOOL(NSString *candidate) { return [key isEqualToString:candidate]; }
                    query:query page:nil account:account completion:^(NSString *error) {
        if (error) { finish(error); return; }
        NSMutableOrderedSet *ids = [NSMutableOrderedSet orderedSet];
        [self collectAuthorFiles:folders.array index:0 excluding:otherPosts account:account found:ids completion:^(NSString *listError) {
            if (listError) { finish(listError); return; }
            [self includeAuthorUploads:jobs index:0 found:ids completion:^(NSString *lookupError) {
                if (lookupError) finish(lookupError);
                else [self trashIDs:ids.array index:0 account:account completion:finish];
            }];
        }];
    }];
}

- (void)appDidEnterBackground:(NSNotification *)note { [self beginBackgroundGuard]; }

- (void)appWillEnterForeground:(NSNotification *)note {
    [self endBackgroundGuard];
    BOOL hasWaiting = NO;
    for (NSDictionary *job in self.jobs) {
        if ([job[@"state"] isEqualToString:@"waiting"] && ![job[@"driveRemovalPending"] boolValue]) {
            hasWaiting = YES;
            break;
        }
    }
    if (hasWaiting && !self.active) {
        NFBShowArchiveToast(@"已恢复云收藏后台上传", @"icloud.and.arrow.up", UIColor.systemBlueColor, NO);
    }
    [self run];
}

- (void)beginBackgroundGuard {
    if (!self.active || self.backgroundTask != UIBackgroundTaskInvalid) return;
    __weak NFBArchiveQueue *weakSelf = self;
    self.backgroundTask = [UIApplication.sharedApplication beginBackgroundTaskWithName:@"NFBDriveArchive" expirationHandler:^{
        NFBArchiveQueue *queue = weakSelf;
        if (!queue) return;
        [queue suspendActiveForBackground];
        [queue endBackgroundGuard];
    }];
}

- (void)endBackgroundGuard {
    if (self.backgroundTask == UIBackgroundTaskInvalid) return;
    UIBackgroundTaskIdentifier task = self.backgroundTask;
    self.backgroundTask = UIBackgroundTaskInvalid;
    [UIApplication.sharedApplication endBackgroundTask:task];
}

// iOS is about to suspend the app: put the running job back in the queue
// (keeping download resume data) instead of letting the transfer fail.
- (void)suspendActiveForBackground {
    NSMutableDictionary *job = self.active;
    if (!job) return;
    self.generation++;
    NSUInteger index = [job[@"fileIndex"] unsignedIntegerValue];
    if ([job[@"state"] isEqualToString:@"running"]) {
        job[@"state"] = @"waiting";
        job[@"message"] = @"已暂停，回到前台后继续";
    }
    if ([self.network isKindOfClass:NSURLSessionDownloadTask.class]) {
        [(NSURLSessionDownloadTask *)self.network cancelByProducingResumeData:^(NSData *data) {
            if (!data.length) return;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (index >= [job[@"files"] count]) return;
                job[@"files"][index][@"downloadResume"] = [data base64EncodedStringWithOptions:0];
                [self save];
            });
        }];
    } else {
        [self.network cancel];
    }
    if (self.mediaSession) {
        [FFmpegKit cancel:[self.mediaSession getSessionId]];
        self.mediaSession = nil;
    }
    self.network = nil;
    self.active = nil;
    [self save];
}

- (void)run {
    if (self.active) return;
    BOOL started = NO;
    for (NSMutableDictionary *job in self.jobs) {
        if ([job[@"state"] isEqualToString:@"waiting"] && ![job[@"driveRemovalPending"] boolValue]) { started = YES; break; }
    }
    if (!started) [self endBackgroundGuard];
    for (NSMutableDictionary *job in self.jobs) {
        if (![job[@"state"] isEqualToString:@"waiting"] || [job[@"driveRemovalPending"] boolValue]) continue;
        self.active = job;
        self.generation++;
        if (![job[@"account"] isEqualToString:NFBDriveAuth.shared.account]) {
            [self stop:@"failed" message:@"请连接添加任务时使用的 Google 账号"]; return;
        }
        self.retries = 0;
        self.retriedAuth = NO;
        self.recoveringExpiredUpload = NO;
        job[@"state"] = @"running";
        job[@"message"] = @"准备归档";
        if (![self save]) { [self stop:@"failed" message:@"无法写入任务进度，请检查本机存储"]; return; }
        [self folders];
        return;
    }
}

- (void)request:(NSMutableURLRequest *)request reply:(DriveReply)reply {
    NSUInteger generation = self.generation;
    [NFBDriveAuth.shared token:^(NSString *token, NSString *error) {
        if (generation != self.generation || !self.active) return;
        if (![self.active[@"account"] isEqualToString:NFBDriveAuth.shared.account] || !token.length) {
            [self stop:@"failed" message:error ?: @"请切回原 Google 账号"]; return;
        }
        [request setValue:[@"Bearer " stringByAppendingString:token] forHTTPHeaderField:@"Authorization"];
        self.network = [self.session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *networkError) {
            id decoded = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            NSDictionary *json = [decoded isKindOfClass:NSDictionary.class] ? decoded : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (generation != self.generation || !self.active) return;
                self.network = nil;
                NSInteger code = [(NSHTTPURLResponse *)response statusCode];
                if (code >= 200 && code < 400) self.retriedAuth = NO;
                if (code == 401 && !self.retriedAuth) {
                    self.retriedAuth = YES;
                    [NFBDriveAuth.shared invalidateAccessToken];
                    [self request:request reply:reply];
                    return;
                }
                reply(json, (NSHTTPURLResponse *)response, networkError);
            });
        }];
        [self.network resume];
    }];
}

- (void)retry:(NSString *)message operation:(dispatch_block_t)operation {
    if (self.retries >= 3) { [self stop:@"failed" message:message]; return; }
    NSUInteger delay = 1UL << self.retries++;
    NSUInteger generation = self.generation;
    self.active[@"message"] = @"网络中断，等待重试";
    [self save];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)delay * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (generation == self.generation && self.active) operation();
    });
}

- (void)driveFailure:(NSDictionary *)json response:(NSHTTPURLResponse *)response operation:(dispatch_block_t)operation {
    NSInteger code = response.statusCode;
    id failure = json[@"error"];
    id errors = [failure isKindOfClass:NSDictionary.class] ? failure[@"errors"] : nil;
    id first = [errors isKindOfClass:NSArray.class] ? [errors firstObject] : nil;
    NSString *reason = [first isKindOfClass:NSDictionary.class] ? first[@"reason"] : nil;
    if (code == 404) [self.folderCache removeAllObjects];
    if (!code || code == 429 || code >= 500 || [reason isEqualToString:@"rateLimitExceeded"] ||
        [reason isEqualToString:@"userRateLimitExceeded"]) {
        [self retry:@"Drive 暂时不可用，请重试" operation:operation];
    } else if ([reason isEqualToString:@"storageQuotaExceeded"]) {
        [self stop:@"failed" message:@"Google Drive 空间不足"];
    } else if (code == 401 || code == 403) {
        [self stop:@"failed" message:@"Drive 拒绝访问，请检查 Google 授权"];
    } else {
        [self stop:@"failed" message:[NSString stringWithFormat:@"Drive 请求失败（%ld）", (long)code]];
    }
}

- (NSMutableURLRequest *)JSONRequest:(NSURL *)url method:(NSString *)method body:(NSDictionary *)body {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = method;
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    return request;
}

- (void)find:(NSString *)key parent:(NSString *)parent completion:(void (^)(NSDictionary *))completion {
    NSString *query = DriveFileQuery(key, parent);
    NSURLRequest *request = [NSURLRequest requestWithURL:API(@"/drive/v3/files", @{@"q": query, @"fields": @"files(id,name,size,mimeType,parents,appProperties)", @"pageSize": @"100"})];
    [self request:[request mutableCopy] reply:^(NSDictionary *json, NSHTTPURLResponse *response, NSError *error) {
        if (response.statusCode != 200 || ![json[@"files"] isKindOfClass:NSArray.class]) {
            [self driveFailure:json response:response operation:^{ [self find:key parent:parent completion:completion]; }]; return;
        }
        self.retries = 0;
        completion([json[@"files"] firstObject]);
    }];
}

- (void)folder:(NSString *)key name:(NSString *)name parent:(NSString *)parent completion:(void (^)(NSString *))completion {
    // Folder lookups are cached briefly so a large archive does not repeat two
    // Drive searches per post (which trips rate limits).
    NSString *cacheKey = [NSString stringWithFormat:@"%@|%@|%@|%@", self.active[@"account"] ?: @"", parent, key, name];
    NSArray *cached = self.folderCache[cacheKey];
    if (cached.count == 2 && [cached[0] length] && [cached[1] timeIntervalSinceNow] > 0) { completion(cached[0]); return; }
    void (^remember)(NSString *) = ^(NSString *folderID) {
        if (folderID.length) {
            if (!self.folderCache) self.folderCache = [NSMutableDictionary dictionary];
            self.folderCache[cacheKey] = @[folderID, [NSDate dateWithTimeIntervalSinceNow:600]];
        }
        completion(folderID);
    };
    [self find:key parent:parent completion:^(NSDictionary *found) {
        NSString *folderID = found[@"id"];
        if (folderID.length && [found[@"name"] isEqualToString:name]) { remember(folderID); return; }
        NSDictionary *body = folderID.length ? @{@"name": name} :
            @{@"name": name, @"parents": @[parent], @"mimeType": @"application/vnd.google-apps.folder",
              @"appProperties": @{@"nfbArchiveKey": key}};
        NSString *path = folderID.length ? [@"/drive/v3/files/" stringByAppendingString:folderID] : @"/drive/v3/files";
        NSMutableURLRequest *request = [self JSONRequest:API(path, @{@"fields": @"id"})
                                                method:folderID.length ? @"PATCH" : @"POST" body:body];
        [self request:request reply:^(NSDictionary *json, NSHTTPURLResponse *response, NSError *error) {
            if (![json[@"id"] length] || response.statusCode < 200 || response.statusCode >= 300) {
                [self driveFailure:json response:response operation:^{ [self folder:key name:name parent:parent completion:completion]; }];
                return;
            }
            self.retries = 0;
            remember(json[@"id"]);
        }];
    }];
}

- (void)folders {
    [self folder:@"root-v1" name:@"X 收藏" parent:@"root" completion:^(NSString *root) {
        [self folder:[@"author-" stringByAppendingString:self.active[@"author"]] name:self.active[@"folderName"] parent:root completion:^(NSString *folder) {
            self.active[@"folder"] = folder;
            [self nextFile];
        }];
    }];
}

- (void)nextFile {
    NSArray *files = self.active[@"files"];
    for (NSUInteger index = 0; index < files.count; index++) {
        NSMutableDictionary *file = files[index];
        if ([file[@"done"] boolValue] || [file[@"error"] length]) continue;
        self.active[@"fileIndex"] = @(index);
        self.recoveringExpiredUpload = NO;
        if ([file[@"type"] integerValue] == 1 && ![self ensureOriginalPhoto:file index:index]) return;
        NSString *key = DriveFileKey(self.active, index);
        [self find:key parent:self.active[@"folder"] completion:^(NSDictionary *found) {
            if (![self satisfyFromDrive:found file:file]) {
                [self prepare:file key:key index:index];
            }
        }];
        return;
    }
    NSUInteger missing = 0;
    for (NSDictionary *file in files) if (![file[@"done"] boolValue]) missing++;
    [self stop:missing ? @"failed" : @"complete"
        message:missing ? [NSString stringWithFormat:@"%lu 个文件未保存，点按查看和重试", (unsigned long)missing] : @"已确认全部上传到 Google Drive"];
}

- (BOOL)satisfyFromDrive:(NSDictionary *)found file:(NSMutableDictionary *)file {
    NSString *driveID = found[@"id"];
    BOOL photo = [file[@"type"] integerValue] == 1;
    BOOL hasData = ValidDriveID(driveID) && [found[@"size"] longLongValue] > 0;
    if (hasData && (!photo || [found[@"appProperties"][@"nfbPhotoQuality"] isEqualToString:OriginalPhotoPolicy])) {
        [self finishFile:file driveID:driveID];
        return YES;
    }
    if (!photo) return NO;
    if (ValidDriveID(driveID) && ![found[@"mimeType"] hasPrefix:@"image/"]) {
        [self recordFailure:file message:@"Drive 同一归档位置已有其他类型的文件，无法更新为原图"];
        return YES;
    }
    NSString *replacement = ValidDriveID(driveID) ? driveID : nil;
    NSString *previous = file[@"replaceDriveID"];
    if (replacement != previous && ![replacement isEqualToString:previous]) {
        [file removeObjectForKey:@"session"];
        file[@"replaceDriveID"] = replacement;
    }
    return NO;
}

- (BOOL)ensureOriginalPhoto:(NSMutableDictionary *)file index:(NSUInteger)index {
    NSURL *original = OriginalPhotoURL(MediaURL(file[@"source"]));
    if (!original) {
        [self recordFailure:file message:@"无法取得这张图片的原图地址，更新帖子后可重试"];
        return NO;
    }
    if ([file[@"photoPolicy"] isEqualToString:OriginalPhotoPolicy] &&
        [file[@"source"] isEqualToString:original.absoluteString]) return YES;
    NSURL *local = [self localFile:index];
    NSFileManager *manager = NSFileManager.defaultManager;
    if ([manager fileExistsAtPath:local.path] && ![manager removeItemAtURL:local error:nil]) {
        [self recordFailure:file message:@"无法清理旧画质的本机下载缓存"];
        return NO;
    }
    [file removeObjectsForKeys:@[@"name", @"mime", @"session", @"downloadResume", @"replaceDriveID"]];
    file[@"source"] = original.absoluteString;
    file[@"photoPolicy"] = OriginalPhotoPolicy;
    if ([self save]) return YES;
    [self stop:@"failed" message:@"无法保存原图下载状态"];
    return NO;
}

- (NSURL *)localFile:(NSUInteger)index {
    return [self localFileForJob:self.active index:index];
}

- (NSURL *)localFileForJob:(NSDictionary *)job index:(NSUInteger)index {
    NSString *name = [NSString stringWithFormat:@"%@-%lu.data", job[@"id"], (unsigned long)index];
    return [self.directory URLByAppendingPathComponent:name];
}

- (BOOL)saveMediaMetadata:(NSMutableDictionary *)file mime:(NSString *)mime index:(NSUInteger)index {
    file[@"mime"] = mime;
    file[@"name"] = [NSString stringWithFormat:@"%@ - %02lu.%@", self.active[@"prefix"],
                     (unsigned long)DriveFileIndex(self.active, index), MediaExtensions()[mime]];
    [file removeObjectForKey:@"downloadResume"];
    return [self save];
}

- (void)recordFailure:(NSMutableDictionary *)file message:(NSString *)message {
    file[@"error"] = message;
    self.retries = 0;
    if (![self save]) { [self stop:@"failed" message:@"无法保存任务进度"]; return; }
    [self nextFile];
}

- (void)finishFile:(NSMutableDictionary *)file driveID:(NSString *)driveID {
    file[@"done"] = @YES;
    file[@"driveID"] = driveID;
    [file removeObjectForKey:@"session"];
    [file removeObjectForKey:@"downloadResume"];
    [file removeObjectForKey:@"replaceDriveID"];
    self.retries = 0;
    self.recoveringExpiredUpload = NO;
    if (![self save]) { [self stop:@"failed" message:@"无法保存任务进度"]; return; }
    [NSFileManager.defaultManager removeItemAtURL:[self localFile:[self.active[@"fileIndex"] unsignedIntegerValue]] error:nil];
    [self nextFile];
}

- (void)selectVideoForFile:(NSMutableDictionary *)file playlist:(NSURL *)playlist key:(NSString *)key index:(NSUInteger)index {
    NSUInteger generation = self.generation;
    self.active[@"message"] = @"正在比较视频画质";
    if (![self save]) { [self stop:@"failed" message:@"无法保存视频选择进度"]; return; }
    self.mediaSession = [FFprobeKit executeWithArgumentsAsync:@[
        @"-v", @"error", @"-protocol_whitelist", @"https,tls,tcp,crypto",
        @"-rw_timeout", @"12000000", @"-show_programs", @"-of", @"json", playlist.absoluteString
    ] withCompleteCallback:^(FFprobeSession *session) {
        NSData *data = [[session getOutput] dataUsingEncoding:NSUTF8StringEncoding];
        id json = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self.generation || !self.active) return;
            self.mediaSession = nil;
            NSDictionary *best = nil;
            BOOL bestHasAudio = NO;
            long long bestPixels = 0, bestBitrate = 0;
            NSArray *programs = [json isKindOfClass:NSDictionary.class] ? json[@"programs"] : nil;
            BOOL probeOK = [ReturnCode isSuccess:[session getReturnCode]] && [programs isKindOfClass:NSArray.class] && programs.count > 0;
            for (NSDictionary *program in programs) {
                if (![program[@"program_id"] isKindOfClass:NSNumber.class]) continue;
                BOOL hasAudio = NO;
                for (NSDictionary *stream in program[@"streams"]) {
                    if ([stream[@"codec_type"] isEqualToString:@"audio"]) hasAudio = YES;
                }
                for (NSDictionary *stream in program[@"streams"]) {
                    if (![stream[@"codec_type"] isEqualToString:@"video"]) continue;
                    long long pixels = [stream[@"width"] longLongValue] * [stream[@"height"] longLongValue];
                    long long bitrate = [stream[@"bit_rate"] longLongValue] ?: [program[@"tags"][@"variant_bitrate"] longLongValue];
                    if (pixels > 0 && (!best || BetterVideo(pixels, bitrate, bestPixels, bestBitrate))) {
                        best = program;
                        bestHasAudio = hasAudio;
                        bestPixels = pixels;
                        bestBitrate = bitrate;
                    }
                }
            }
            long long mp4Pixels = [file[@"videoPixels"] longLongValue] ?: VideoPixels(file[@"source"]);
            BOOL hlsOnly = [file[@"playlist"] boolValue];
            if (!probeOK) {
                // A failed probe must not permanently lock in the lower MP4 quality.
                if (self.retries < 2) {
                    [self retry:@"视频画质探测失败，正在重试" operation:^{
                        [self selectVideoForFile:file playlist:playlist key:key index:index];
                    }];
                    return;
                }
                if (hlsOnly) { [self stop:@"failed" message:@"无法解析视频清晰度，请重试"]; return; }
                // MP4 fallback for this attempt only; manual retry clears these keys.
                file[@"selectedPlaylist"] = @NO;
                file[@"probeFallback"] = @YES;
                if (![self save]) { [self stop:@"failed" message:@"无法保存视频画质选择"]; return; }
                [self prepare:file key:key index:index];
                return;
            }
            BOOL useHLS = hlsOnly || (best && BetterVideo(bestPixels, bestBitrate, mp4Pixels, [file[@"videoBitrate"] longLongValue]));
            file[@"selectedPlaylist"] = @(useHLS);
            if (useHLS && best) {
                file[@"videoProgram"] = best[@"program_id"];
                file[@"videoProgramHasAudio"] = @(bestHasAudio);
            }
            if (![self save]) { [self stop:@"failed" message:@"无法保存视频画质选择"]; return; }
            [self prepare:file key:key index:index];
        });
    }];
}

- (void)prepare:(NSMutableDictionary *)file key:(NSString *)key index:(NSUInteger)index {
    NSURL *local = [self localFile:index];
    if (file[@"text"] && ![NSFileManager.defaultManager fileExistsAtPath:local.path]) {
        NSData *data = [file[@"text"] dataUsingEncoding:NSUTF8StringEncoding];
        if (![data writeToURL:local options:NSDataWritingAtomic error:nil]) {
            [self recordFailure:file message:@"无法写入正文"]; return;
        }
    }
    if ([NSFileManager.defaultManager fileExistsAtPath:local.path] && [file[@"mime"] length] && [file[@"name"] length]) {
        [self upload:file key:key index:index offset:nil];
        return;
    }
    if ([NSFileManager.defaultManager fileExistsAtPath:local.path]) {
        NSString *mime = DownloadedMediaType(local);
        if (mime) {
            if (![self saveMediaMetadata:file mime:mime index:index]) {
                [self stop:@"failed" message:@"无法恢复下载记录"]; return;
            }
            [self upload:file key:key index:index offset:nil];
            return;
        }
        // Preserve an unreadable file until a complete replacement is available.
    }

    NSURL *source = MediaURL(file[@"source"]);
    if (!source) { [self recordFailure:file message:@"此附件没有可保存的媒体文件地址"]; return; }
    NSURL *playlist = MediaURL(file[@"playlistSource"]);
    if (!playlist && [file[@"playlist"] boolValue]) playlist = source;
    if (playlist && [file[@"type"] integerValue] == 3 && !file[@"selectedPlaylist"]) {
        [self selectVideoForFile:file playlist:playlist key:key index:index];
        return;
    }
    BOOL usePlaylist = [file[@"selectedPlaylist"] boolValue] || [file[@"playlist"] boolValue];
    if (usePlaylist && playlist) source = playlist;
    self.active[@"message"] = [NSString stringWithFormat:@"下载附件 %lu", (unsigned long)index];
    if (![self save]) { [self stop:@"failed" message:@"无法保存下载进度"]; return; }
    NSUInteger generation = self.generation;
    if (usePlaylist) {
        NSURL *temporary = [local URLByAppendingPathExtension:[NSUUID.UUID.UUIDString stringByAppendingString:@".mp4"]];
        NSMutableArray *args = [@[@"-nostdin", @"-protocol_whitelist", @"https,tls,tcp,crypto",
            @"-rw_timeout", @"15000000", @"-i", source.absoluteString] mutableCopy];
        NSNumber *program = file[@"videoProgram"];
        if (program) {
            NSString *prefix = [NSString stringWithFormat:@"0:p:%@", program];
            [args addObjectsFromArray:@[@"-map", [prefix stringByAppendingString:@":v:0"]]];
            // X HLS v2 often keeps audio in a separate rendition outside the video program.
            [args addObjectsFromArray:@[@"-map", [file[@"videoProgramHasAudio"] boolValue] ?
                [prefix stringByAppendingString:@":a:0?"] : @"0:a:0?"]];
        }
        // Without program data FFmpeg selects the highest-resolution video automatically.
        [args addObjectsFromArray:@[@"-sn", @"-dn", @"-c", @"copy", @"-movflags", @"+faststart", temporary.path]];
        self.mediaSession = [FFmpegKit executeWithArgumentsAsync:args withCompleteCallback:^(FFmpegSession *session) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (generation != self.generation || !self.active) {
                    [NSFileManager.defaultManager removeItemAtURL:temporary error:nil];
                    return;
                }
                self.mediaSession = nil;
                BOOL ok = [ReturnCode isSuccess:[session getReturnCode]] &&
                    [self installDownload:temporary to:local];
                if (!ok) {
                    [NSFileManager.defaultManager removeItemAtURL:temporary error:nil];
                    [self retry:@"串流视频保存失败，请重试" operation:^{ [self prepare:file key:key index:index]; }];
                    return;
                }
                self.retries = 0;
                if (![self saveMediaMetadata:file mime:@"video/mp4" index:index]) {
                    [self stop:@"failed" message:@"无法保存下载进度"]; return;
                }
                [self upload:file key:key index:index offset:nil];
            });
        }];
        return;
    }
    NSData *resume = file[@"downloadResume"] ? [[NSData alloc] initWithBase64EncodedString:file[@"downloadResume"] options:0] : nil;
    BOOL photo = [file[@"type"] integerValue] == 1;
    void (^done)(NSURL *, NSURLResponse *, NSError *) = ^(NSURL *location, NSURLResponse *response, NSError *error) {
        // The download location expires when this callback returns.
        NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
        NSString *mime = response.MIMEType.lowercaseString;
        NSString *extension = MediaExtensions()[mime ?: @""];
        NSURL *temporary = nil;
        BOOL originalPhoto = !photo || ([mime hasPrefix:@"image/"] && IsOriginalPhotoResponse(source, response.URL));
        if (!error && location && extension && http.statusCode >= 200 && http.statusCode < 300 &&
            MediaURL(response.URL.absoluteString) && originalPhoto) {
            temporary = [local URLByAppendingPathExtension:NSUUID.UUID.UUIDString];
            if (![NSFileManager.defaultManager moveItemAtURL:location toURL:temporary error:nil]) temporary = nil;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self.generation || !self.active) {
                if (temporary) [NSFileManager.defaultManager removeItemAtURL:temporary error:nil];
                return;
            }
            self.network = nil;
            [file removeObjectForKey:@"downloadResume"];
            if (temporary) {
                if (![self installDownload:temporary to:local]) {
                    [NSFileManager.defaultManager removeItemAtURL:temporary error:nil];
                    [self recordFailure:file message:@"无法保存下载的文件"]; return;
                }
                self.retries = 0;
                if (![self saveMediaMetadata:file mime:mime index:index]) {
                    [self stop:@"failed" message:@"无法保存下载进度"]; return;
                }
                [self upload:file key:key index:index offset:nil];
            } else if (error || http.statusCode == 429 || http.statusCode >= 500) {
                NSData *checkpoint = error.userInfo[NSURLSessionDownloadTaskResumeData];
                if (checkpoint.length) file[@"downloadResume"] = [checkpoint base64EncodedStringWithOptions:0];
                [self retry:@"媒体下载失败，请重试" operation:^{ [self prepare:file key:key index:index]; }];
            } else {
                [self recordFailure:file message:photo ? @"X 未返回可保存的原图，可稍后重试" : @"媒体已失效，或返回了无法保存的格式"];
            }
        });
    };
    if (resume.length) self.network = [self.session downloadTaskWithResumeData:resume completionHandler:done];
    else self.network = [self.session downloadTaskWithURL:source completionHandler:done];
    [self.network resume];
}

- (BOOL)installDownload:(NSURL *)temporary to:(NSURL *)local {
    NSFileManager *manager = NSFileManager.defaultManager;
    if ([manager fileExistsAtPath:local.path]) {
        return [manager replaceItemAtURL:local withItemAtURL:temporary backupItemName:nil
                                  options:NSFileManagerItemReplacementUsingNewMetadataOnly
                         resultingItemURL:nil error:nil];
    }
    return [manager moveItemAtURL:temporary toURL:local error:nil];
}

- (void)upload:(NSMutableDictionary *)file key:(NSString *)key index:(NSUInteger)index offset:(NSNumber *)offset {
    NSURL *local = [self localFile:index];
    NSNumber *sizeValue = nil;
    [local getResourceValue:&sizeValue forKey:NSURLFileSizeKey error:nil];
    unsigned long long size = sizeValue.unsignedLongLongValue;
    if (!size) { [self recordFailure:file message:@"本机文件为空或丢失"]; return; }

    if (![file[@"session"] length]) {
        NSString *replaceID = file[@"replaceDriveID"];
        BOOL replace = ValidDriveID(replaceID);
        NSMutableDictionary *properties = [@{@"nfbArchiveKey": key} mutableCopy];
        if ([file[@"type"] integerValue] == 1) properties[@"nfbPhotoQuality"] = OriginalPhotoPolicy;
        NSMutableDictionary *body = [@{@"name": file[@"name"], @"mimeType": file[@"mime"], @"appProperties": properties} mutableCopy];
        if (!replace) body[@"parents"] = @[self.active[@"folder"]];
        if (!HasTextFile(self.active) && index == 0) {
            body[@"description"] = [NSString stringWithFormat:@"%@\n%@\n%@", self.active[@"folderName"],
                                    self.active[@"timestamp"], self.active[@"link"]];
        }
        NSString *path = replace ? [@"/upload/drive/v3/files/" stringByAppendingString:replaceID] : @"/upload/drive/v3/files";
        NSMutableURLRequest *request = [self JSONRequest:API(path, @{@"uploadType": @"resumable", @"fields": @"id,size"})
                                                  method:replace ? @"PATCH" : @"POST" body:body];
        [request setValue:file[@"mime"] forHTTPHeaderField:@"X-Upload-Content-Type"];
        [request setValue:sizeValue.stringValue forHTTPHeaderField:@"X-Upload-Content-Length"];
        [self request:request reply:^(NSDictionary *json, NSHTTPURLResponse *response, NSError *error) {
            NSString *location = [response valueForHTTPHeaderField:@"Location"];
            NSURL *session = [NSURL URLWithString:location ?: @""];
            if (response.statusCode != 200 || ![session.scheme isEqualToString:@"https"] ||
                ![session.host isEqualToString:@"www.googleapis.com"]) {
                [self driveFailure:json response:response operation:^{ [self upload:file key:key index:index offset:nil]; }]; return;
            }
            file[@"session"] = location;
            if (![self save]) { [self stop:@"failed" message:@"无法写入续传记录"]; return; }
            [self upload:file key:key index:index offset:@0];
        }];
        return;
    }

    NSURL *session = [NSURL URLWithString:file[@"session"]];
    if (![session.scheme isEqualToString:@"https"] || ![session.host isEqualToString:@"www.googleapis.com"]) {
        [self recordFailure:file message:@"无效的 Drive 续传会话"]; return;
    }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:session];
    request.HTTPMethod = @"PUT";
    unsigned long long start = offset.unsignedLongLongValue;
    NSData *chunk = nil;
    if (offset && start < size) {
        NSFileHandle *reader = [NSFileHandle fileHandleForReadingFromURL:local error:nil];
        if ([reader seekToOffset:start error:nil]) chunk = [reader readDataUpToLength:(NSUInteger)MIN(ChunkSize, size - start) error:nil];
        [reader closeFile];
        if (!chunk.length) { [self recordFailure:file message:@"无法读取待上传文件"]; return; }
    }
    request.HTTPBody = chunk ?: [NSData data];
    [request setValue:chunk ? file[@"mime"] : @"application/octet-stream" forHTTPHeaderField:@"Content-Type"];
    [request setValue:chunk ? [NSString stringWithFormat:@"bytes %llu-%llu/%llu", start, start + chunk.length - 1, size] :
                              [NSString stringWithFormat:@"bytes */%llu", size] forHTTPHeaderField:@"Content-Range"];
    if (offset) {
        self.active[@"message"] = [NSString stringWithFormat:@"上传文件 %lu/%lu · %.0f%%",
            (unsigned long)(index + 1), (unsigned long)[self.active[@"files"] count], 100.0 * start / size];
        // Progress is only in-memory; avoid rewriting queue.json on every chunk.
        [NSNotificationCenter.defaultCenter postNotificationName:Changed object:nil];
    }
    [self request:request reply:^(NSDictionary *json, NSHTTPURLResponse *response, NSError *error) {
        NSInteger code = response.statusCode;
        if ((code == 200 || code == 201) && [json[@"id"] length] && [json[@"size"] longLongValue] > 0 &&
            (unsigned long long)[json[@"size"] longLongValue] == size) {
            [self finishFile:file driveID:json[@"id"]];
        } else if (code == 308) {
            NSString *range = [response valueForHTTPHeaderField:@"Range"];
            unsigned long long next = range.length ? [[[range componentsSeparatedByString:@"-"] lastObject] longLongValue] + 1 : 0;
            if (next >= size || (chunk && next <= start)) {
                [self retry:@"Drive 未确认接收分片，请重试" operation:^{ [self upload:file key:key index:index offset:nil]; }];
                return;
            }
            self.retries = 0;
            [self upload:file key:key index:index offset:@(next)];
        } else if (code == 404) {
            if (self.recoveringExpiredUpload) { [self recordFailure:file message:@"Drive 续传会话已失效"]; return; }
            self.recoveringExpiredUpload = YES;
            [file removeObjectForKey:@"session"];
            [self find:key parent:self.active[@"folder"] completion:^(NSDictionary *found) {
                if (![self satisfyFromDrive:found file:file]) [self upload:file key:key index:index offset:nil];
            }];
        } else {
            [self driveFailure:json response:response operation:^{ [self upload:file key:key index:index offset:nil]; }];
        }
    }];
}
@end

static void Message(UIViewController *presenter, NSString *title, NSString *message) {
    if (!presenter.view.window || presenter.presentedViewController) return;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [presenter presentViewController:alert animated:YES completion:nil];
}


// The scanner owns separate native controllers, so programmatic scrolling
// cannot move the profile the user was reading.
static char ArchiveScannerKey;

@interface NFBArchiveScanner : UIViewController
@property (nonatomic, strong) NSMutableArray *sources;
@property (nonatomic, copy) NSArray *sourceFactories;
@property (nonatomic, strong) NSMutableIndexSet *retrySources;
@property (nonatomic, strong) NSMutableIndexSet *retriedSources;
@property (nonatomic, strong) NSMutableDictionary *batch;
@property (nonatomic, strong) NSMutableArray *states;
@property (nonatomic, strong) NSMapTable *raw;
@property (nonatomic, strong) NSHashTable *initialized;
@property (nonatomic, strong) NSMutableSet<NSString *> *processedPosts;
@property (nonatomic, strong) UILabel *label;
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, copy) NSArray *lastSignature;
@property (nonatomic) NSTimeInterval lastAdvance;
@property (nonatomic) NSTimeInterval lastScroll;
@property (nonatomic) NSTimeInterval lastTick;
@property (nonatomic) NSTimeInterval lastSave;
@property (nonatomic) NSUInteger quietScrolls;
@property (nonatomic) NSUInteger sourceIndex;
@property (nonatomic) BOOL paused;
@end

static NSDictionary *MatchingMedia(NSDictionary *old, NSArray *freshFiles, NSArray *oldFiles) {
    NSString *identity = old[@"mediaID"];
    NSURL *oldURL = MediaURL(old[@"source"]);
    NSURL *oldOriginal = [old[@"type"] integerValue] == 1 ? OriginalPhotoURL(oldURL) : nil;
    NSDictionary *onlyCandidate = nil;
    NSUInteger candidates = 0, oldCandidates = 0;
    for (NSDictionary *item in freshFiles) {
        NSURL *newURL = MediaURL(item[@"source"]);
        if (!newURL || ![old[@"type"] isEqual:item[@"type"]]) continue;
        if (identity.length && [identity isEqualToString:item[@"mediaID"]]) return item;
        if (!identity.length || ![item[@"mediaID"] length]) {
            NSURL *comparable = oldOriginal ?: oldURL;
            if ([comparable.host isEqualToString:newURL.host] && [comparable.path isEqualToString:newURL.path]) return item;
        }
        onlyCandidate = item;
        candidates++;
    }
    if (identity.length || oldURL || candidates != 1 || freshFiles.count != oldFiles.count) return nil;
    for (NSDictionary *item in oldFiles) if ([old[@"type"] isEqual:item[@"type"]]) oldCandidates++;
    return oldCandidates == 1 ? onlyCandidate : nil;
}

static BOOL RefreshMissingMedia(NFBArchiveQueue *queue, NSMutableDictionary *job, NSArray *freshFiles) {
    if (job == queue.active || [job[@"state"] isEqualToString:@"complete"] || [job[@"driveRemovalPending"] boolValue]) return NO;
    BOOL refreshed = NO;
    NSArray *oldFiles = job[@"files"];
    NSUInteger firstMedia = HasTextFile(job) && oldFiles.count ? 1 : 0;
    NSArray *oldMedia = [oldFiles subarrayWithRange:NSMakeRange(firstMedia, oldFiles.count - firstMedia)];
    if ([freshFiles.firstObject[@"text"] isKindOfClass:NSString.class]) {
        freshFiles = [freshFiles subarrayWithRange:NSMakeRange(1, freshFiles.count - 1)];
    }
    for (NSUInteger index = firstMedia; index < oldFiles.count; index++) {
        NSMutableDictionary *file = oldFiles[index];
        if ([file[@"done"] boolValue]) continue;
        NSURL *local = [queue localFileForJob:job index:index];
        BOOL cacheMatchesPolicy = [file[@"type"] integerValue] != 1 || [file[@"photoPolicy"] isEqualToString:OriginalPhotoPolicy];
        if (cacheMatchesPolicy && [NSFileManager.defaultManager fileExistsAtPath:local.path] &&
            ([file[@"mime"] length] || DownloadedMediaType(local))) continue;
        NSDictionary *fresh = MatchingMedia(file, freshFiles, oldMedia);
        if (!fresh) continue;
        BOOL sourceChanged = ![fresh[@"source"] isEqualToString:file[@"source"]];
        BOOL playlistChanged = [file[@"type"] integerValue] == 3 && [fresh[@"playlistSource"] length] &&
                               ![fresh[@"playlistSource"] isEqualToString:file[@"playlistSource"]];
        if (!sourceChanged && !playlistChanged) continue;
        file[@"source"] = fresh[@"source"];
        file[@"playlist"] = fresh[@"playlist"] ?: @NO;
        file[@"mediaID"] = fresh[@"mediaID"] ?: @"";
        file[@"playlistSource"] = fresh[@"playlistSource"] ?: @"";
        file[@"videoPixels"] = fresh[@"videoPixels"] ?: @0;
        file[@"videoBitrate"] = fresh[@"videoBitrate"] ?: @0;
        [file removeObjectsForKeys:@[@"downloadResume", @"session", @"error", @"photoPolicy", @"selectedPlaylist", @"videoProgram", @"videoProgramHasAudio", @"probeFallback"]];
        refreshed = YES;
    }
    return refreshed;
}

static NSMutableDictionary *ArchiveJob(NFBArchiveQueue *queue, NSDictionary *snapshot, NSString *account) {
    for (NSMutableDictionary *job in queue.jobs) {
        if ([job[@"account"] isEqualToString:account] && [job[@"post"] isEqualToString:snapshot[@"post"]]) return job;
    }
    NSMutableDictionary *job = [snapshot mutableCopy];
    [job addEntriesFromDictionary:@{@"id": NSUUID.UUID.UUIDString, @"account": account,
                                    @"state": @"waiting", @"message": @"等待上传"}];
    [queue.jobs insertObject:job atIndex:0];
    return job;
}

static BOOL IsArchiveTimelineDecoration(id model) {
    NSString *name = NSStringFromClass(object_getClass(model));
    return [@[@"_TtC10TwitterURT24URTModuleHeaderViewModel",
              @"_TtC10TwitterURT24URTModuleFooterViewModel",
              @"_TtC10TwitterURT33URTModuleSeparatorFooterViewModel",
              @"URTTimelineMessageItemViewModel"] containsObject:name ?: @""];
}

static void DisplayScanner(UIViewController *presenter, NFBArchiveScanner *scanner) {
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:scanner];
    nav.modalPresentationStyle = UIModalPresentationFullScreen;
    [presenter presentViewController:nav animated:YES completion:nil];
}

void NFBArchiveCaptureSections(id controller, NSArray *sections) {
    NSHashTable *owners = objc_getAssociatedObject(controller, &ArchiveScannerKey);
    NFBArchiveScanner *scanner = owners.anyObject;
    if (!scanner || ![sections isKindOfClass:NSArray.class]) return;
    [scanner.raw setObject:sections forKey:controller];
}

@implementation NFBArchiveScanner

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"主页媒体归档";
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.raw = [NSMapTable weakToStrongObjectsMapTable];
    self.initialized = [NSHashTable weakObjectsHashTable];
    self.processedPosts = [NSMutableSet set];
    self.retrySources = [NSMutableIndexSet indexSet];
    self.retriedSources = [NSMutableIndexSet indexSet];
    self.states = [@[@"等待", @"等待"] mutableCopy];
    self.label = [[UILabel alloc] init];
    self.label.numberOfLines = 0;
    self.label.textColor = UIColor.labelColor;
    self.label.backgroundColor = UIColor.systemBackgroundColor;
    self.label.textAlignment = NSTextAlignmentCenter;
    self.label.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.label];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.label.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:24],
        [self.label.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-24],
        [self.label.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [self.label.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor]
    ]];
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"关闭"
        style:UIBarButtonItemStylePlain target:self action:@selector(close)];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"暂停"
        style:UIBarButtonItemStylePlain target:self action:@selector(togglePause)];
    self.label.text = @"正在准备两路媒体列表…";
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (!self.timer && [self.batch[@"state"] isEqualToString:@"scanning"]) {
        [self mountSource];
        if (![self.batch[@"state"] isEqualToString:@"scanning"]) return;
        __weak NFBArchiveScanner *weakSelf = self;
        self.timer = [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *timer) {
            NFBArchiveScanner *scanner = weakSelf;
            if (!scanner) { [timer invalidate]; return; }
            [scanner tick];
        }];
    }
}

- (void)dealloc { [self.timer invalidate]; }

- (void)mountSource {
    UIViewController *source = self.sources[self.sourceIndex];
    self.lastSignature = nil;
    self.lastAdvance = NSProcessInfo.processInfo.systemUptime;
    self.lastTick = self.lastAdvance;
    self.lastScroll = 0;
    self.lastSave = 0;
    self.quietScrolls = 0;
    [self.processedPosts removeAllObjects];
    self.states[self.sourceIndex] = [self.retriedSources containsIndex:self.sourceIndex] ? @"正在重试" : @"正在加载";
    self.batch[@"sources"] = [self.states copy];
    SEL setter = @selector(setLoadingDelegate:);
    if (![source isKindOfClass:objc_getClass("T1URTViewController")] || source.parentViewController || ![source respondsToSelector:setter]) {
        [self finishSource:@"列表不可用" retry:NO];
        return;
    }
    NSHashTable *owners = [NSHashTable weakObjectsHashTable];
    [owners addObject:self];
    objc_setAssociatedObject(source, &ArchiveScannerKey, owners, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    ((void (*)(id, SEL, id))objc_msgSend)(source, setter, self);
    [self addChildViewController:source];
    [source beginAppearanceTransition:YES animated:NO];
    source.view.frame = self.view.bounds;
    source.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    source.view.userInteractionEnabled = NO;
    source.view.accessibilityElementsHidden = YES;
    [self.view insertSubview:source.view belowSubview:self.label];
    [source didMoveToParentViewController:self];
    [source endAppearanceTransition];
    if (![self.raw objectForKey:source]) {
        NSArray *current = ObjectValue(source, @"sections");
        if ([current isKindOfClass:NSArray.class]) [self.raw setObject:current forKey:source];
    }
    self.label.text = [self summary];
}

- (void)unmountSource:(UIViewController *)source {
    if (![source isKindOfClass:UIViewController.class] || source.parentViewController != self) return;
    objc_setAssociatedObject(source, &ArchiveScannerKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    SEL setter = @selector(setLoadingDelegate:);
    if ([source respondsToSelector:setter]) ((void (*)(id, SEL, id))objc_msgSend)(source, setter, nil);
    [source beginAppearanceTransition:NO animated:NO];
    [source willMoveToParentViewController:nil];
    [source.view removeFromSuperview];
    [source endAppearanceTransition];
    [source removeFromParentViewController];
}

- (void)urtViewControllerDidBeginInitialLoading:(UIViewController *)source {
    if (source == self.sources[self.sourceIndex]) self.lastAdvance = NSProcessInfo.processInfo.systemUptime;
}

- (void)urtViewController:(UIViewController *)source didLoadTimelineInitially:(BOOL)hasContent {
    if ([self.sources containsObject:source]) [self.initialized addObject:source];
}

- (NSString *)summary {
    return [NSString stringWithFormat:@"照片 %@ · 视频 %@\n已发现 %lu 条", self.states[0], self.states[1],
            (unsigned long)[self.batch[@"posts"] count]];
}

- (void)togglePause {
    NSDictionary *removing = NFBArchiveQueue.shared.removing;
    if (self.paused && [removing[@"account"] isEqual:self.batch[@"account"]] &&
        [removing[@"author"] isEqual:self.batch[@"author"]]) {
        Message(self, @"暂时无法继续", @"请等待该博主的 Drive 删除操作完成。");
        return;
    }
    if (self.paused) [self.processedPosts intersectSet:[NSSet setWithArray:self.batch[@"posts"]]];
    self.paused = !self.paused;
    self.lastAdvance = NSProcessInfo.processInfo.systemUptime;
    self.batch[@"state"] = self.paused ? @"paused" : @"scanning";
    self.batch[@"message"] = self.paused ? @"已暂停扫描" : [self summary];
    [NFBArchiveQueue.shared save];
    self.navigationItem.rightBarButtonItem.title = self.paused ? @"继续" : @"暂停";
    self.label.text = self.paused ? [@"已暂停\n" stringByAppendingString:[self summary]] : [self summary];
}

- (void)close {
    if (self.timer) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"确定中断主页归档扫描？"
            message:[NSString stringWithFormat:@"已发现 %lu 条帖子会保留并排队上传，可随时回到该主页继续扫描。",
                     (unsigned long)[self.batch[@"posts"] count]]
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"继续扫描" style:UIAlertActionStyleCancel handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:@"中断并关闭" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
            if (self.timer) [self stop:@"interrupted" message:@"扫描中断。回到该主页重新发起可继续归档，已发现的帖子会去重。"];
            [self dismissViewControllerAnimated:YES completion:nil];
        }]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)openTasks {
    [self.navigationController pushViewController:ArchiveTaskList() animated:YES];
}

- (void)stop:(NSString *)state message:(NSString *)message {
    [self.timer invalidate];
    self.timer = nil;
    for (UIViewController *source in self.sources) [self unmountSource:source];
    self.batch[@"state"] = state;
    self.batch[@"message"] = message;
    self.batch[@"sources"] = [self.states copy];
    if (![NFBArchiveQueue.shared save]) message = @"无法保存扫描进度";
    if ([state isEqualToString:@"scanned"] || [state isEqualToString:@"incomplete"]) {
        UINotificationFeedbackGenerator *haptic = [[UINotificationFeedbackGenerator alloc] init];
        [haptic notificationOccurred:[state isEqualToString:@"scanned"] ? UINotificationFeedbackTypeSuccess : UINotificationFeedbackTypeWarning];
    }
    self.label.text = [NSString stringWithFormat:@"%@\n\n%@", [self summary], message];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"查看任务"
        style:UIBarButtonItemStylePlain target:self action:@selector(openTasks)];
    [NFBArchiveQueue.shared run];
}

- (void)finishSource:(NSString *)status retry:(BOOL)retry {
    NSUInteger finished = self.sourceIndex;
    self.states[finished] = status;
    if (retry && ![self.retriedSources containsIndex:finished]) [self.retrySources addIndex:finished];
    self.batch[@"sources"] = [self.states copy];
    if (![NFBArchiveQueue.shared save]) { [self stop:@"incomplete" message:@"无法保存分页进度"]; return; }
    [self unmountSource:self.sources[finished]];

    if (finished == 0 && [self.states[1] isEqualToString:@"等待"]) {
        self.sourceIndex = 1;
        [self mountSource];
        return;
    }
    NSUInteger next = self.retrySources.firstIndex;
    if (next != NSNotFound) {
        [self.retrySources removeIndex:next];
        [self.retriedSources addIndex:next];
        self.sourceIndex = next;
        NSString *rowPrefix = [NSString stringWithFormat:@"row:%lu:", (unsigned long)next];
        NSMutableArray *remaining = [NSMutableArray array];
        for (NSString *key in self.batch[@"unreadable"]) if (![key hasPrefix:rowPrefix]) [remaining addObject:key];
        self.batch[@"unreadable"] = remaining;
        UIViewController *(^factory)(void) = self.sourceFactories[next];
        UIViewController *fresh = factory();
        if (fresh == self.sources[1 - next] || fresh == self.sources[next]) fresh = nil;
        self.sources[next] = fresh ?: (id)NSNull.null;
        [self mountSource];
        return;
    }
    if (![self.states[0] isEqualToString:@"已到尾"] || ![self.states[1] isEqualToString:@"已到尾"]) {
        [self stop:@"incomplete" message:@"已保留并排队上传找到的帖子。未到尾的列表可从该主页重新扫描。"];
    } else if ([self.batch[@"unreadable"] count]) {
        [self stop:@"incomplete" message:[NSString stringWithFormat:@"%lu 个媒体条目无法确认，已保留可用项目",
                                           (unsigned long)[self.batch[@"unreadable"] count]]];
    } else {
        [self stop:@"scanned" message:@"两路扫描完成。上传结果可在任务中心查看。"];
    }
}

- (void)tick {
    if (self.paused || UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    if (![NFBDriveAuth.shared.account isEqualToString:self.batch[@"account"]]) {
        [self stop:@"incomplete" message:@"Google 账号已切换"]; return;
    }
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (now - self.lastTick > 5.0) self.lastAdvance = now;
    self.lastTick = now;
    UIViewController *source = self.sources[self.sourceIndex];
    NSArray *sections = [self.raw objectForKey:source];
    BOOL initialized = [self.initialized containsObject:source];
    NSMutableArray *signature = [NSMutableArray array];
    NSMutableSet *known = [NSMutableSet setWithArray:self.batch[@"posts"]];
    NSMutableSet *unreadable = [NSMutableSet setWithArray:self.batch[@"unreadable"]];
    BOOL changed = NO, error = NO, hasCursor = NO;
    Class statusClass = objc_getClass("URTTimelineStatusItemViewModel");
    Class statusAdapterClass = objc_getClass("T1TwitterCoreStatusViewModelAdapter");
    Class errorClass = objc_getClass("URTTimelineCursorErrorViewModel");
    Class cursorClass = objc_getClass("URTTimelineCursorViewModel");
    NFBArchiveQueue *queue = NFBArchiveQueue.shared;
    NSUInteger position = 0;
    for (NSArray *section in sections) {
        if (![section isKindOfClass:NSArray.class]) {
            if (initialized) {
                NSString *key = [NSString stringWithFormat:@"row:%lu:section:%lu", (unsigned long)self.sourceIndex, (unsigned long)position++];
                if (![unreadable containsObject:key]) { [unreadable addObject:key]; changed = YES; }
            }
            continue;
        }
        for (id row in section) {
            position++;
            id model = unwrapDataViewItem(row);
            if (errorClass && [model isKindOfClass:errorClass]) { error = YES; continue; }
            if (cursorClass && [model isKindOfClass:cursorClass]) {
                hasCursor = YES;
                [signature addObject:[model description]];
                continue;
            }
            NSNumber *identifier = IntegerValue(model, @"statusID");
            if (identifier.longLongValue <= 0) {
                id inner = ObjectValue(model, @"status");
                NSNumber *innerID = IntegerValue(inner, @"statusID");
                if (innerID.longLongValue > 0) {
                    model = inner;
                    identifier = innerID;
                }
            }
            NSString *postID = identifier.longLongValue > 0 ? identifier.stringValue : nil;
            BOOL status = (statusClass && [model isKindOfClass:statusClass]) ||
                          (statusAdapterClass && [model isKindOfClass:statusAdapterClass]) ||
                          (postID.length > 0 && ObjectValue(model, @"entities") != nil);
            if (!status || !postID.length) {
                if (!initialized || IsArchiveTimelineDecoration(model)) continue;
                NSString *entry = StringValue(model, @[@"entryID"]);
                NSString *key = postID.length ? postID : [NSString stringWithFormat:@"row:%lu:%@:%@",
                    (unsigned long)self.sourceIndex, NSStringFromClass(object_getClass(model)) ?: @"unknown",
                    entry.length ? entry : [@(position) stringValue]];
                if (![known containsObject:key] && ![unreadable containsObject:key]) {
                    [unreadable addObject:key];
                    changed = YES;
                }
                continue;
            }
            [signature addObject:postID];
            if ([self.processedPosts containsObject:postID]) continue;
            if ([IntegerValue(model, @"isRetweet") boolValue] ||
                [IntegerValue(UnderlyingStatus(model), @"isRetweet") boolValue]) continue;
            NSString *authorID = [IntegerValue(model, @"fromUserID") stringValue];
            if (authorID.length && ![authorID isEqualToString:self.batch[@"author"]]) continue;
            NSDictionary *snapshot = Snapshot(model);
            NSArray *files = snapshot[@"files"];
            NSUInteger mediaCount = files.count - (files.count && HasTextFile(snapshot) ? 1 : 0);
            if (![snapshot[@"author"] isEqualToString:self.batch[@"author"]] || !mediaCount) {
                if ([known containsObject:postID]) continue;
                if (![unreadable containsObject:postID]) {
                    [unreadable addObject:postID];
                    changed = YES;
                }
                continue;
            }
            NSMutableDictionary *job = ArchiveJob(queue, snapshot, self.batch[@"account"]);
            if (RefreshMissingMedia(queue, job, files)) {
                changed = YES;
                if ([job[@"state"] isEqualToString:@"failed"]) {
                    job[@"state"] = @"waiting";
                    job[@"message"] = @"已更新媒体链接，等待上传";
                }
            }
            [self.processedPosts addObject:postID];
            if ([unreadable containsObject:postID]) {
                [unreadable removeObject:postID];
                changed = YES;
            }
            if ([known containsObject:postID]) continue;
            [known addObject:postID];
            changed = YES;
        }
    }
    if (changed) {
        self.batch[@"posts"] = known.allObjects;
        self.batch[@"unreadable"] = unreadable.allObjects;
        // Throttle full queue.json rewrites; stop/finish always save.
        if (self.lastSave == 0 || now - self.lastSave >= 3.0) {
            if (![queue save]) { [self stop:@"incomplete" message:@"无法保存扫描进度"]; return; }
            self.lastSave = now;
        }
        [queue run];
    }

    if (![self.lastSignature isEqualToArray:signature]) {
        self.lastSignature = [signature copy];
        self.lastAdvance = now;
        self.quietScrolls = 0;
    }
    SEL tail = @selector(tfn_isContentScrolledToBottom);
    SEL scroll = @selector(scrollViewDidScroll:);
    UIScrollView *content = ObjectValue(source, @"tfn_contentScrollView") ?:
        ObjectValue(source, @"tableViewIfLoaded") ?: ObjectValue(source, @"collectionViewIfLoaded");
    BOOL canPage = [content isKindOfClass:UIScrollView.class] &&
                   [source respondsToSelector:tail] && [source respondsToSelector:scroll];
    BOOL loading = ([source respondsToSelector:@selector(isLoadingBottom)] &&
                    ((BOOL (*)(id, SEL))objc_msgSend)(source, @selector(isLoadingBottom))) ||
                   ([source respondsToSelector:@selector(isLoadingTop)] &&
                    ((BOOL (*)(id, SEL))objc_msgSend)(source, @selector(isLoadingTop)));
    BOOL atBottom = canPage && ((BOOL (*)(id, SEL))objc_msgSend)(source, tail);
    if (error) { [self finishSource:@"分页失败" retry:YES]; return; }
    // Being scrolled to the bottom only means a request may be in flight; the
    // list is finished only after several scrolls in a row brought nothing new.
    if (initialized && sections && canPage && !loading && atBottom &&
        self.quietScrolls >= (hasCursor ? 10 : 4)) {
        [self finishSource:@"已到尾" retry:NO];
        return;
    }
    if (now - self.lastAdvance > 45) {
        [self finishSource:initialized ? (canPage ? @"分页超时" : @"分页不可用") : @"加载超时" retry:YES];
        return;
    }
    if (initialized && canPage && !loading && now - self.lastScroll >= 2.0) {
        self.lastScroll = now;
        self.states[self.sourceIndex] = @"扫描中";
        [source.view layoutIfNeeded];
        [content layoutIfNeeded];
        UIEdgeInsets inset = content.adjustedContentInset;
        CGFloat minY = -inset.top;
        CGFloat bottom = MAX(minY, ceil(content.contentSize.height - content.bounds.size.height + inset.bottom));
        if (bottom > minY + 1.0 && fabs(content.contentOffset.y - bottom) <= 0.5) {
            [content setContentOffset:CGPointMake(content.contentOffset.x, bottom - 2.0) animated:NO];
            [content layoutIfNeeded];
            [content setContentOffset:CGPointMake(content.contentOffset.x, bottom) animated:NO];
            [content layoutIfNeeded];
        } else if (fabs(content.contentOffset.y - bottom) > 0.5) {
            [content setContentOffset:CGPointMake(content.contentOffset.x, bottom) animated:NO];
            [content layoutIfNeeded];
        }
        ((void (*)(id, SEL, id))objc_msgSend)(source, scroll, content);
        if (self.quietScrolls >= 1 && [source respondsToSelector:@selector(loadBottom:)] &&
            !([source respondsToSelector:@selector(isLoadingBottom)] &&
              ((BOOL (*)(id, SEL))objc_msgSend)(source, @selector(isLoadingBottom)))) {
            ((void (*)(id, SEL, id))objc_msgSend)(source, @selector(loadBottom:), nil);
        }
        self.quietScrolls++;
    }
    self.label.text = [self summary];
}
@end

void NFBArchiveProfile(UIViewController *presenter, id author,
                       UIViewController *(^photos)(void), UIViewController *(^videos)(void)) {
    NSNumber *privacy = IntegerValue(author, @"protectedUser");
    NSString *authorID = [IntegerValue(author, @"userID") stringValue];
    NSString *handle = StringValue(author, @[@"username"]);
    if (!privacy || privacy.boolValue || !authorID.length || !handle.length) {
        Message(presenter, @"无法归档", @"仅支持能确认身份的公开主页。");
        return;
    }
    void (^start)(void) = ^{
        if (!presenter.view.window || presenter.presentedViewController) return;
        NSString *account = NFBDriveAuth.shared.account;
        if (!account.length) return;
        UIViewController *photoSource = photos(), *videoSource = videos();
        Class native = objc_getClass("T1URTViewController");
        if (!native || ((![photoSource isKindOfClass:native] || photoSource.parentViewController) &&
                        (![videoSource isKindOfClass:native] || videoSource.parentViewController)) ||
            (photoSource && photoSource == videoSource)) {
            Message(presenter, @"无法归档", @"未能创建两路独立的原生媒体列表。");
            return;
        }
        NFBArchiveQueue *queue = NFBArchiveQueue.shared;
        if ([queue.removing[@"account"] isEqualToString:account] && [queue.removing[@"author"] isEqualToString:authorID]) {
            Message(presenter, @"暂时无法归档", @"请等待该博主的 Drive 删除操作完成。");
            return;
        }
        NSMutableDictionary *batch = nil;
        for (NSMutableDictionary *item in queue.batches) {
            if ([item[@"account"] isEqualToString:account] && [item[@"author"] isEqualToString:authorID]) {
                batch = item;
                break;
            }
        }
        if (!batch) {
            batch = [@{@"account": account, @"author": authorID, @"posts": @[], @"unreadable": @[]} mutableCopy];
            [queue.batches insertObject:batch atIndex:0];
        }
        batch[@"handle"] = handle;
        batch[@"name"] = StringValue(author, @[@"displayFullName", @"fullName", @"name"]) ?: handle;
        batch[@"state"] = @"scanning";
        // Unknown rows without post IDs are specific to the previous scan.
        NSMutableArray *remaining = [NSMutableArray array];
        for (NSString *key in batch[@"unreadable"]) if (![key hasPrefix:@"row:"]) [remaining addObject:key];
        batch[@"unreadable"] = remaining;
        batch[@"message"] = @"扫描中";
        batch[@"sources"] = @[@"等待", @"等待"];
        if (![queue save]) { Message(presenter, @"无法归档", @"无法保存任务，请检查本机空间。"); return; }

        NFBArchiveScanner *scanner = [NFBArchiveScanner new];
        scanner.sources = [@[photoSource ?: (id)NSNull.null, videoSource ?: (id)NSNull.null] mutableCopy];
        scanner.sourceFactories = @[[photos copy], [videos copy]];
        scanner.batch = batch;
        DisplayScanner(presenter, scanner);
    };
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"归档全部媒体到 Google Drive"
        message:[NSString stringWithFormat:@"扫描 @%@ 的公开照片与视频，保存正文和媒体文件。", handle]
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"开始归档" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (NFBDriveAuth.shared.account.length) start();
            else [NFBDriveAuth.shared authorizeFrom:presenter completion:^(NSString *error) {
                if (error) Message(presenter, @"连接失败", error);
                else start();
            }];
        });
    }]];
    [presenter presentViewController:alert animated:YES completion:nil];
}

static void ConfirmRemoval(UIViewController *presenter, NSMutableDictionary *target, BOOL wholeAuthor, dispatch_block_t removed) {
    NFBArchiveQueue *queue = NFBArchiveQueue.shared;
    NSString *(^blocker)(void) = ^{
        return wholeAuthor ? [queue authorRemovalBlocker:target] : [queue removalBlocker:target];
    };
    NSString *blocked = blocker();
    if (blocked) { Message(presenter, @"暂时无法删除", blocked); return; }
    NSString *explanation = wholeAuthor
        ? @"「仅删除本机记录」移除该博主的收藏和任务，保留 Drive 文件。\n「本机和 Drive 一起删除」还会把该博主的 Drive 归档文件移到回收站。"
        : @"「仅删除本机记录」保留 Drive 文件。\n「本机和 Drive 一起删除」会把这条帖子的归档文件移到 Drive 回收站，成功后再移除本机记录。";
    if ([target[@"driveRemovalPending"] boolValue]) {
        explanation = [@"上次 Drive 删除未完成。可以重试剩余文件，或只删除本机记录。\n\n" stringByAppendingString:explanation];
    }
    NSString *title = wholeAuthor ? [NSString stringWithFormat:@"删除 %@ 的全部收藏？", target[@"name"] ?: @"该博主"] : @"删除这条收藏？";
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
        message:explanation preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"仅删除本机记录" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NSString *currentBlocker = blocker();
            if (currentBlocker) { Message(presenter, @"暂时无法删除", currentBlocker); return; }
            BOOL success = wholeAuthor ? [queue removeAuthor:target] : [queue removeRecord:target];
            if (success) {
                NFBShowArchiveToast(@"已删除本机收藏记录（Drive 文件已保留）", @"trash", UIColor.secondaryLabelColor, NO);
                removed();
            } else Message(presenter, @"未删除本机记录", @"无法写入本机收藏记录，请重试。");
        });
    }]];
    UIAlertAction *cloud = [UIAlertAction actionWithTitle:@"本机和 Drive 一起删除" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        dispatch_async(dispatch_get_main_queue(), ^{
            UIBarButtonItem *button = presenter.navigationItem.rightBarButtonItem;
            UIBarButtonItem *left = presenter.navigationItem.leftBarButtonItem;
            NSString *previousTitle = button.title;
            BOOL leftWasEnabled = left.enabled;
            BOOL viewWasInteractive = presenter.view.userInteractionEnabled;
            button.enabled = NO;
            left.enabled = NO;
            presenter.view.userInteractionEnabled = NO;
            button.title = @"处理中…";
            void (^finish)(NSString *) = ^(NSString *error) {
                button.enabled = YES;
                left.enabled = leftWasEnabled;
                presenter.view.userInteractionEnabled = viewWasInteractive;
                button.title = previousTitle;
                if (error) {
                    if ([presenter isKindOfClass:UITableViewController.class] && ![(UITableViewController *)presenter isEditing]) {
                        [[(UITableViewController *)presenter tableView] reloadData];
                    }
                    Message(presenter, @"Drive 删除未完成", [error stringByAppendingString:@" 本机记录仍保留，可重新打开删除菜单重试。"]);
                } else {
                    NFBShowArchiveToast(@"已移至 Drive 回收站并删除本机记录", @"trash.fill", UIColor.systemOrangeColor, NO);
                    removed();
                }
            };
            if (wholeAuthor) [queue trashAuthor:target completion:finish];
            else [queue trashArchive:target completion:finish];
        });
    }];
    cloud.enabled = [target[@"account"] isEqualToString:NFBDriveAuth.shared.account];
    if (!cloud.enabled) alert.message = [explanation stringByAppendingString:@"\n\n登录收藏时使用的 Google 账号后，才能处理 Drive 文件。"];
    [alert addAction:cloud];
    [presenter presentViewController:alert animated:YES completion:nil];
}

static void ConfirmArchiveRemoval(UIViewController *presenter, NSMutableDictionary *job, dispatch_block_t removed) {
    ConfirmRemoval(presenter, job, NO, removed);
}

static NSDictionary *ArchiveSelection(NSMutableDictionary *item, BOOL author) {
    return item ? @{@"item": item, @"authorScope": @(author)} : nil;
}

static NSString *SelectionAuthorKey(NSDictionary *item) {
    return [NSString stringWithFormat:@"%@/%@", item[@"account"], item[@"author"]];
}

static NSArray<NSDictionary *> *UniqueArchiveSelections(NSArray<NSDictionary *> *rows) {
    NSMutableSet *authors = [NSMutableSet set];
    for (NSDictionary *row in rows) if ([row[@"authorScope"] boolValue]) [authors addObject:SelectionAuthorKey(row[@"item"])];
    NSMutableSet *seen = [NSMutableSet set];
    NSMutableArray *result = [NSMutableArray array];
    for (NSDictionary *row in rows) {
        NSDictionary *item = row[@"item"];
        BOOL wholeAuthor = [row[@"authorScope"] boolValue];
        NSString *authorKey = SelectionAuthorKey(item);
        if (!wholeAuthor && [authors containsObject:authorKey]) continue;
        NSString *key = wholeAuthor ? authorKey : item[@"id"];
        if (key.length && ![seen containsObject:key]) {
            [seen addObject:key];
            [result addObject:row];
        }
    }
    return result;
}

static NSString *SelectionBlocker(NSArray<NSDictionary *> *rows) {
    NFBArchiveQueue *queue = NFBArchiveQueue.shared;
    for (NSDictionary *row in rows) {
        NSString *blocked = [row[@"authorScope"] boolValue] ? [queue authorRemovalBlocker:row[@"item"]] : [queue removalBlocker:row[@"item"]];
        if (blocked) return blocked;
    }
    return nil;
}

static void TrashSelectedArchives(NSArray<NSDictionary *> *rows, NSUInteger index, void (^completion)(NSString *)) {
    if (index == rows.count) { completion(nil); return; }
    NSDictionary *row = rows[index];
    NFBArchiveQueue *queue = NFBArchiveQueue.shared;
    void (^next)(NSString *) = ^(NSString *error) {
        if (error) {
            completion([NSString stringWithFormat:@"已处理 %lu/%lu 项。%@", (unsigned long)index, (unsigned long)rows.count, error]);
        } else {
            dispatch_async(dispatch_get_main_queue(), ^{ TrashSelectedArchives(rows, index + 1, completion); });
        }
    };
    if ([row[@"authorScope"] boolValue]) [queue trashAuthor:row[@"item"] completion:next];
    else [queue trashArchive:row[@"item"] completion:next];
}

@interface NFBArchiveSelectionController : UITableViewController
@property (nonatomic, strong) UIBarButtonItem *selectionPreviousLeft;
@property (nonatomic, strong) UIBarButtonItem *selectionPreviousRight;
@property (nonatomic) BOOL selectionBusy;
- (NSDictionary *)archiveSelectionAtIndexPath:(NSIndexPath *)path;
- (void)archiveSelectionBegan;
- (void)archiveSelectionEnded;
- (void)updateArchiveSelection;
@end

@implementation NFBArchiveSelectionController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.allowsMultipleSelectionDuringEditing = YES;
    UILongPressGestureRecognizer *press = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(selectArchiveFromPress:)];
    [self.tableView addGestureRecognizer:press];
}

- (NSDictionary *)archiveSelectionAtIndexPath:(NSIndexPath *)path { return nil; }
- (void)archiveSelectionBegan {}
- (void)archiveSelectionEnded { [self.tableView reloadData]; }

- (void)selectArchiveFromPress:(UILongPressGestureRecognizer *)press {
    if (press.state != UIGestureRecognizerStateBegan || self.isEditing || self.selectionBusy) return;
    NSIndexPath *path = [self.tableView indexPathForRowAtPoint:[press locationInView:self.tableView]];
    if (!path || ![self archiveSelectionAtIndexPath:path]) return;
    self.selectionPreviousLeft = self.navigationItem.leftBarButtonItem;
    self.selectionPreviousRight = self.navigationItem.rightBarButtonItem;
    [self archiveSelectionBegan];
    [self setEditing:YES animated:YES];
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemCancel
        target:self action:@selector(endArchiveSelection)];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"删除"
        style:UIBarButtonItemStylePlain target:self action:@selector(removeArchiveSelection)];
    self.navigationItem.rightBarButtonItem.tintColor = UIColor.systemRedColor;
    [self.tableView selectRowAtIndexPath:path animated:NO scrollPosition:UITableViewScrollPositionNone];
    [self updateArchiveSelection];
}

- (NSArray<NSDictionary *> *)selectedArchives {
    NSMutableArray *selected = [NSMutableArray array];
    for (NSIndexPath *path in self.tableView.indexPathsForSelectedRows) {
        NSDictionary *row = [self archiveSelectionAtIndexPath:path];
        if (row) [selected addObject:row];
    }
    return UniqueArchiveSelections(selected);
}

- (void)updateArchiveSelection {
    NSUInteger count = [self selectedArchives].count;
    self.navigationItem.rightBarButtonItem.enabled = count > 0 && !self.selectionBusy;
    self.navigationItem.rightBarButtonItem.title = count ? [NSString stringWithFormat:@"删除 (%lu)", (unsigned long)count] : @"删除";
}

- (void)endArchiveSelection {
    [self setEditing:NO animated:YES];
    self.navigationItem.leftBarButtonItem = self.selectionPreviousLeft;
    self.navigationItem.rightBarButtonItem = self.selectionPreviousRight;
    self.selectionPreviousLeft = nil;
    self.selectionPreviousRight = nil;
    [self archiveSelectionEnded];
}

- (void)tableView:(UITableView *)table didDeselectRowAtIndexPath:(NSIndexPath *)path {
    if (self.isEditing) [self updateArchiveSelection];
}

- (void)removeArchiveSelection {
    if (self.selectionBusy) return;
    NSArray<NSDictionary *> *rows = [self selectedArchives];
    if (!rows.count) return;
    NSString *blocked = SelectionBlocker(rows);
    if (blocked) { Message(self, @"暂时无法删除", blocked); return; }
    if (rows.count == 1) {
        NSDictionary *row = rows.firstObject;
        ConfirmRemoval(self, row[@"item"], [row[@"authorScope"] boolValue], ^{ [self endArchiveSelection]; });
        return;
    }
    NSString *message = @"「仅删除本机记录」保留 Drive 文件。\n「本机和 Drive 一起删除」还会把所选帖子的归档文件，以及所选博主的 Drive 归档文件移到回收站。";
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"删除所选 %lu 项？", (unsigned long)rows.count]
        message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"仅删除本机记录" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NSString *error = SelectionBlocker(rows);
            if (error) { Message(self, @"暂时无法删除", error); return; }
            NFBArchiveQueue *queue = NFBArchiveQueue.shared;
            NSUInteger index = 0;
            for (NSDictionary *row in rows) {
                BOOL removed = [row[@"authorScope"] boolValue] ? [queue removeAuthor:row[@"item"]] : [queue removeRecord:row[@"item"]];
                if (!removed) break;
                index++;
            }
            [self endArchiveSelection];
            if (index < rows.count) Message(self, @"删除未完成", [NSString stringWithFormat:@"已删除 %lu/%lu 项，其他记录仍保留。",
                (unsigned long)index, (unsigned long)rows.count]);
            else if (index > 0) NFBShowArchiveToast(@"已删除本机收藏记录（Drive 文件已保留）", @"trash", UIColor.secondaryLabelColor, NO);
        });
    }]];
    UIAlertAction *cloud = [UIAlertAction actionWithTitle:@"本机和 Drive 一起删除" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NSString *error = SelectionBlocker(rows);
            if (error) { Message(self, @"暂时无法删除", error); return; }
            self.selectionBusy = YES;
            self.tableView.allowsSelection = NO;
            self.navigationItem.leftBarButtonItem.enabled = NO;
            self.navigationItem.rightBarButtonItem.enabled = NO;
            self.navigationItem.rightBarButtonItem.title = @"处理中…";
            TrashSelectedArchives(rows, 0, ^(NSString *failure) {
                self.selectionBusy = NO;
                self.tableView.allowsSelection = YES;
                self.navigationItem.leftBarButtonItem.enabled = YES;
                [self endArchiveSelection];
                if (failure) Message(self, @"Drive 删除未完成", [failure stringByAppendingString:@" 未完成的记录可以重新选择重试。"]);
                else NFBShowArchiveToast(@"已移至 Drive 回收站并删除本机记录", @"trash.fill", UIColor.systemOrangeColor, NO);
            });
        });
    }];
    for (NSDictionary *row in rows) {
        if (![row[@"item"][@"account"] isEqual:NFBDriveAuth.shared.account]) {
            cloud.enabled = NO;
            alert.message = [message stringByAppendingString:@"\n\n同时删除 Drive 的文件时，所选项目必须属于当前连接的 Google 账号。"];
            break;
        }
    }
    [alert addAction:cloud];
    [self presentViewController:alert animated:YES completion:nil];
}
@end

@interface NFBArchiveTasksController : NFBArchiveSelectionController
@property (nonatomic, strong) NSTimer *progressTimer;
@property (nonatomic, copy) NSArray *selectionBatches;
@property (nonatomic, copy) NSArray *selectionJobs;
@end

@implementation NFBArchiveTasksController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"云收藏任务";
    [self updateConnectButton];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(refresh:) name:Changed object:nil];
    [NFBArchiveQueue.shared run];
}

- (void)updateConnectButton {
    NSString *title = NFBDriveAuth.shared.account.length ? @"已连接" : @"连接 Google";
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:title style:UIBarButtonItemStylePlain target:self action:@selector(connect)];
}

- (void)updateEmptyState {
    NFBArchiveQueue *queue = NFBArchiveQueue.shared;
    if (queue.batches.count == 0 && queue.jobs.count == 0) {
        UILabel *empty = [UILabel new];
        empty.textAlignment = NSTextAlignmentCenter;
        empty.textColor = UIColor.secondaryLabelColor;
        empty.numberOfLines = 0;
        empty.text = @"暂无云收藏任务\n在帖子分享菜单点击「收藏到 Google Drive」即可开始";
        self.tableView.backgroundView = empty;
    } else {
        self.tableView.backgroundView = nil;
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self updateConnectButton];
    [self updateEmptyState];
    if (!self.isEditing && self.navigationController.viewControllers.firstObject == self &&
        self.navigationController.presentingViewController) {
        self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
            initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(close)];
    }
    __weak NFBArchiveTasksController *weakSelf = self;
    self.progressTimer = [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *timer) {
        NFBArchiveTasksController *controller = weakSelf;
        if (!controller) { [timer invalidate]; return; }
        if (!controller.isEditing && [NFBArchiveQueue.shared.network isKindOfClass:NSURLSessionDownloadTask.class]) {
            [controller.tableView reloadData];
        }
    }];
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    [self.progressTimer invalidate];
    self.progressTimer = nil;
}

- (void)dealloc { [NSNotificationCenter.defaultCenter removeObserver:self]; }
- (void)refresh:(NSNotification *)note {
    if (!self.isEditing) {
        [self updateConnectButton];
        [self updateEmptyState];
        [self.tableView reloadData];
    }
}
- (void)close { [self dismissViewControllerAnimated:YES completion:nil]; }
- (void)connect {
    [NFBDriveAuth.shared authorizeFrom:self completion:^(NSString *error) {
        [self updateConnectButton];
        if (error) Message(self, @"连接失败", error);
        else NFBShowArchiveToast(@"已连接 Google Drive", @"checkmark.icloud.fill", UIColor.systemGreenColor, NO);
    }];
}

- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    return [self rowsForArchiveSection:section].count;
}

- (NSArray *)rowsForArchiveSection:(NSInteger)section {
    NFBArchiveQueue *queue = NFBArchiveQueue.shared;
    return section == 0 ? (self.selectionBatches ?: queue.batches) : (self.selectionJobs ?: queue.jobs);
}

- (void)archiveSelectionBegan {
    self.selectionBatches = NFBArchiveQueue.shared.batches;
    self.selectionJobs = NFBArchiveQueue.shared.jobs;
}

- (void)archiveSelectionEnded {
    self.selectionBatches = nil;
    self.selectionJobs = nil;
    [super archiveSelectionEnded];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 2; }

- (NSString *)tableView:(UITableView *)table titleForHeaderInSection:(NSInteger)section {
    return section == 0 ? @"主页归档" : @"帖子文件";
}

- (NSArray<NSMutableDictionary *> *)jobsForBatch:(NSDictionary *)batch {
    NSSet *posts = [NSSet setWithArray:batch[@"posts"]];
    NSMutableArray *jobs = [NSMutableArray array];
    for (NSMutableDictionary *job in NFBArchiveQueue.shared.jobs) {
        if ([job[@"account"] isEqualToString:batch[@"account"]] && [posts containsObject:job[@"post"]]) {
            [jobs addObject:job];
        }
    }
    return jobs;
}

- (NSString *)batchDetails:(NSDictionary *)batch {
    NSUInteger complete = 0, failed = 0;
    NSArray *jobs = [self jobsForBatch:batch];
    for (NSDictionary *job in jobs) {
        if ([job[@"driveRemovalPending"] boolValue] || [job[@"state"] isEqualToString:@"failed"]) failed++;
        else if ([job[@"state"] isEqualToString:@"complete"]) complete++;
    }
    BOOL scanned = [batch[@"state"] isEqualToString:@"scanned"];
    NSString *status = scanned && complete == [batch[@"posts"] count] ? @"已确认全部上传" :
                       scanned ? @"扫描完成" : batch[@"message"] ?: @"扫描未完成";
    if ([batch[@"state"] isEqualToString:@"interrupted"]) status = @"扫描中断";
    return [NSString stringWithFormat:@"%@ · 已保存 %lu/%lu 条 · 失败 %lu 条", status,
        (unsigned long)complete, (unsigned long)[batch[@"posts"] count], (unsigned long)failed];
}

- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [table dequeueReusableCellWithIdentifier:@"task"] ?:
        [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"task"];
    cell.detailTextLabel.numberOfLines = 2;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    if (indexPath.section == 0) {
        NSDictionary *batch = [self rowsForArchiveSection:indexPath.section][indexPath.row];
        cell.textLabel.text = [NSString stringWithFormat:@"%@ (@%@)", batch[@"name"], batch[@"handle"]];
        cell.detailTextLabel.text = [self batchDetails:batch];
        return cell;
    }
    NSDictionary *job = [self rowsForArchiveSection:indexPath.section][indexPath.row];
    NSUInteger done = 0;
    for (NSDictionary *file in job[@"files"]) if ([file[@"done"] boolValue]) done++;
    cell.textLabel.text = job[@"prefix"];
    NSString *message = job[@"message"] ?: @"";
    if ([job[@"driveRemovalPending"] boolValue]) message = job == NFBArchiveQueue.shared.removing
        ? @"正在移到 Drive 回收站" : @"Drive 删除未完成";
    NSURLSessionTask *network = NFBArchiveQueue.shared.network;
    if (job == NFBArchiveQueue.shared.active && [network isKindOfClass:NSURLSessionDownloadTask.class]) {
        int64_t received = network.countOfBytesReceived;
        int64_t total = network.countOfBytesExpectedToReceive;
        if (received > 0 && total > 0) message = [message stringByAppendingFormat:@" · %.0f%%", MIN(100.0, 100.0 * received / total)];
    }
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%lu/%lu 个文件 · %@", (unsigned long)done,
                                  (unsigned long)[job[@"files"] count], message];
    return cell;
}

- (void)showBatch:(NSDictionary *)batch {
    NFBArchiveQueue *queue = NFBArchiveQueue.shared;
    NSArray *jobs = [self jobsForBatch:batch];
    NSString *title = [NSString stringWithFormat:@"@%@ 的主页归档", batch[@"handle"]];
    NSString *message = [self batchDetails:batch];
    NSArray *unreadable = batch[@"unreadable"];
    if (unreadable.count) {
        NSArray *sample = [unreadable subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)5, unreadable.count))];
        message = [message stringByAppendingFormat:@"\n\n未确认条目（%lu）：\n%@%@",
                   (unsigned long)unreadable.count, [sample componentsJoinedByString:@"\n"],
                   unreadable.count > sample.count ? @"\n…（其余未显示）" : @""];
    }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
        message:message preferredStyle:UIAlertControllerStyleAlert];
    BOOL pending = NO, retryable = NO;
    NSString *folder = nil;
    for (NSDictionary *job in jobs) {
        NSString *state = job[@"state"];
        pending |= [state isEqualToString:@"running"] || [state isEqualToString:@"waiting"];
        retryable |= ![job[@"driveRemovalPending"] boolValue] &&
                     ([state isEqualToString:@"paused"] || [state isEqualToString:@"failed"]);
        folder = folder ?: job[@"folder"];
    }
    if (pending) [alert addAction:[UIAlertAction actionWithTitle:@"暂停上传" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        // Pause waiting jobs first so pausing the current job doesn't start the next one.
        for (NSMutableDictionary *job in jobs) if (job != queue.active) [queue pause:job];
        if ([jobs containsObject:queue.active ?: NSNull.null]) [queue pause:queue.active];
        NFBShowArchiveToast(@"已暂停云收藏上传", @"pause.circle.fill", UIColor.systemOrangeColor, NO);
    }]];
    if (retryable) [alert addAction:[UIAlertAction actionWithTitle:@"继续或重试上传" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        for (NSMutableDictionary *job in jobs) {
            if ([job[@"driveRemovalPending"] boolValue]) continue;
            if (![job[@"state"] isEqualToString:@"paused"] && ![job[@"state"] isEqualToString:@"failed"]) continue;
            for (NSMutableDictionary *file in job[@"files"]) { [file removeObjectForKey:@"error"]; if (![file[@"done"] boolValue]) [file removeObjectsForKeys:@[@"selectedPlaylist", @"videoProgram", @"videoProgramHasAudio", @"probeFallback"]]; }
            [queue resume:job];
        }
        NFBShowArchiveToast(@"已继续云收藏上传", @"icloud.and.arrow.up", UIColor.systemBlueColor, NO);
    }]];
    if (folder.length) [alert addAction:[UIAlertAction actionWithTitle:@"打开 Drive 文件夹" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NFBShowArchiveToast(@"正在打开 Google Drive…", @"arrow.up.right.square", UIColor.systemBlueColor, NO);
        NSURL *url = [NSURL URLWithString:[@"https://drive.google.com/drive/folders/" stringByAppendingString:folder]];
        [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)table trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (self.isEditing || indexPath.section != 1) return nil;
    NSMutableDictionary *job = NFBArchiveQueue.shared.jobs[indexPath.row];
    UIContextualAction *remove = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
        title:@"删除…" handler:^(UIContextualAction *action, UIView *view, void (^completion)(BOOL)) {
            completion(YES);
            ConfirmArchiveRemoval(self, job, ^{ [self.tableView reloadData]; });
        }];
    UISwipeActionsConfiguration *config = [UISwipeActionsConfiguration configurationWithActions:@[remove]];
    config.performsFirstActionWithFullSwipe = NO;
    return config;
}

- (NSDictionary *)archiveSelectionAtIndexPath:(NSIndexPath *)indexPath {
    NSArray *rows = [self rowsForArchiveSection:indexPath.section];
    if (indexPath.row >= rows.count) return nil;
    return ArchiveSelection(rows[indexPath.row], indexPath.section == 0);
}

- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (self.isEditing) { [self updateArchiveSelection]; return; }
    [table deselectRowAtIndexPath:indexPath animated:YES];
    NFBArchiveQueue *queue = NFBArchiveQueue.shared;
    if (indexPath.section == 0) {
        [self showBatch:queue.batches[indexPath.row]];
        return;
    }
    NSMutableDictionary *job = queue.jobs[indexPath.row];
    NSMutableArray *details = [NSMutableArray arrayWithObject:job[@"message"] ?: @""];
    [job[@"files"] enumerateObjectsUsingBlock:^(NSDictionary *file, NSUInteger index, BOOL *stop) {
        if ([file[@"error"] length]) [details addObject:[NSString stringWithFormat:@"文件 %lu：%@", (unsigned long)(index + 1), file[@"error"]]];
    }];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:job[@"prefix"]
        message:[details componentsJoinedByString:@"\n"] preferredStyle:UIAlertControllerStyleAlert];
    NSString *state = job[@"state"];
    if ([state isEqualToString:@"running"] || [state isEqualToString:@"waiting"]) {
        [alert addAction:[UIAlertAction actionWithTitle:@"暂停" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            [queue pause:job];
            NFBShowArchiveToast(@"已暂停云收藏上传", @"pause.circle.fill", UIColor.systemOrangeColor, NO);
        }]];
    } else if (![state isEqualToString:@"complete"] && ![job[@"driveRemovalPending"] boolValue]) {
        [alert addAction:[UIAlertAction actionWithTitle:[state isEqualToString:@"failed"] ? @"重试失败项" : @"继续"
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                for (NSMutableDictionary *file in job[@"files"]) { [file removeObjectForKey:@"error"]; if (![file[@"done"] boolValue]) [file removeObjectsForKeys:@[@"selectedPlaylist", @"videoProgram", @"videoProgramHasAudio", @"probeFallback"]]; }
                [queue resume:job];
                NFBShowArchiveToast(@"已继续云收藏上传", @"icloud.and.arrow.up", UIColor.systemBlueColor, NO);
            }]];
    }
    if ([job[@"folder"] length]) {
        [alert addAction:[UIAlertAction actionWithTitle:@"打开 Drive 文件夹" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            NFBShowArchiveToast(@"正在打开 Google Drive…", @"arrow.up.right.square", UIColor.systemBlueColor, NO);
            NSURL *url = [NSURL URLWithString:[@"https://drive.google.com/drive/folders/" stringByAppendingString:job[@"folder"]]];
            [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
        }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
@end

static UIViewController *ArchiveTaskList(void) {
    return [[NFBArchiveTasksController alloc] initWithStyle:UITableViewStyleInsetGrouped];
}

static NSString *GalleryBody(NSDictionary *job) {
    NSString *body = job[@"body"];
    if (body) return body;
    NSDictionary *textFile = [job[@"files"] firstObject];
    NSString *legacyText = textFile[@"text"];
    if (!legacyText) return @"";
    NSRange separator = [legacyText rangeOfString:@"\n\n"];
    if (separator.location == NSNotFound) return legacyText;
    body = [legacyText substringFromIndex:NSMaxRange(separator)];
    return [body hasSuffix:@"\n"] ? [body substringToIndex:body.length - 1] : body;
}

static NSString *GalleryTimestamp(NSDictionary *job) {
    if ([job[@"timestamp"] length]) return job[@"timestamp"];
    NSArray *lines = [[[job[@"files"] firstObject][@"text"] description] componentsSeparatedByString:@"\n"];
    return lines.count > 1 ? lines[1] : @"";
}

static NSUInteger GalleryCover(NSDictionary *job) {
    NSArray *files = job[@"files"];
    for (NSUInteger index = HasTextFile(job) ? 1 : 0; index < files.count; index++) {
        if ([files[index][@"done"] boolValue]) return index;
    }
    return NSNotFound;
}

static NSString *GalleryMediaName(NSDictionary *file) {
    switch ([file[@"type"] integerValue]) {
        case 1: return @"照片";
        case 2: return @"GIF";
        case 3: return @"视频";
        default: return @"附件";
    }
}

static BOOL GalleryGoogleURL(NSURL *url) {
    NSString *host = url.host.lowercaseString;
    return [url.scheme isEqualToString:@"https"] &&
        ([host isEqualToString:@"www.googleapis.com"] || [host isEqualToString:@"drive.google.com"] ||
         [host hasSuffix:@".googleusercontent.com"]);
}

typedef void (^GalleryPreviewReply)(NSString *fileID, UIImage *image);

@interface NFBArchivePreviews : NSObject <NSURLSessionTaskDelegate>
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) NSCache<NSString *, NSArray *> *cache;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableArray *> *pending;
+ (instancetype)shared;
- (void)load:(NSDictionary *)job index:(NSUInteger)index completion:(GalleryPreviewReply)completion;
@end

@implementation NFBArchivePreviews
+ (instancetype)shared {
    static NFBArchivePreviews *previews;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        previews = [self new];
        NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
        config.HTTPShouldSetCookies = NO;
        config.URLCredentialStorage = nil;
        config.URLCache = nil;
        config.timeoutIntervalForRequest = 20;
        previews.session = [NSURLSession sessionWithConfiguration:config delegate:previews delegateQueue:nil];
        previews.cache = [NSCache new];
        previews.cache.countLimit = 96;
        previews.pending = [NSMutableDictionary dictionary];
    });
    return previews;
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
    willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request
    completionHandler:(void (^)(NSURLRequest *))completionHandler {
    if (!GalleryGoogleURL(request.URL)) { completionHandler(nil); return; }
    NSMutableURLRequest *redirect = [request mutableCopy];
    if (![response.URL.host isEqualToString:request.URL.host]) {
        [redirect setValue:nil forHTTPHeaderField:@"Authorization"];
    }
    completionHandler(redirect);
}

- (void)fetch:(NSURL *)url token:(NSString *)token completion:(void (^)(NSData *, NSInteger))completion {
    if (!GalleryGoogleURL(url)) { completion(nil, 0); return; }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    [request setValue:[@"Bearer " stringByAppendingString:token] forHTTPHeaderField:@"Authorization"];
    [[self.session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger code = [response isKindOfClass:NSHTTPURLResponse.class] ? [(NSHTTPURLResponse *)response statusCode] : 0;
        dispatch_async(dispatch_get_main_queue(), ^{ completion(code == 200 ? data : nil, code); });
    }] resume];
}

- (void)resolve:(NSDictionary *)job index:(NSUInteger)index retryAuth:(BOOL)retryAuth completion:(GalleryPreviewReply)completion {
    NSString *account = job[@"account"];
    if (![account isEqualToString:NFBDriveAuth.shared.account]) { completion(nil, nil); return; }
    NSDictionary *file = job[@"files"][index];
    NSString *fileID = file[@"driveID"];
    NSDictionary *query = fileID.length ? @{@"fields": @"id,thumbnailLink,trashed"} : @{
        @"q": DriveFileQuery(DriveFileKey(job, index), job[@"folder"]),
        @"fields": @"files(id,thumbnailLink)", @"pageSize": @"1"};
    NSString *path = fileID.length ? [@"/drive/v3/files/" stringByAppendingString:fileID] : @"/drive/v3/files";
    [NFBDriveAuth.shared token:^(NSString *token, NSString *error) {
        if (!token.length || ![account isEqualToString:NFBDriveAuth.shared.account]) { completion(nil, nil); return; }
        [self fetch:API(path, query) token:token completion:^(NSData *data, NSInteger code) {
            if (![account isEqualToString:NFBDriveAuth.shared.account]) { completion(nil, nil); return; }
            if (code == 401 && retryAuth) {
                [NFBDriveAuth.shared invalidateAccessToken];
                [self resolve:job index:index retryAuth:NO completion:completion];
                return;
            }
            id object = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            NSDictionary *json = [object isKindOfClass:NSDictionary.class] ? object : nil;
            NSArray *files = [json[@"files"] isKindOfClass:NSArray.class] ? json[@"files"] : nil;
            NSDictionary *metadata = fileID.length ? json : files.firstObject;
            NSString *identifier = [metadata[@"id"] isKindOfClass:NSString.class] ? metadata[@"id"] : nil;
            if (!identifier.length || [metadata[@"trashed"] boolValue]) { completion(nil, nil); return; }
            NSString *link = [metadata[@"thumbnailLink"] isKindOfClass:NSString.class] ? metadata[@"thumbnailLink"] : nil;
            if (!link.length) { completion(identifier, nil); return; }
            [self fetch:[NSURL URLWithString:link] token:token completion:^(NSData *image, NSInteger status) {
                if (![account isEqualToString:NFBDriveAuth.shared.account]) { completion(nil, nil); return; }
                completion(identifier, image.length ? [UIImage imageWithData:image] : nil);
            }];
        }];
    }];
}

- (void)load:(NSDictionary *)job index:(NSUInteger)index completion:(GalleryPreviewReply)completion {
    NSArray *files = job[@"files"];
    if (index >= files.count || ![files[index][@"done"] boolValue] || ![job[@"folder"] length] ||
        ![job[@"account"] isEqualToString:NFBDriveAuth.shared.account]) { completion(nil, nil); return; }
    NSString *key = [NSString stringWithFormat:@"%@/%@/%lu", job[@"account"], job[@"id"], (unsigned long)index];
    NSArray *cached = [self.cache objectForKey:key];
    if (cached && [cached[2] timeIntervalSinceNow] > 0) {
        completion(cached[0] == NSNull.null ? nil : cached[0], cached[1] == NSNull.null ? nil : cached[1]);
        return;
    }
    if (self.pending[key]) { [self.pending[key] addObject:[completion copy]]; return; }
    self.pending[key] = [NSMutableArray arrayWithObject:[completion copy]];
    [self resolve:job index:index retryAuth:YES completion:^(NSString *fileID, UIImage *image) {
        NSArray *callbacks = self.pending[key];
        [self.pending removeObjectForKey:key];
        [self.cache setObject:@[fileID ?: (id)NSNull.null, image ?: (id)NSNull.null,
            [NSDate dateWithTimeIntervalSinceNow:image ? 600 : 12]] forKey:key];
        for (GalleryPreviewReply callback in callbacks) callback(fileID, image);
    }];
}
@end

@interface NFBArchiveGalleryCell : UITableViewCell
@property (nonatomic, strong) NSUUID *configurationID;
@end

@implementation NFBArchiveGalleryCell
- (void)prepareForReuse {
    [super prepareForReuse];
    self.configurationID = nil;
}
@end

@interface NFBArchiveGalleryController : NFBArchiveSelectionController
@property (nonatomic, copy) NSString *authorID;
@property (nonatomic, copy) NSString *authorAccount;
@property (nonatomic, strong) NSMutableDictionary *post;
@property (nonatomic, copy) NSArray<NSDictionary *> *authors;
@property (nonatomic, copy) NSArray<NSMutableDictionary *> *posts;
@end

@implementation NFBArchiveGalleryController
- (void)viewDidLoad {
    [super viewDidLoad];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(archiveDidChange:) name:Changed object:nil];
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 84;
    if (self.post) {
        UIBarButtonItem *remove = [[UIBarButtonItem alloc] initWithTitle:@"删除收藏"
            style:UIBarButtonItemStylePlain target:self action:@selector(removePost)];
        remove.tintColor = UIColor.systemRedColor;
        self.navigationItem.rightBarButtonItem = remove;
    } else if (self.authorID) {
        UIBarButtonItem *remove = [[UIBarButtonItem alloc] initWithTitle:@"删除全部"
            style:UIBarButtonItemStylePlain target:self action:@selector(removeAuthor)];
        remove.tintColor = UIColor.systemRedColor;
        self.navigationItem.rightBarButtonItem = remove;
    } else {
        self.title = @"云收藏";
        self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"任务"
            style:UIBarButtonItemStylePlain target:self action:@selector(showTasks)];
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if (!self.isEditing) [self refreshContent];
}

- (void)dealloc { [NSNotificationCenter.defaultCenter removeObserver:self]; }

- (void)archiveDidChange:(NSNotification *)note {
    if (self.isEditing || !self.viewIfLoaded.window) return;
    if (self.post && ![NFBArchiveQueue.shared.jobs containsObject:self.post]) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.isEditing && self.viewIfLoaded.window) [self refreshContent];
    });
}

- (void)refreshContent {
    NSString *account = NFBDriveAuth.shared.account;
    NSMutableArray *posts = [NSMutableArray array];
    NSMutableDictionary *groups = [NSMutableDictionary dictionary];
    NSMutableArray *authors = [NSMutableArray array];
    NSArray *sorted = [NFBArchiveQueue.shared.jobs sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSString *pa = [a[@"post"] isKindOfClass:NSString.class] ? a[@"post"] : @"";
        NSString *pb = [b[@"post"] isKindOfClass:NSString.class] ? b[@"post"] : @"";
        return [pb compare:pa options:NSNumericSearch];
    }];
    for (NSDictionary *job in sorted) {
        if (![job isKindOfClass:NSDictionary.class]) continue;
        if (![job[@"account"] isEqualToString:account] || ![job[@"state"] isEqualToString:@"complete"]) continue;
        NSString *author = [job[@"author"] isKindOfClass:NSString.class] ? job[@"author"] : @"";
        if (!author.length) continue;
        if (self.authorID) {
            if ([author isEqualToString:self.authorID]) [posts addObject:job];
        } else if (!self.post) {
            NSMutableArray *group = groups[author];
            if (!group) {
                group = [NSMutableArray array];
                groups[author] = group;
                NSString *folderName = [job[@"folderName"] isKindOfClass:NSString.class] && [job[@"folderName"] length]
                    ? job[@"folderName"] : author;
                [authors addObject:@{@"id": author, @"name": folderName, @"posts": group}];
            }
            [group addObject:job];
        }
    }
    self.authors = authors;
    self.posts = posts;
    UILabel *empty = [UILabel new];
    empty.textAlignment = NSTextAlignmentCenter;
    empty.textColor = UIColor.secondaryLabelColor;
    empty.numberOfLines = 0;
    empty.text = account.length ? @"已完成的收藏会显示在这里。\n可以在「任务」查看上传进度。" : @"请在「任务」中连接 Google Drive。";
    self.tableView.backgroundView = !self.post && !(self.authorID ? posts.count : authors.count) ? empty : nil;
    [self.tableView reloadData];
}

- (void)showTasks {
    [self.navigationController pushViewController:ArchiveTaskList() animated:YES];
}

- (void)removePost {
    ConfirmArchiveRemoval(self, self.post, ^{
        if (self.navigationController.topViewController == self) [self.navigationController popViewControllerAnimated:YES];
    });
}

- (void)removeAuthor {
    if (!self.authorAccount.length || !self.authorID.length) return;
    NSMutableDictionary *author = [@{@"account": self.authorAccount, @"author": self.authorID, @"name": self.title ?: @"该博主"} mutableCopy];
    ConfirmRemoval(self, author, YES, ^{
        if (self.navigationController.topViewController == self) [self.navigationController popViewControllerAnimated:YES];
    });
}

- (NSDictionary *)archiveSelectionAtIndexPath:(NSIndexPath *)indexPath {
    if (self.post) return ArchiveSelection(self.post, NO);
    if (self.authorID) {
        if (indexPath.row >= self.posts.count) return nil;
        return ArchiveSelection(self.posts[indexPath.row], NO);
    }
    if (indexPath.row >= self.authors.count || !NFBDriveAuth.shared.account.length) return nil;
    NSDictionary *row = self.authors[indexPath.row];
    NSMutableDictionary *author = [@{@"account": NFBDriveAuth.shared.account, @"author": row[@"id"], @"name": row[@"name"]} mutableCopy];
    return ArchiveSelection(author, YES);
}

- (void)archiveSelectionEnded {
    if (self.post && ![NFBArchiveQueue.shared.jobs containsObject:self.post]) {
        if (self.navigationController.topViewController == self) [self.navigationController popViewControllerAnimated:YES];
        return;
    }
    [self refreshContent];
}

- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    if (self.post) {
        NSUInteger count = [self.post[@"files"] count];
        return section == 0 ? 1 : (HasTextFile(self.post) && count ? count - 1 : count);
    }
    return self.authorID ? self.posts.count : self.authors.count;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)table {
    return self.post ? 2 : 1;
}

- (NSString *)tableView:(UITableView *)table titleForHeaderInSection:(NSInteger)section {
    return self.post && section == 1 && [self tableView:table numberOfRowsInSection:section] ? @"附件" : nil;
}

- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    NFBArchiveGalleryCell *cell = [table dequeueReusableCellWithIdentifier:@"gallery"] ?:
        [[NFBArchiveGalleryCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"gallery"];
    NSUUID *configurationID = [NSUUID UUID];
    cell.configurationID = configurationID;
    UIListContentConfiguration *content = [UIListContentConfiguration subtitleCellConfiguration];
    content.secondaryTextProperties.color = UIColor.secondaryLabelColor;
    content.imageProperties.maximumSize = CGSizeMake(80, 80);
    content.imageProperties.reservedLayoutSize = CGSizeMake(80, 80);
    content.imageProperties.cornerRadius = 9;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    NSDictionary *job = self.post;
    NSUInteger index = NSNotFound;
    if (job && indexPath.section == 0) {
        NSString *body = GalleryBody(job);
        content.text = body.length ? body : @"媒体帖";
        content.textProperties.numberOfLines = 0;
        NSString *folder = [job[@"folderName"] isKindOfClass:NSString.class] ? job[@"folderName"] : @"";
        NSString *ts = GalleryTimestamp(job) ?: @"";
        content.secondaryText = folder.length && ts.length
            ? [NSString stringWithFormat:@"%@\n%@", folder, ts]
            : (folder.length ? folder : ts);
        if ([job[@"driveRemovalPending"] boolValue]) {
            content.secondaryText = [content.secondaryText stringByAppendingString:@"\nDrive 删除未完成，可再次选择「删除收藏」"];
        }
        content.secondaryTextProperties.numberOfLines = 0;
        content.imageProperties.reservedLayoutSize = CGSizeZero;
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else if (job) {
        index = indexPath.row + (HasTextFile(job) ? 1 : 0);
        NSDictionary *file = job[@"files"][index];
        content.text = [NSString stringWithFormat:@"%@ %02lu", GalleryMediaName(file), (unsigned long)DriveFileIndex(job, index)];
        content.secondaryText = @"在 Google Drive 打开";
    } else if (self.authorID) {
        job = self.posts[indexPath.row];
        NSString *body = GalleryBody(job);
        content.text = body.length ? body : @"媒体帖";
        content.textProperties.numberOfLines = 2;
        index = GalleryCover(job);
        NSString *timestamp = GalleryTimestamp(job);
        content.secondaryText = timestamp.length ? timestamp : [job[@"prefix"] componentsSeparatedByString:@" "].firstObject;
    } else {
        NSDictionary *group = self.authors[indexPath.row];
        NSArray *posts = group[@"posts"];
        content.text = group[@"name"];
        content.secondaryText = [NSString stringWithFormat:@"%lu 条收藏", (unsigned long)posts.count];
        for (NSDictionary *candidate in posts) {
            index = GalleryCover(candidate);
            if (index != NSNotFound) { job = candidate; break; }
        }
    }
    if (cell.selectionStyle != UITableViewCellSelectionStyleNone) {
        NSNumber *type = index == NSNotFound ? nil : job[@"files"][index][@"type"];
        NSString *icon = index == NSNotFound ? (self.authorID ? @"doc.text" : @"person.crop.square") :
            (type.integerValue > 1 ? @"play.rectangle" : @"photo");
        content.image = [UIImage systemImageNamed:icon];
    }
    cell.contentConfiguration = content;
    if (index != NSNotFound) {
        __weak NFBArchiveGalleryCell *weakCell = cell;
        [NFBArchivePreviews.shared load:job index:index completion:^(NSString *fileID, UIImage *image) {
            NFBArchiveGalleryCell *current = weakCell;
            if (!image || current.configurationID != configurationID) return;
            UIListContentConfiguration *updated = [content copy];
            updated.image = image;
            current.contentConfiguration = updated;
        }];
    }
    return cell;
}

- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (self.isEditing) { [self updateArchiveSelection]; return; }
    [table deselectRowAtIndexPath:indexPath animated:YES];
    if (self.post) {
        if (indexPath.section != 1) return;
        NSUInteger index = indexPath.row + (HasTextFile(self.post) ? 1 : 0);
        // A finished upload already knows its Drive file; open it without a metadata round trip.
        NSString *directID = index < [self.post[@"files"] count] ? self.post[@"files"][index][@"driveID"] : nil;
        if (ValidDriveID(directID)) {
            NFBShowArchiveToast(@"正在 Google Drive 中打开…", @"arrow.up.right.square", UIColor.systemBlueColor, NO);
            NSURL *direct = [NSURL URLWithString:[NSString stringWithFormat:@"https://drive.google.com/file/d/%@/view", directID]];
            [UIApplication.sharedApplication openURL:direct options:@{} completionHandler:nil];
            return;
        }
        __weak typeof(self) weakSelf = self;
        [NFBArchivePreviews.shared load:self.post index:index completion:^(NSString *fileID, UIImage *image) {
            NFBArchiveGalleryController *controller = weakSelf;
            if (controller.navigationController.topViewController != controller || !controller.viewIfLoaded.window) return;
            if (!ValidDriveID(fileID)) {
                Message(controller, @"无法打开附件", @"请检查网络、Google 账号或 Drive 中的文件。");
                return;
            }
            NFBShowArchiveToast(@"正在 Google Drive 中打开…", @"arrow.up.right.square", UIColor.systemBlueColor, NO);
            NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"https://drive.google.com/file/d/%@/view", fileID]];
            [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
        }];
        return;
    }
    NFBArchiveGalleryController *next = [[NFBArchiveGalleryController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    if (self.authorID) {
        next.post = self.posts[indexPath.row];
        next.title = @"帖子详情";
    } else {
        NSDictionary *group = self.authors[indexPath.row];
        next.authorID = group[@"id"];
        next.authorAccount = NFBDriveAuth.shared.account;
        next.title = group[@"name"];
    }
    [self.navigationController pushViewController:next animated:YES];
}
@end

UIViewController *NFBArchiveGallery(void) {
    return [[NFBArchiveGalleryController alloc] initWithStyle:UITableViewStyleInsetGrouped];
}

NFBArchivePostState NFBArchiveStateForStatusID(unsigned long long statusID) {
    if (!statusID) return NFBArchivePostStateNone;
    NSNumber *value = NFBArchiveQueue.shared.postStateIndex[[NSString stringWithFormat:@"%llu", statusID]];
    return value ? (NFBArchivePostState)value.integerValue : NFBArchivePostStateNone;
}

NFBArchivePostState NFBArchiveStateForStatus(id status) {
    if (!status) return NFBArchivePostStateNone;
    id inner = UnderlyingStatus(status);
    NSNumber *postID = IntegerValue(status, @"statusID");
    if (postID.unsignedLongLongValue == 0) postID = IntegerValue(inner, @"statusID");
    return NFBArchiveStateForStatusID(postID.unsignedLongLongValue);
}

NSUInteger NFBArchiveAuthorArchivedCount(NSString *authorID) {
    if (!authorID.length) return 0;
    return [NFBArchiveQueue.shared.authorCountIndex[authorID] unsignedIntegerValue];
}

@interface NFBArchiveToastResponder : NSObject
+ (instancetype)shared;
- (void)openTasks:(UITapGestureRecognizer *)tap;
@end

@implementation NFBArchiveToastResponder
+ (instancetype)shared {
    static NFBArchiveToastResponder *responder;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ responder = [self new]; });
    return responder;
}
- (void)openTasks:(UITapGestureRecognizer *)tap {
    [tap.view removeFromSuperview];
    UIViewController *host = topMostController();
    if (host.viewIfLoaded.window && !host.presentedViewController) {
        [host presentViewController:[[UINavigationController alloc] initWithRootViewController:ArchiveTaskList()]
                           animated:YES completion:nil];
    }
}
@end

static UIWindow *NFBActiveArchiveWindow(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        if (scene.activationState != UISceneActivationStateForegroundActive) continue;
        UIWindowScene *ws = (UIWindowScene *)scene;
        for (UIWindow *window in ws.windows) {
            if (window.isKeyWindow) return window;
        }
        if (ws.windows.firstObject) return ws.windows.firstObject;
    }
    return nil;
}

static UIColor *NFBArchiveAccentColor(void) {
    Class settingsCls = objc_getClass("TAEColorSettings");
    if ([settingsCls respondsToSelector:@selector(sharedSettings)]) {
        id settings = ((id (*)(id, SEL))objc_msgSend)(settingsCls, @selector(sharedSettings));
        if ([settings respondsToSelector:@selector(currentColorPalette)]) {
            id info = ((id (*)(id, SEL))objc_msgSend)(settings, @selector(currentColorPalette));
            if ([info respondsToSelector:@selector(colorPalette)]) {
                id palette = ((id (*)(id, SEL))objc_msgSend)(info, @selector(colorPalette));
                if ([palette respondsToSelector:@selector(primaryColor)]) {
                    id color = ((id (*)(id, SEL))objc_msgSend)(palette, @selector(primaryColor));
                    if ([color isKindOfClass:UIColor.class]) return (UIColor *)color;
                }
            }
        }
    }
    return UIColor.systemBlueColor;
}

void NFBShowArchiveToast(NSString *text, NSString *symbolName, UIColor *tintColor, BOOL openTasksOnTap) {
    if (!text.length) return;
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NFBShowArchiveToast(text, symbolName, tintColor, openTasksOnTap);
        });
        return;
    }
    UIWindow *window = NFBActiveArchiveWindow();
    if (!window) return;

    static __weak UIView *currentToast = nil;
    UIView *previous = currentToast;
    if (previous) [previous removeFromSuperview];

    UIColor *bannerColor = NFBArchiveAccentColor();
    if (tintColor == UIColor.systemRedColor) {
        bannerColor = UIColor.systemRedColor;
    } else if (tintColor == UIColor.systemOrangeColor) {
        bannerColor = UIColor.systemOrangeColor;
    }

    UIView *toast = [[UIView alloc] init];
    toast.backgroundColor = bannerColor;
    toast.layer.cornerRadius = 20.0;
    toast.layer.shadowColor = UIColor.blackColor.CGColor;
    toast.layer.shadowOpacity = 0.18;
    toast.layer.shadowRadius = 10.0;
    toast.layer.shadowOffset = CGSizeMake(0, 4);
    toast.translatesAutoresizingMaskIntoConstraints = NO;
    toast.alpha = 0.0;

    UIImageView *icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:symbolName ?: @"icloud"]];
    icon.tintColor = UIColor.whiteColor;
    icon.contentMode = UIViewContentModeScaleAspectFit;
    icon.translatesAutoresizingMaskIntoConstraints = NO;

    UILabel *label = [[UILabel alloc] init];
    label.text = text;
    label.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightSemibold];
    label.textColor = UIColor.whiteColor;
    label.numberOfLines = 2;
    label.translatesAutoresizingMaskIntoConstraints = NO;

    [toast addSubview:icon];
    [toast addSubview:label];

    UILabel *hint = nil;
    if (openTasksOnTap) {
        hint = [[UILabel alloc] init];
        hint.text = @"查看 ›";
        hint.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
        hint.textColor = [UIColor.whiteColor colorWithAlphaComponent:0.88];
        hint.translatesAutoresizingMaskIntoConstraints = NO;
        [hint setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
        [toast addSubview:hint];
    }

    [window addSubview:toast];

    CGFloat topOffset = window.safeAreaInsets.top + 8.0;
    NSMutableArray *constraints = [@[
        [toast.topAnchor constraintEqualToAnchor:window.topAnchor constant:topOffset],
        [toast.centerXAnchor constraintEqualToAnchor:window.centerXAnchor],
        [toast.widthAnchor constraintLessThanOrEqualToAnchor:window.widthAnchor constant:-32.0],
        [icon.leadingAnchor constraintEqualToAnchor:toast.leadingAnchor constant:14.0],
        [icon.centerYAnchor constraintEqualToAnchor:toast.centerYAnchor],
        [icon.widthAnchor constraintEqualToConstant:17.0],
        [icon.heightAnchor constraintEqualToConstant:17.0],
        [label.leadingAnchor constraintEqualToAnchor:icon.trailingAnchor constant:8.0],
        [label.topAnchor constraintEqualToAnchor:toast.topAnchor constant:9.5],
        [label.bottomAnchor constraintEqualToAnchor:toast.bottomAnchor constant:-9.5],
    ] mutableCopy];

    if (hint) {
        [constraints addObjectsFromArray:@[
            [hint.leadingAnchor constraintEqualToAnchor:label.trailingAnchor constant:10.0],
            [hint.trailingAnchor constraintEqualToAnchor:toast.trailingAnchor constant:-14.0],
            [hint.centerYAnchor constraintEqualToAnchor:toast.centerYAnchor],
        ]];
    } else {
        [constraints addObject:[label.trailingAnchor constraintEqualToAnchor:toast.trailingAnchor constant:-14.0]];
    }
    [NSLayoutConstraint activateConstraints:constraints];

    if (openTasksOnTap) {
        toast.userInteractionEnabled = YES;
        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
            initWithTarget:NFBArchiveToastResponder.shared action:@selector(openTasks:)];
        [toast addGestureRecognizer:tap];
    } else {
        toast.userInteractionEnabled = NO;
    }

    currentToast = toast;
    UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [haptic impactOccurred];

    toast.transform = CGAffineTransformMakeTranslation(0, -12.0);
    [UIView animateWithDuration:0.22 animations:^{
        toast.alpha = 1.0;
        toast.transform = CGAffineTransformIdentity;
    }];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (toast.superview) {
            [UIView animateWithDuration:0.22 animations:^{
                toast.alpha = 0.0;
                toast.transform = CGAffineTransformMakeTranslation(0, -10.0);
            } completion:^(BOOL finished) {
                [toast removeFromSuperview];
            }];
        }
    });
}

void NFBArchivePost(UIViewController *presenter, id status) {
    NSDictionary *snapshot = Snapshot(status);
    if (!snapshot) {
        Message(presenter, @"无法保存此帖子", @"请打开原始公开帖再试。当前帖子无法确认作者、可见性或正文。");
        return;
    }
    void (^enqueue)(void) = ^{
        NSString *account = NFBDriveAuth.shared.account;
        if (!account.length) return;
        NFBArchiveQueue *queue = NFBArchiveQueue.shared;
        if ([queue.removing[@"account"] isEqual:account] && [queue.removing[@"author"] isEqual:snapshot[@"author"]]) {
            Message(presenter, @"暂时无法收藏", @"请等待该博主的 Drive 删除操作完成。");
            return;
        }
        NSMutableDictionary *existing = nil;
        for (NSMutableDictionary *job in queue.jobs) {
            if ([job[@"account"] isEqualToString:account] && [job[@"post"] isEqualToString:snapshot[@"post"]]) {
                existing = job; break;
            }
        }
        if (!existing) {
            ArchiveJob(queue, snapshot, account);
            if (![queue save]) {
                [queue.jobs removeObjectAtIndex:0];
                Message(presenter, @"无法创建收藏任务", @"请检查本机可用空间。");
                return;
            }
            [queue run];
            NFBShowArchiveToast(@"已加入云收藏，正在后台上传", @"icloud.and.arrow.up", UIColor.systemBlueColor, YES);
            return;
        }
        if ([existing[@"driveRemovalPending"] boolValue]) {
            Message(presenter, @"这条收藏有未完成的删除操作", @"请在云收藏或任务列表处理后再收藏。");
            return;
        }
        NSString *state = existing[@"state"];
        if ([state isEqualToString:@"complete"]) {
            NSString *folder = existing[@"folder"];
            NSUInteger mediaCount = [existing[@"files"] count] - (HasTextFile(existing) && [existing[@"files"] count] ? 1 : 0);
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"该帖子已云收藏"
                message:[NSString stringWithFormat:@"已保存 %lu 个附件到 Google Drive。", (unsigned long)mediaCount]
                preferredStyle:UIAlertControllerStyleAlert];
            if ([folder length]) {
                [alert addAction:[UIAlertAction actionWithTitle:@"打开 Drive 文件夹" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                    NFBShowArchiveToast(@"正在打开 Google Drive…", @"arrow.up.right.square", UIColor.systemBlueColor, NO);
                    NSURL *url = [NSURL URLWithString:[@"https://drive.google.com/drive/folders/" stringByAppendingString:folder]];
                    [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
                }]];
            }
            [alert addAction:[UIAlertAction actionWithTitle:@"查看任务列表" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                UIViewController *host = presenter.viewIfLoaded.window ? presenter : topMostController();
                if (host.viewIfLoaded.window && !host.presentedViewController) {
                    [host presentViewController:[[UINavigationController alloc] initWithRootViewController:ArchiveTaskList()] animated:YES completion:nil];
                }
            }]];
            [alert addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
            UIViewController *host = presenter.viewIfLoaded.window ? presenter : topMostController();
            if (host.viewIfLoaded.window && !host.presentedViewController) {
                [host presentViewController:alert animated:YES completion:nil];
            }
            return;
        }
        if ([state isEqualToString:@"waiting"] || [state isEqualToString:@"running"]) {
            NFBShowArchiveToast(@"该帖子已在云收藏队列中", @"icloud.and.arrow.up", UIColor.systemBlueColor, YES);
            return;
        }
        if (existing != queue.active) {
            BOOL refreshed = RefreshMissingMedia(queue, existing, snapshot[@"files"]);
            if (refreshed && ![queue save]) {
                Message(presenter, @"无法更新收藏任务", @"请检查本机可用空间。");
                return;
            }
            if ([state isEqualToString:@"failed"]) {
                for (NSMutableDictionary *file in existing[@"files"]) {
                    [file removeObjectForKey:@"error"];
                    if (![file[@"done"] boolValue]) [file removeObjectsForKeys:@[@"selectedPlaylist", @"videoProgram", @"videoProgramHasAudio", @"probeFallback"]];
                }
                [queue resume:existing];
                NFBShowArchiveToast(@"已重新加入云收藏队列", @"arrow.clockwise.circle.fill", UIColor.systemBlueColor, YES);
                return;
            }
            if ([state isEqualToString:@"paused"]) {
                [queue resume:existing];
                NFBShowArchiveToast(@"已继续云收藏上传", @"play.circle.fill", UIColor.systemBlueColor, YES);
                return;
            }
        }
        [queue run];
    };
    if (NFBDriveAuth.shared.account.length) enqueue();
    else [NFBDriveAuth.shared authorizeFrom:presenter completion:^(NSString *error) {
        if (error) Message(presenter, @"连接失败", error);
        else enqueue();
    }];
}
