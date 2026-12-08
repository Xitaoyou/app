//
// NFBProfileMediaEngine.m
// Pure C11 implementation of the deterministic 2-way profile media merge engine.
// Compiles both as Objective-C (.m) inside the iOS tweak and as pure C11 (-x c)
// inside automated unit tests.
//

#include "ProfileMedia/NFBProfileMediaEngine.h"

#include <stdlib.h>
#include <string.h>

static const double kNFBCursorMissingGraceSeconds = 1.5;
static const uint32_t kNFBStallEmptyLoadThreshold = 4;

static uint64_t nfb_hash_u64(uint64_t x) {
    x ^= x >> 33;
    x *= 0xff51afd7ed558ccdULL;
    x ^= x >> 33;
    x *= 0xc4ceb9fe1a85ec53ULL;
    x ^= x >> 33;
    return x;
}

static void nfb_copy_cursor(char dst[256], const char* src) {
    if (!src || !src[0]) {
        dst[0] = '\0';
        return;
    }
    size_t len = strlen(src);
    if (len >= 255) len = 255;
    memcpy(dst, src, len);
    dst[len] = '\0';
}

static bool nfb_stream_hash_grow(NFBMediaStreamState* s, size_t newCap) {
    if (newCap < 32) newCap = 32;
    uint64_t* keys = (uint64_t*)calloc(newCap, sizeof(uint64_t));
    size_t* vals = (size_t*)calloc(newCap, sizeof(size_t));
    if (!keys || !vals) {
        free(keys);
        free(vals);
        return false;
    }
    size_t mask = newCap - 1;
    for (size_t i = 0; i < s->hashCapacity; i++) {
        uint64_t k = s->hashKeys[i];
        if (k == 0) continue;
        size_t slot = (size_t)(nfb_hash_u64(k) & mask);
        while (keys[slot] != 0) slot = (slot + 1) & mask;
        keys[slot] = k;
        vals[slot] = s->hashVals[i];
    }
    free(s->hashKeys);
    free(s->hashVals);
    s->hashKeys = keys;
    s->hashVals = vals;
    s->hashCapacity = newCap;
    return true;
}

static size_t nfb_stream_find(const NFBMediaStreamState* s, uint64_t statusID) {
    if (statusID == 0 || s->hashCapacity == 0) return SIZE_MAX;
    size_t mask = s->hashCapacity - 1;
    size_t slot = (size_t)(nfb_hash_u64(statusID) & mask);
    while (s->hashKeys[slot] != 0) {
        if (s->hashKeys[slot] == statusID) {
            return s->hashVals[slot] - 1;
        }
        slot = (slot + 1) & mask;
    }
    return SIZE_MAX;
}

static bool nfb_stream_upsert(NFBMediaStreamState* s,
                              uint64_t statusID,
                              uint64_t order,
                              uint32_t attachmentCount,
                              bool pinned,
                              bool isRetweet,
                              uintptr_t payloadKey) {
    if (statusID == 0) return false;
    size_t existing = nfb_stream_find(s, statusID);
    if (existing != SIZE_MAX) {
        NFBMediaRetainedRecord* rec = &s->records[existing];
        if (pinned) rec->pinned = true;
        if (attachmentCount >= rec->attachmentCount) {
            rec->attachmentCount = attachmentCount;
            if (payloadKey != 0) rec->payloadKey = payloadKey;
        }
        return false;
    }

    if (s->count == s->capacity) {
        size_t nextCap = s->capacity ? s->capacity * 2 : 64;
        NFBMediaRetainedRecord* next =
            (NFBMediaRetainedRecord*)realloc(s->records, nextCap * sizeof(NFBMediaRetainedRecord));
        if (!next) return false;
        s->records = next;
        s->capacity = nextCap;
    }

    if (s->hashCapacity == 0 || (s->count + 1) * 2 >= s->hashCapacity) {
        size_t nextHash = s->hashCapacity ? s->hashCapacity * 2 : 128;
        if (!nfb_stream_hash_grow(s, nextHash)) return false;
    }

    size_t idx = s->count++;
    NFBMediaRetainedRecord* rec = &s->records[idx];
    rec->statusID = statusID;
    rec->order = order;
    rec->attachmentCount = attachmentCount;
    rec->insertOrder = (uint32_t)idx;
    rec->pinned = pinned;
    rec->isRetweet = isRetweet;
    rec->payloadKey = payloadKey;

    size_t mask = s->hashCapacity - 1;
    size_t slot = (size_t)(nfb_hash_u64(statusID) & mask);
    while (s->hashKeys[slot] != 0) slot = (slot + 1) & mask;
    s->hashKeys[slot] = statusID;
    s->hashVals[slot] = idx + 1;
    return true;
}

static void nfb_stream_free(NFBMediaStreamState* s) {
    free(s->records);
    free(s->hashKeys);
    free(s->hashVals);
    memset(s, 0, sizeof(*s));
}

static void nfb_stream_reset_for_refresh(NFBMediaStreamState* s) {
    s->count = 0;
    if (s->hashCapacity > 0) {
        memset(s->hashKeys, 0, s->hashCapacity * sizeof(uint64_t));
        memset(s->hashVals, 0, s->hashCapacity * sizeof(size_t));
    }
    s->refreshResetPending = true;
    s->hasReceivedSnapshot = false;
    s->hasBottomCursor = false;
    s->hadBottomCursor = false;
    s->hasErrorCursor = false;
    s->hasLoadingItem = false;
    s->wasLoading = false;
    s->trackingEmptyLoad = false;
    s->stalled = false;
    s->baselineRetainedCount = 0;
    s->baselineCursor[0] = '\0';
    s->currentCursor[0] = '\0';
    s->emptyLoadCycles = 0;
    s->cursorMissingSince = 0.0;
}

void nfb_media_engine_init(NFBMediaEngine* engine) {
    if (!engine) return;
    memset(engine, 0, sizeof(*engine));
}

void nfb_media_engine_destroy(NFBMediaEngine* engine) {
    if (!engine) return;
    for (int i = 0; i < NFBMediaStreamCount; i++) {
        nfb_stream_free(&engine->streams[i]);
    }
}

void nfb_media_engine_reset_for_refresh(NFBMediaEngine* engine) {
    if (!engine) return;
    for (int i = 0; i < NFBMediaStreamCount; i++) {
        nfb_stream_reset_for_refresh(&engine->streams[i]);
    }
}

void nfb_media_engine_ingest_snapshot(NFBMediaEngine* engine,
                                      int sourceIndex,
                                      const NFBMediaSnapshot* snapshot) {
    if (!engine || !snapshot || sourceIndex < 0 || sourceIndex >= NFBMediaStreamCount) return;
    NFBMediaStreamState* s = &engine->streams[sourceIndex];

    size_t firstNonRetweet = SIZE_MAX;
    size_t secondNonRetweet = SIZE_MAX;
    size_t lastPostPos = SIZE_MAX;
    size_t nonRetweetCount = 0;

    for (size_t i = 0; i < snapshot->itemCount; i++) {
        if (snapshot->items[i].statusID == 0) continue;
        lastPostPos = i;
        if (!snapshot->items[i].isRetweet) {
            if (firstNonRetweet == SIZE_MAX) firstNonRetweet = i;
            else if (secondNonRetweet == SIZE_MAX) secondNonRetweet = i;
            nonRetweetCount++;
        }
    }

    bool firstIsPinned = (firstNonRetweet != SIZE_MAX &&
                          secondNonRetweet != SIZE_MAX &&
                          snapshot->items[firstNonRetweet].statusID <
                          snapshot->items[secondNonRetweet].statusID);

    uint64_t previousNonRetweet = UINT64_MAX;
    bool addedAnyPost = false;

    for (size_t i = 0; i < snapshot->itemCount; i++) {
        const NFBMediaInputItem* item = &snapshot->items[i];
        if (item->statusID == 0) continue;
        bool isPinned = (firstIsPinned && i == firstNonRetweet);
        if (!isPinned && !item->isRetweet) {
            previousNonRetweet = item->statusID;
        }
        uint64_t order = !item->isRetweet
            ? item->statusID
            : (previousNonRetweet == UINT64_MAX ? UINT64_MAX : previousNonRetweet - 1);
        if (nfb_stream_upsert(s, item->statusID, order, item->attachmentCount,
                              isPinned, item->isRetweet, item->payloadKey)) {
            addedAnyPost = true;
        }
    }

    // Compute tail frontier from the last 2 non-pinned, non-retweet posts.
    // Falls back to lastPostPos if the page contains exclusively retweets.
    uint64_t tailOldest = 0;
    size_t seenNonRetweets = 0;
    size_t skipFirst = firstIsPinned ? 1 : 0;
    size_t effectiveNonRetweets = (nonRetweetCount > skipFirst) ? (nonRetweetCount - skipFirst) : 0;
    size_t tailBegin = (effectiveNonRetweets >= 2) ? (effectiveNonRetweets - 2) : 0;

    for (size_t i = 0; i < snapshot->itemCount; i++) {
        const NFBMediaInputItem* item = &snapshot->items[i];
        if (item->statusID == 0 || item->isRetweet) continue;
        if (firstIsPinned && i == firstNonRetweet) continue;
        if (seenNonRetweets >= tailBegin) {
            if (tailOldest == 0 || item->statusID < tailOldest) {
                tailOldest = item->statusID;
            }
        }
        seenNonRetweets++;
    }
    if (tailOldest == 0 && lastPostPos != SIZE_MAX) {
        tailOldest = snapshot->items[lastPostPos].statusID;
    }

    if (tailOldest > 0) {
        if (s->refreshResetPending || s->oldestFrontier == 0 || tailOldest < s->oldestFrontier) {
            s->oldestFrontier = tailOldest;
            s->refreshResetPending = false;
        }
    } else if (s->refreshResetPending) {
        s->oldestFrontier = 0;
    }

    char nextCursor[256];
    nfb_copy_cursor(nextCursor, snapshot->hasBottomCursor ? snapshot->bottomCursorKey : NULL);
    bool cursorChanged = (nextCursor[0] != '\0' && strcmp(nextCursor, s->currentCursor) != 0);

    if (snapshot->hasBottomCursor) {
        s->hadBottomCursor = true;
        s->cursorMissingSince = 0.0;
    } else if (s->hadBottomCursor && s->cursorMissingSince == 0.0) {
        s->cursorMissingSince = snapshot->nowSeconds;
    }

    s->hasBottomCursor = snapshot->hasBottomCursor;
    s->hasErrorCursor = snapshot->hasErrorCursor;
    s->hasLoadingItem = snapshot->hasLoadingItem;
    s->isLoading = snapshot->isLoading;

    if (tailOldest > 0 || snapshot->hasBottomCursor || snapshot->hasEmptyMessage ||
        snapshot->hasLoadingItem || snapshot->hasErrorCursor) {
        s->hasReceivedSnapshot = true;
    }

    if (addedAnyPost || cursorChanged) {
        nfb_copy_cursor(s->currentCursor, nextCursor);
        s->emptyLoadCycles = 0;
        s->stalled = false;
        s->trackingEmptyLoad = false;
        s->baselineRetainedCount = s->count;
        nfb_copy_cursor(s->baselineCursor, nextCursor);
    } else {
        nfb_copy_cursor(s->currentCursor, nextCursor);
    }

    if (snapshot->hasErrorCursor) {
        s->stalled = true;
        s->trackingEmptyLoad = false;
    }
}

void nfb_media_engine_tick_loading(NFBMediaEngine* engine,
                                   int sourceIndex,
                                   bool isLoading,
                                   double nowSeconds) {
    if (!engine || sourceIndex < 0 || sourceIndex >= NFBMediaStreamCount) return;
    NFBMediaStreamState* s = &engine->streams[sourceIndex];
    s->isLoading = isLoading;

    if (isLoading) {
        if (!s->wasLoading) {
            s->wasLoading = true;
            s->trackingEmptyLoad = true;
            s->baselineRetainedCount = s->count;
            nfb_copy_cursor(s->baselineCursor, s->currentCursor);
        }
    } else if (s->wasLoading) {
        s->wasLoading = false;
        // A real network load finished (YES -> NO). Even if the server returned
        // a completely empty response (0 posts, no cursor, no empty message),
        // we now know we received an authoritative post-load snapshot.
        if (!s->hasErrorCursor && !s->hasLoadingItem) {
            s->hasReceivedSnapshot = true;
        }
        if (s->trackingEmptyLoad && !s->hasErrorCursor && !s->hasLoadingItem) {
            bool sameCount = (s->count == s->baselineRetainedCount);
            bool sameCursor = (strcmp(s->currentCursor, s->baselineCursor) == 0);
            if (sameCount && sameCursor && s->hasBottomCursor) {
                s->emptyLoadCycles++;
                if (s->emptyLoadCycles >= kNFBStallEmptyLoadThreshold) {
                    s->stalled = true;
                }
            }
        }
        s->trackingEmptyLoad = false;
    }

    if (s->hadBottomCursor && !s->hasBottomCursor && !s->hasLoadingItem &&
        !s->isLoading && s->cursorMissingSince == 0.0) {
        s->cursorMissingSince = nowSeconds;
    }
}

void nfb_media_engine_clear_stall(NFBMediaEngine* engine, int sourceIndex) {
    if (!engine || sourceIndex < 0 || sourceIndex >= NFBMediaStreamCount) return;
    NFBMediaStreamState* s = &engine->streams[sourceIndex];
    s->stalled = false;
    s->emptyLoadCycles = 0;
    s->hasErrorCursor = false;
}

bool nfb_media_engine_is_stream_finished(const NFBMediaEngine* engine,
                                         int sourceIndex,
                                         double nowSeconds) {
    if (!engine || sourceIndex < 0 || sourceIndex >= NFBMediaStreamCount) return true;
    const NFBMediaStreamState* s = &engine->streams[sourceIndex];
    // STRICT ZERO-MISS RULE:
    // Never mark a stream finished if it has an error, loading indicator, active load,
    // bottom cursor, or has never received a post-load snapshot.
    if (s->hasErrorCursor || s->hasLoadingItem || s->isLoading || s->hasBottomCursor) {
        return false;
    }
    if (!s->hasReceivedSnapshot) {
        return false;
    }
    if (!s->hadBottomCursor) {
        return true;
    }
    return (nowSeconds - s->cursorMissingSince) >= kNFBCursorMissingGraceSeconds;
}

static int nfb_compare_rows(const void* aPtr, const void* bPtr) {
    const NFBMediaOutputRow* a = (const NFBMediaOutputRow*)aPtr;
    const NFBMediaOutputRow* b = (const NFBMediaOutputRow*)bPtr;
    if (a->pinned != b->pinned) return a->pinned ? -1 : 1;
    if (a->order != b->order) return a->order > b->order ? -1 : 1;
    if (a->source != b->source) return a->source < b->source ? -1 : 1;
    if (a->position != b->position) return a->position < b->position ? -1 : 1;
    return 0;
}

void nfb_media_engine_compute_plan(const NFBMediaEngine* engine,
                                   double nowSeconds,
                                   NFBMediaPlan* outPlan) {
    if (!outPlan) return;
    memset(outPlan, 0, sizeof(*outPlan));
    outPlan->bottleneckSource = -1;
    if (!engine) return;

    const NFBMediaStreamState* p = &engine->streams[NFBMediaStreamPhotos];
    const NFBMediaStreamState* v = &engine->streams[NFBMediaStreamVideos];

    bool pDone = nfb_media_engine_is_stream_finished(engine, NFBMediaStreamPhotos, nowSeconds);
    bool vDone = nfb_media_engine_is_stream_finished(engine, NFBMediaStreamVideos, nowSeconds);
    bool pReady = p->hasReceivedSnapshot || pDone;
    bool vReady = v->hasReceivedSnapshot || vDone;
    bool pHasPosts = (p->oldestFrontier > 0);
    bool vHasPosts = (v->oldestFrontier > 0);

    outPlan->photosFinished = pDone;
    outPlan->videosFinished = vDone;
    outPlan->photosStalled = p->stalled || p->hasErrorCursor;
    outPlan->videosStalled = v->stalled || v->hasErrorCursor;
    outPlan->retainedPhotoCount = p->count;
    outPlan->retainedVideoCount = v->count;

    uint64_t safeHorizon = 0;
    int bottleneck = -1;

    if (!pReady && !vReady) {
        safeHorizon = UINT64_MAX;
        bottleneck = NFBMediaStreamPhotos;
    } else if (pReady && !vReady) {
        safeHorizon = UINT64_MAX;
        bottleneck = NFBMediaStreamVideos;
    } else if (!pReady && vReady) {
        safeHorizon = UINT64_MAX;
        bottleneck = NFBMediaStreamPhotos;
    } else if (pHasPosts && vHasPosts) {
        if (!pDone && !vDone) {
            safeHorizon = (p->oldestFrontier >= v->oldestFrontier) ? p->oldestFrontier : v->oldestFrontier;
            bottleneck = (p->oldestFrontier >= v->oldestFrontier) ? NFBMediaStreamPhotos : NFBMediaStreamVideos;
        } else if (!pDone && vDone) {
            safeHorizon = 0;
            bottleneck = NFBMediaStreamPhotos;
        } else if (pDone && !vDone) {
            safeHorizon = 0;
            bottleneck = NFBMediaStreamVideos;
        } else {
            safeHorizon = 0;
            bottleneck = -1;
        }
    } else if (pHasPosts && !vHasPosts) {
        if (!vDone) {
            safeHorizon = UINT64_MAX;
            bottleneck = NFBMediaStreamVideos;
        } else {
            safeHorizon = 0;
            bottleneck = pDone ? -1 : NFBMediaStreamPhotos;
        }
    } else if (!pHasPosts && vHasPosts) {
        if (!pDone) {
            safeHorizon = UINT64_MAX;
            bottleneck = NFBMediaStreamPhotos;
        } else {
            safeHorizon = 0;
            bottleneck = vDone ? -1 : NFBMediaStreamVideos;
        }
    } else {
        safeHorizon = 0;
        if (!pDone) bottleneck = NFBMediaStreamPhotos;
        else if (!vDone) bottleneck = NFBMediaStreamVideos;
        else bottleneck = -1;
    }

    outPlan->safeHorizon = safeHorizon;
    outPlan->bottleneckSource = bottleneck;

    if (!pReady && !vReady) {
        outPlan->footerState = NFBMediaFooterLoadingBoth;
    } else if (bottleneck == NFBMediaStreamPhotos) {
        outPlan->footerState = outPlan->photosStalled ? NFBMediaFooterRetryPhotos : NFBMediaFooterLoadingPhotos;
    } else if (bottleneck == NFBMediaStreamVideos) {
        outPlan->footerState = outPlan->videosStalled ? NFBMediaFooterRetryVideos : NFBMediaFooterLoadingVideos;
    } else {
        outPlan->footerState = NFBMediaFooterNone;
    }

    if (safeHorizon == UINT64_MAX) {
        return;
    }

    size_t maxTotal = p->count + v->count;
    if (maxTotal == 0) return;

    // Build deduplicated union (Photos U Videos) using an open-addressing map.
    size_t hashCap = 64;
    while (hashCap < maxTotal * 2 + 16) hashCap *= 2;
    uint64_t* dedupKeys = (uint64_t*)calloc(hashCap, sizeof(uint64_t));
    size_t* dedupVals = (size_t*)calloc(hashCap, sizeof(size_t));
    NFBMediaOutputRow* merged = (NFBMediaOutputRow*)malloc(maxTotal * sizeof(NFBMediaOutputRow));
    if (!dedupKeys || !dedupVals || !merged) {
        free(dedupKeys);
        free(dedupVals);
        free(merged);
        return;
    }

    size_t mergedCount = 0;
    size_t mask = hashCap - 1;

    for (int src = 0; src < NFBMediaStreamCount; src++) {
        const NFBMediaStreamState* s = &engine->streams[src];
        for (size_t i = 0; i < s->count; i++) {
            const NFBMediaRetainedRecord* rec = &s->records[i];
            if (rec->statusID == 0) continue;

            size_t slot = (size_t)(nfb_hash_u64(rec->statusID) & mask);
            size_t existingIdx = SIZE_MAX;
            while (dedupKeys[slot] != 0) {
                if (dedupKeys[slot] == rec->statusID) {
                    existingIdx = dedupVals[slot] - 1;
                    break;
                }
                slot = (slot + 1) & mask;
            }

            if (existingIdx != SIZE_MAX) {
                NFBMediaOutputRow* dst = &merged[existingIdx];
                if (rec->pinned) dst->pinned = true;
                // Keep the copy with strictly more attachments; tie-break stays on Photos (source 0).
                if (rec->attachmentCount > dst->attachmentCount) {
                    dst->attachmentCount = rec->attachmentCount;
                    dst->payloadKey = rec->payloadKey;
                    dst->source = (uint8_t)src;
                }
            } else {
                size_t idx = mergedCount++;
                NFBMediaOutputRow* dst = &merged[idx];
                dst->statusID = rec->statusID;
                dst->order = rec->order;
                dst->attachmentCount = rec->attachmentCount;
                dst->position = rec->insertOrder;
                dst->source = (uint8_t)src;
                dst->pinned = rec->pinned;
                dst->isRetweet = rec->isRetweet;
                dst->payloadKey = rec->payloadKey;
                dedupKeys[slot] = rec->statusID;
                dedupVals[slot] = idx + 1;
            }
        }
    }

    free(dedupKeys);
    free(dedupVals);

    // Filter by safeHorizon (keep all pinned rows and all rows with order >= safeHorizon).
    size_t emittedCount = 0;
    for (size_t i = 0; i < mergedCount; i++) {
        if (!merged[i].pinned && safeHorizon > 0 && merged[i].order < safeHorizon) {
            continue;
        }
        if (emittedCount != i) {
            merged[emittedCount] = merged[i];
        }
        emittedCount++;
    }

    if (emittedCount > 1) {
        qsort(merged, emittedCount, sizeof(NFBMediaOutputRow), nfb_compare_rows);
    }

    outPlan->rows = merged;
    outPlan->rowCount = emittedCount;
}

void nfb_media_plan_free(NFBMediaPlan* plan) {
    if (!plan) return;
    free(plan->rows);
    plan->rows = NULL;
    plan->rowCount = 0;
}
