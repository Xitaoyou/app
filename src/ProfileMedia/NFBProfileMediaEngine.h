//
// NFBProfileMediaEngine.h
// Pure C11 deterministic 2-way streaming merge engine for X Profile Media.
//
// Strict Zero-Miss Guarantee:
//   - Append-only monotonic retention per stream (immune to URT sliding-window pruning).
//   - Monotonically non-increasing stream frontier (only reset on explicit pull-to-refresh).
//   - Strict completion: a stream is finished ONLY when it has received at least one
//     post-load snapshot AND has no bottom cursor, no error cursor, no loading item,
//     and is not loading (plus a 1.5s grace period if it previously held a bottom cursor).
//   - NEVER auto-exhausts a stream that still holds a bottom cursor or has never loaded.
//   - When both streams finish, safeHorizon == 0 and output == exact Photos U Videos.
//

#ifndef NFB_PROFILE_MEDIA_ENGINE_H
#define NFB_PROFILE_MEDIA_ENGINE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

enum {
    NFBMediaStreamPhotos = 0,
    NFBMediaStreamVideos = 1,
    NFBMediaStreamCount = 2,
};

typedef enum {
    NFBMediaFooterNone = 0,
    NFBMediaFooterLoadingBoth = 1,
    NFBMediaFooterLoadingPhotos = 2,
    NFBMediaFooterLoadingVideos = 3,
    NFBMediaFooterRetryPhotos = 4,
    NFBMediaFooterRetryVideos = 5,
} NFBMediaFooterState;

typedef struct {
    uint64_t statusID;
    uint32_t attachmentCount;
    bool isRetweet;
    uintptr_t payloadKey;
} NFBMediaInputItem;

typedef struct {
    const NFBMediaInputItem* items;
    size_t itemCount;
    bool hasBottomCursor;
    bool hasErrorCursor;
    bool hasLoadingItem;
    bool hasEmptyMessage;
    const char* bottomCursorKey;
    bool isLoading;
    double nowSeconds;
} NFBMediaSnapshot;

typedef struct {
    uint64_t statusID;
    uint64_t order;
    uint32_t attachmentCount;
    uint32_t position;
    uint8_t source;
    bool pinned;
    bool isRetweet;
    uintptr_t payloadKey;
} NFBMediaOutputRow;

typedef struct {
    uint64_t statusID;
    uint64_t order;
    uint32_t attachmentCount;
    uint32_t insertOrder;
    bool pinned;
    bool isRetweet;
    uintptr_t payloadKey;
} NFBMediaRetainedRecord;

typedef struct {
    NFBMediaRetainedRecord* records;
    size_t count;
    size_t capacity;

    // Open-addressing index: statusID -> record index + 1 (0 = empty).
    uint64_t* hashKeys;
    size_t* hashVals;
    size_t hashCapacity;

    uint64_t oldestFrontier;
    bool refreshResetPending;
    bool hasReceivedSnapshot;
    bool hasBottomCursor;
    bool hadBottomCursor;
    bool hasErrorCursor;
    bool hasLoadingItem;
    bool isLoading;
    bool wasLoading;
    bool trackingEmptyLoad;
    bool stalled;

    size_t baselineRetainedCount;
    char baselineCursor[256];
    char currentCursor[256];
    uint32_t emptyLoadCycles;
    double cursorMissingSince;
} NFBMediaStreamState;

typedef struct {
    NFBMediaStreamState streams[NFBMediaStreamCount];
} NFBMediaEngine;

typedef struct {
    uint64_t safeHorizon;
    int bottleneckSource; // 0 = Photos, 1 = Videos, -1 = None
    NFBMediaFooterState footerState;
    bool photosFinished;
    bool videosFinished;
    bool photosStalled;
    bool videosStalled;
    NFBMediaOutputRow* rows;
    size_t rowCount;
    size_t retainedPhotoCount;
    size_t retainedVideoCount;
} NFBMediaPlan;

void nfb_media_engine_init(NFBMediaEngine* engine);
void nfb_media_engine_destroy(NFBMediaEngine* engine);
void nfb_media_engine_reset_for_refresh(NFBMediaEngine* engine);

void nfb_media_engine_ingest_snapshot(NFBMediaEngine* engine,
                                      int sourceIndex,
                                      const NFBMediaSnapshot* snapshot);

void nfb_media_engine_tick_loading(NFBMediaEngine* engine,
                                   int sourceIndex,
                                   bool isLoading,
                                   double nowSeconds);

void nfb_media_engine_clear_stall(NFBMediaEngine* engine, int sourceIndex);

bool nfb_media_engine_is_stream_finished(const NFBMediaEngine* engine,
                                         int sourceIndex,
                                         double nowSeconds);

void nfb_media_engine_compute_plan(const NFBMediaEngine* engine,
                                   double nowSeconds,
                                   NFBMediaPlan* outPlan);

void nfb_media_plan_free(NFBMediaPlan* plan);

#ifdef __cplusplus
}
#endif

#endif // NFB_PROFILE_MEDIA_ENGINE_H
