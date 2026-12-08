//
// test_profile_media_engine.c
// Automated 14-scenario verification suite for NFBProfileMediaEngine.
// Compiled directly against production src/ProfileMedia/NFBProfileMediaEngine.m.
//

#include "ProfileMedia/NFBProfileMediaEngine.h"

#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(cond) do { \
    if (!(cond)) { \
        fprintf(stderr, "FAIL %s:%d: %s\n", __func__, __LINE__, #cond); \
        exit(1); \
    } \
} while (0)

static NFBMediaInputItem make_item(uint64_t id, uint32_t attachments, bool isRT) {
    NFBMediaInputItem it;
    it.statusID = id;
    it.attachmentCount = attachments;
    it.isRetweet = isRT;
    it.payloadKey = (uintptr_t)id;
    return it;
}

static bool plan_contains(const NFBMediaPlan* plan, uint64_t statusID) {
    for (size_t i = 0; i < plan->rowCount; i++) {
        if (plan->rows[i].statusID == statusID) return true;
    }
    return false;
}

static void assert_strictly_sorted_non_pinned(const NFBMediaPlan* plan) {
    bool seenNonPinned = false;
    uint64_t prevOrder = UINT64_MAX;
    for (size_t i = 0; i < plan->rowCount; i++) {
        if (plan->rows[i].pinned) {
            CHECK(!seenNonPinned);
            continue;
        }
        seenNonPinned = true;
        CHECK(plan->rows[i].order <= prevOrder);
        prevOrder = plan->rows[i].order;
    }
}

// 1. @lurker99os: videos arrive first while photos flicker empty / load slowly.
static void test_lurker99os_videos_first_photos_slow(void) {
    NFBMediaEngine e;
    nfb_media_engine_init(&e);

    // Videos arrive immediately with 3 videos and no more pages.
    NFBMediaInputItem vids[3] = {
        make_item(20000030, 1, false),
        make_item(20000020, 1, false),
        make_item(20000010, 1, false),
    };
    NFBMediaSnapshot vs = {vids, 3, false, false, false, false, NULL, false, 1.0};
    nfb_media_engine_ingest_snapshot(&e, NFBMediaStreamVideos, &vs);

    // Photos hasn't loaded yet (initial empty placeholder before load starts).
    NFBMediaSnapshot psEmpty = {NULL, 0, false, false, false, false, NULL, true, 1.0};
    nfb_media_engine_ingest_snapshot(&e, NFBMediaStreamPhotos, &psEmpty);

    NFBMediaPlan p1;
    nfb_media_engine_compute_plan(&e, 1.0, &p1);
    CHECK(!p1.photosFinished);
    CHECK(p1.videosFinished);
    CHECK(p1.bottleneckSource == NFBMediaStreamPhotos);
    CHECK(p1.footerState == NFBMediaFooterLoadingPhotos);
    nfb_media_plan_free(&p1);

    // Now photos delivers page 1 (with cursor) and page 2 (final).
    NFBMediaInputItem ph1[2] = {
        make_item(20000035, 2, false),
        make_item(20000025, 1, false),
    };
    NFBMediaSnapshot ps1 = {ph1, 2, true, false, false, false, "p_cur_1", false, 2.0};
    nfb_media_engine_ingest_snapshot(&e, NFBMediaStreamPhotos, &ps1);

    NFBMediaInputItem ph2[4] = {
        make_item(20000035, 2, false),
        make_item(20000025, 1, false),
        make_item(20000015, 4, false),
        make_item(20000005, 1, false),
    };
    NFBMediaSnapshot ps2 = {ph2, 4, false, false, false, false, NULL, false, 3.0};
    nfb_media_engine_ingest_snapshot(&e, NFBMediaStreamPhotos, &ps2);

    // After 1.5s cursor-missing grace, BOTH streams finish and ALL 7 posts appear!
    NFBMediaPlan pFinal;
    nfb_media_engine_compute_plan(&e, 5.0, &pFinal);
    CHECK(pFinal.photosFinished && pFinal.videosFinished);
    CHECK(pFinal.safeHorizon == 0);
    CHECK(pFinal.footerState == NFBMediaFooterNone);
    CHECK(pFinal.rowCount == 7);
    assert_strictly_sorted_non_pinned(&pFinal);
    CHECK(plan_contains(&pFinal, 20000035));
    CHECK(plan_contains(&pFinal, 20000030));
    CHECK(plan_contains(&pFinal, 20000025));
    CHECK(plan_contains(&pFinal, 20000020));
    CHECK(plan_contains(&pFinal, 20000015));
    CHECK(plan_contains(&pFinal, 20000010));
    CHECK(plan_contains(&pFinal, 20000005));
    nfb_media_plan_free(&pFinal);
    nfb_media_engine_destroy(&e);
    printf("PASS: test_lurker99os_videos_first_photos_slow\n");
}

// 2. @Rinnnkjmru: dense multi-month photos (10 pages = 200) + sparse videos (2 pages = 12).
static void test_rinnnkjmru_dense_photos_sparse_videos(void) {
    NFBMediaEngine e;
    nfb_media_engine_init(&e);

    // 10 pages of 20 photos = 200 photos (IDs 2122000000 down by 1000).
    // 2 pages of 6 videos interleaved across the full range.
    NFBMediaInputItem allPhotos[200];
    for (size_t i = 0; i < 200; i++) {
        allPhotos[i] = make_item(2122000000ULL - (uint64_t)i * 1000ULL, 2, false);
    }
    NFBMediaInputItem allVideos[12];
    for (size_t i = 0; i < 12; i++) {
        allVideos[i] = make_item(2121995500ULL - (uint64_t)i * 17000ULL, 1, false);
    }

    // Videos loads page 1 (6 videos) immediately while photos only has page 1 (20 photos).
    NFBMediaSnapshot v1 = {allVideos, 6, true, false, false, false, "v_c1", false, 1.0};
    nfb_media_engine_ingest_snapshot(&e, NFBMediaStreamVideos, &v1);

    for (size_t page = 0; page < 10; page++) {
        char cur[32];
        snprintf(cur, sizeof(cur), "p_c%zu", page + 1);
        bool hasMore = (page < 9);
        NFBMediaSnapshot ps = {allPhotos, (page + 1) * 20, hasMore, false, false, false,
                               hasMore ? cur : NULL, false, 2.0 + (double)page};
        nfb_media_engine_ingest_snapshot(&e, NFBMediaStreamPhotos, &ps);

        if (page == 4) {
            NFBMediaSnapshot v2 = {allVideos, 12, false, false, false, false, NULL, false, 7.0};
            nfb_media_engine_ingest_snapshot(&e, NFBMediaStreamVideos, &v2);
        }

        NFBMediaPlan mid;
        nfb_media_engine_compute_plan(&e, 2.0 + (double)page, &mid);
        assert_strictly_sorted_non_pinned(&mid);
        nfb_media_plan_free(&mid);
    }

    NFBMediaPlan fin;
    nfb_media_engine_compute_plan(&e, 20.0, &fin);
    CHECK(fin.photosFinished && fin.videosFinished);
    CHECK(fin.rowCount == 212);
    assert_strictly_sorted_non_pinned(&fin);
    for (size_t i = 0; i < 200; i++) CHECK(plan_contains(&fin, allPhotos[i].statusID));
    for (size_t i = 0; i < 12; i++) CHECK(plan_contains(&fin, allVideos[i].statusID));
    nfb_media_plan_free(&fin);
    nfb_media_engine_destroy(&e);
    printf("PASS: test_rinnnkjmru_dense_photos_sparse_videos\n");
}

// 3. Mega-account (5,000 posts: 3,500 photos + 1,500 videos) with URT sliding-window pruning!
static void test_mega_account_5000_posts_with_urt_pruning(void) {
    NFBMediaEngine e;
    nfb_media_engine_init(&e);

    const size_t totalPhotos = 3500;
    const size_t totalVideos = 1500;
    const size_t pageSize = 50;
    const size_t urtWindow = 100; // X prunes older/top items beyond 100 rows!

    NFBMediaInputItem* windowBuf = (NFBMediaInputItem*)calloc(urtWindow, sizeof(NFBMediaInputItem));
    CHECK(windowBuf != NULL);

    // Page all 3500 photos with URT sliding window.
    for (size_t loaded = pageSize; loaded <= totalPhotos; loaded += pageSize) {
        size_t winStart = (loaded > urtWindow) ? (loaded - urtWindow) : 0;
        size_t winLen = loaded - winStart;
        for (size_t i = 0; i < winLen; i++) {
            uint64_t id = 9000000000ULL - (uint64_t)(winStart + i) * 10ULL;
            windowBuf[i] = make_item(id, 1, false);
        }
        bool hasMore = (loaded < totalPhotos);
        char cur[32];
        snprintf(cur, sizeof(cur), "mp_%zu", loaded);
        NFBMediaSnapshot ps = {windowBuf, winLen, hasMore, false, false, false,
                               hasMore ? cur : NULL, false, (double)loaded * 0.01};
        nfb_media_engine_ingest_snapshot(&e, NFBMediaStreamPhotos, &ps);
    }

    // Page all 1500 videos with URT sliding window.
    for (size_t loaded = pageSize; loaded <= totalVideos; loaded += pageSize) {
        size_t winStart = (loaded > urtWindow) ? (loaded - urtWindow) : 0;
        size_t winLen = loaded - winStart;
        for (size_t i = 0; i < winLen; i++) {
            uint64_t id = 9000000005ULL - (uint64_t)(winStart + i) * 20ULL;
            windowBuf[i] = make_item(id, 1, false);
        }
        bool hasMore = (loaded < totalVideos);
        char cur[32];
        snprintf(cur, sizeof(cur), "mv_%zu", loaded);
        NFBMediaSnapshot vs = {windowBuf, winLen, hasMore, false, false, false,
                               hasMore ? cur : NULL, false, 100.0 + (double)loaded * 0.01};
        nfb_media_engine_ingest_snapshot(&e, NFBMediaStreamVideos, &vs);
    }

    // Also simulate URT reloading only the top 40 photos after user scrolls up:
    // oldestFrontier MUST NOT regress!
    for (size_t i = 0; i < 40; i++) {
        windowBuf[i] = make_item(9000000000ULL - (uint64_t)i * 10ULL, 1, false);
    }
    NFBMediaSnapshot topReload = {windowBuf, 40, false, false, false, false, NULL, false, 200.0};
    nfb_media_engine_ingest_snapshot(&e, NFBMediaStreamPhotos, &topReload);

    NFBMediaPlan fin;
    nfb_media_engine_compute_plan(&e, 205.0, &fin);
    CHECK(fin.photosFinished && fin.videosFinished);
    CHECK(fin.retainedPhotoCount == totalPhotos);
    CHECK(fin.retainedVideoCount == totalVideos);
    CHECK(fin.rowCount == totalPhotos + totalVideos);
    assert_strictly_sorted_non_pinned(&fin);

    free(windowBuf);
    nfb_media_plan_free(&fin);
    nfb_media_engine_destroy(&e);
    printf("PASS: test_mega_account_5000_posts_with_urt_pruning (5000/5000 retained)\n");
}

// 4. Pure-photo account (200 photos, 0 videos returning empty message).
static void test_pure_photo_account(void) {
    NFBMediaEngine e;
    nfb_media_engine_init(&e);

    NFBMediaInputItem ph[5] = {
        make_item(500, 1, false), make_item(400, 1, false),
        make_item(300, 1, false), make_item(200, 1, false), make_item(100, 1, false)
    };
    NFBMediaSnapshot ps = {ph, 5, false, false, false, false, NULL, false, 1.0};
    NFBMediaSnapshot vs = {NULL, 0, false, false, false, true, NULL, false, 1.0};
    nfb_media_engine_ingest_snapshot(&e, NFBMediaStreamPhotos, &ps);
    nfb_media_engine_ingest_snapshot(&e, NFBMediaStreamVideos, &vs);

    NFBMediaPlan plan;
    nfb_media_engine_compute_plan(&e, 1.0, &plan);
    CHECK(plan.photosFinished && plan.videosFinished);
    CHECK(plan.rowCount == 5);
    CHECK(plan.footerState == NFBMediaFooterNone);
    nfb_media_plan_free(&plan);
    nfb_media_engine_destroy(&e);
    printf("PASS: test_pure_photo_account\n");
}

// 5. Pure-video account where Photos returns pure empty @[] after a real load cycle.
static void test_pure_video_account_empty_photo_response(void) {
    NFBMediaEngine e;
    nfb_media_engine_init(&e);

    NFBMediaInputItem vids[3] = {
        make_item(900, 1, false), make_item(800, 1, false), make_item(700, 1, false)
    };
    NFBMediaSnapshot vs = {vids, 3, false, false, false, false, NULL, false, 1.0};
    nfb_media_engine_ingest_snapshot(&e, NFBMediaStreamVideos, &vs);

    // Photos executes a real load cycle (loading=true -> loading=false) with 0 posts & 0 cursors.
    nfb_media_engine_tick_loading(&e, NFBMediaStreamPhotos, true, 1.0);
    nfb_media_engine_tick_loading(&e, NFBMediaStreamPhotos, false, 1.5);

    NFBMediaPlan plan;
    nfb_media_engine_compute_plan(&e, 1.6, &plan);
    CHECK(plan.photosFinished && plan.videosFinished);
    CHECK(plan.rowCount == 3);
    CHECK(plan.footerState == NFBMediaFooterNone);
    nfb_media_plan_free(&plan);
    nfb_media_engine_destroy(&e);
    printf("PASS: test_pure_video_account_empty_photo_response\n");
}

// 6. 1:100 extreme imbalance (100 recent photos, 1 old video).
static void test_extreme_1_to_100_imbalance(void) {
    NFBMediaEngine e;
    nfb_media_engine_init(&e);

    NFBMediaInputItem ph[100];
    for (size_t i = 0; i < 100; i++) ph[i] = make_item(50000 - i, 1, false);
    NFBMediaInputItem vd[1] = { make_item(1000, 1, false) };

    NFBMediaSnapshot ps = {ph, 100, false, false, false, false, NULL, false, 1.0};
    NFBMediaSnapshot vs = {vd, 1, false, false, false, false, NULL, false, 1.0};
    nfb_media_engine_ingest_snapshot(&e, NFBMediaStreamPhotos, &ps);
    nfb_media_engine_ingest_snapshot(&e, NFBMediaStreamVideos, &vs);

    NFBMediaPlan plan;
    nfb_media_engine_compute_plan(&e, 1.0, &plan);
    CHECK(plan.rowCount == 101);
    assert_strictly_sorted_non_pinned(&plan);
    CHECK(plan.rows[100].statusID == 1000);
    nfb_media_plan_free(&plan);
    nfb_media_engine_destroy(&e);
    printf("PASS: test_extreme_1_to_100_imbalance\n");
}

// 7. Out-of-order pinned tweet at index 0 does not poison frontier.
static void test_pinned_old_post_does_not_poison_frontier(void) {
    NFBMediaEngine e;
    nfb_media_engine_init(&e);

    NFBMediaInputItem ph[3] = {
        make_item(100, 1, false),   // Old pinned photo from 2021!
        make_item(9000, 1, false),
        make_item(8000, 1, false),
    };
    NFBMediaInputItem vd[2] = {
        make_item(8500, 1, false),
        make_item(7500, 1, false),
    };
    NFBMediaSnapshot ps = {ph, 3, true, false, false, false, "pc1", false, 1.0};
    NFBMediaSnapshot vs = {vd, 2, true, false, false, false, "vc1", false, 1.0};
    nfb_media_engine_ingest_snapshot(&e, NFBMediaStreamPhotos, &ps);
    nfb_media_engine_ingest_snapshot(&e, NFBMediaStreamVideos, &vs);

    NFBMediaPlan plan;
    nfb_media_engine_compute_plan(&e, 1.0, &plan);
    // Frontier must be MAX(8000, 7500) == 8000, NOT poisoned by pinned ID 100!
    CHECK(plan.safeHorizon == 8000);
    CHECK(plan.bottleneckSource == NFBMediaStreamPhotos);
    CHECK(plan.rowCount == 4); // pinned 100 + 9000 + 8500 + 8000 (7500 held back until photos catches up)
    CHECK(plan.rows[0].statusID == 100 && plan.rows[0].pinned);
    CHECK(plan.rows[1].statusID == 9000);
    CHECK(plan.rows[2].statusID == 8500);
    CHECK(plan.rows[3].statusID == 8000);
    nfb_media_plan_free(&plan);
    nfb_media_engine_destroy(&e);
    printf("PASS: test_pinned_old_post_does_not_poison_frontier\n");
}

// 8. All-retweet first page + interspersed retweets.
static void test_all_retweet_page_and_interspersed_retweets(void) {
    NFBMediaEngine e;
    nfb_media_engine_init(&e);

    NFBMediaInputItem ph[3] = {
        make_item(4000, 1, true),
        make_item(3000, 1, true),
        make_item(2000, 1, true),
    };
    NFBMediaInputItem vd[2] = {
        make_item(5000, 1, false),
        make_item(2500, 1, false),
    };
    NFBMediaSnapshot ps = {ph, 3, false, false, false, false, NULL, false, 1.0};
    NFBMediaSnapshot vs = {vd, 2, false, false, false, false, NULL, false, 1.0};
    nfb_media_engine_ingest_snapshot(&e, NFBMediaStreamPhotos, &ps);
    nfb_media_engine_ingest_snapshot(&e, NFBMediaStreamVideos, &vs);

    NFBMediaPlan plan;
    nfb_media_engine_compute_plan(&e, 1.0, &plan);
    CHECK(plan.rowCount == 5);
    CHECK(plan_contains(&plan, 4000));
    CHECK(plan_contains(&plan, 3000));
    CHECK(plan_contains(&plan, 2000));
    CHECK(plan_contains(&plan, 5000));
    CHECK(plan_contains(&plan, 2500));
    nfb_media_plan_free(&plan);
    nfb_media_engine_destroy(&e);
    printf("PASS: test_all_retweet_page_and_interspersed_retweets\n");
}

// 9. Mixed photo+video duplicate post deduplication keeps higher attachment count.
static void test_mixed_duplicate_keeps_higher_attachments(void) {
    NFBMediaEngine e;
    nfb_media_engine_init(&e);

    NFBMediaInputItem ph[1] = { make_item(7777, 1, false) };
    NFBMediaInputItem vd[1] = { make_item(7777, 4, false) };
    NFBMediaSnapshot ps = {ph, 1, false, false, false, false, NULL, false, 1.0};
    NFBMediaSnapshot vs = {vd, 1, false, false, false, false, NULL, false, 1.0};
    nfb_media_engine_ingest_snapshot(&e, NFBMediaStreamPhotos, &ps);
    nfb_media_engine_ingest_snapshot(&e, NFBMediaStreamVideos, &vs);

    NFBMediaPlan plan;
    nfb_media_engine_compute_plan(&e, 1.0, &plan);
    CHECK(plan.rowCount == 1);
    CHECK(plan.rows[0].statusID == 7777);
    CHECK(plan.rows[0].attachmentCount == 4);
    nfb_media_plan_free(&plan);
    nfb_media_engine_destroy(&e);
    printf("PASS: test_mixed_duplicate_keeps_higher_attachments\n");
}

// 10. 429 rate-limit stall (10 empty load cycles with cursor) NEVER skips posts; recovers on retry!
static void test_429_rate_limit_stall_never_skips(void) {
    NFBMediaEngine e;
    nfb_media_engine_init(&e);

    NFBMediaInputItem ph[3] = {
        make_item(3000, 1, false), make_item(2000, 1, false), make_item(1000, 1, false)
    };
    NFBMediaInputItem vd1[1] = { make_item(2500, 1, false) };
    NFBMediaSnapshot ps = {ph, 3, false, false, false, false, NULL, false, 1.0};
    NFBMediaSnapshot vs1 = {vd1, 1, true, false, false, false, "v_stuck", false, 1.0};
    nfb_media_engine_ingest_snapshot(&e, NFBMediaStreamPhotos, &ps);
    nfb_media_engine_ingest_snapshot(&e, NFBMediaStreamVideos, &vs1);

    // Simulate 10 consecutive failed/empty load cycles on Videos while cursor stays "v_stuck".
    for (int i = 0; i < 10; i++) {
        nfb_media_engine_tick_loading(&e, NFBMediaStreamVideos, true, 2.0 + i * 2.0);
        nfb_media_engine_tick_loading(&e, NFBMediaStreamVideos, false, 3.0 + i * 2.0);
    }

    NFBMediaPlan stalledPlan;
    nfb_media_engine_compute_plan(&e, 25.0, &stalledPlan);
    // STRICT ZERO-MISS: Videos MUST NOT be marked finished! Older photos (2000, 1000) stay held!
    CHECK(!stalledPlan.videosFinished);
    CHECK(stalledPlan.videosStalled);
    CHECK(stalledPlan.footerState == NFBMediaFooterRetryVideos);
    CHECK(stalledPlan.safeHorizon == 0 || stalledPlan.bottleneckSource == NFBMediaStreamVideos);
    nfb_media_plan_free(&stalledPlan);

    // User taps Retry -> stall clears -> server recovers with missing old videos 1500 & 500!
    nfb_media_engine_clear_stall(&e, NFBMediaStreamVideos);
    NFBMediaInputItem vd2[3] = {
        make_item(2500, 1, false), make_item(1500, 1, false), make_item(500, 1, false)
    };
    NFBMediaSnapshot vs2 = {vd2, 3, false, false, false, false, NULL, false, 26.0};
    nfb_media_engine_ingest_snapshot(&e, NFBMediaStreamVideos, &vs2);

    NFBMediaPlan recovered;
    nfb_media_engine_compute_plan(&e, 28.0, &recovered);
    CHECK(recovered.photosFinished && recovered.videosFinished);
    CHECK(recovered.rowCount == 6);
    CHECK(plan_contains(&recovered, 1500));
    CHECK(plan_contains(&recovered, 500));
    CHECK(recovered.footerState == NFBMediaFooterNone);
    nfb_media_plan_free(&recovered);
    nfb_media_engine_destroy(&e);
    printf("PASS: test_429_rate_limit_stall_never_skips\n");
}

// 11. Error cursor locks horizon, shows Retry, and recovers cleanly.
static void test_error_cursor_recovery(void) {
    NFBMediaEngine e;
    nfb_media_engine_init(&e);

    NFBMediaInputItem ph[1] = { make_item(5000, 1, false) };
    NFBMediaInputItem vd[1] = { make_item(4000, 1, false) };
    NFBMediaSnapshot ps = {ph, 1, true, true, false, false, "err_cur", false, 1.0};
    NFBMediaSnapshot vs = {vd, 1, false, false, false, false, NULL, false, 1.0};
    nfb_media_engine_ingest_snapshot(&e, NFBMediaStreamPhotos, &ps);
    nfb_media_engine_ingest_snapshot(&e, NFBMediaStreamVideos, &vs);

    NFBMediaPlan p1;
    nfb_media_engine_compute_plan(&e, 5.0, &p1);
    CHECK(!p1.photosFinished);
    CHECK(p1.footerState == NFBMediaFooterRetryPhotos);
    nfb_media_plan_free(&p1);

    nfb_media_engine_clear_stall(&e, NFBMediaStreamPhotos);
    NFBMediaInputItem ph2[2] = { make_item(5000, 1, false), make_item(3000, 1, false) };
    NFBMediaSnapshot ps2 = {ph2, 2, false, false, false, false, NULL, false, 6.0};
    nfb_media_engine_ingest_snapshot(&e, NFBMediaStreamPhotos, &ps2);

    NFBMediaPlan p2;
    nfb_media_engine_compute_plan(&e, 8.0, &p2);
    CHECK(p2.photosFinished && p2.videosFinished);
    CHECK(p2.rowCount == 3);
    nfb_media_plan_free(&p2);
    nfb_media_engine_destroy(&e);
    printf("PASS: test_error_cursor_recovery\n");
}

// 12. Cursor-swap grace period (< 1.5s missing cursor followed by new cursor).
static void test_cursor_swap_grace_period(void) {
    NFBMediaEngine e;
    nfb_media_engine_init(&e);

    NFBMediaInputItem ph[1] = { make_item(10000, 1, false) };
    NFBMediaSnapshot ps1 = {ph, 1, true, false, false, false, "c1", false, 1.0};
    nfb_media_engine_ingest_snapshot(&e, NFBMediaStreamPhotos, &ps1);

    // Transiently missing cursor at t=2.0s.
    NFBMediaSnapshot psGap = {ph, 1, false, false, false, false, NULL, false, 2.0};
    nfb_media_engine_ingest_snapshot(&e, NFBMediaStreamPhotos, &psGap);
    CHECK(!nfb_media_engine_is_stream_finished(&e, NFBMediaStreamPhotos, 2.8));

    // New cursor arrives at t=2.9s -> grace timer resets!
    NFBMediaInputItem ph2[2] = { make_item(10000, 1, false), make_item(9000, 1, false) };
    NFBMediaSnapshot ps2 = {ph2, 2, true, false, false, false, "c2", false, 2.9};
    nfb_media_engine_ingest_snapshot(&e, NFBMediaStreamPhotos, &ps2);
    CHECK(!nfb_media_engine_is_stream_finished(&e, NFBMediaStreamPhotos, 10.0));

    nfb_media_engine_destroy(&e);
    printf("PASS: test_cursor_swap_grace_period\n");
}

// 13. Pull-to-refresh resets retained posts and frontier cleanly.
static void test_pull_to_refresh_reset(void) {
    NFBMediaEngine e;
    nfb_media_engine_init(&e);

    NFBMediaInputItem ph1[2] = { make_item(2000, 1, false), make_item(1000, 1, false) };
    NFBMediaSnapshot ps1 = {ph1, 2, false, false, false, false, NULL, false, 1.0};
    NFBMediaSnapshot vs1 = {NULL, 0, false, false, false, true, NULL, false, 1.0};
    nfb_media_engine_ingest_snapshot(&e, NFBMediaStreamPhotos, &ps1);
    nfb_media_engine_ingest_snapshot(&e, NFBMediaStreamVideos, &vs1);

    nfb_media_engine_reset_for_refresh(&e);

    NFBMediaInputItem phNew[1] = { make_item(3000, 1, false) };
    NFBMediaSnapshot psNew = {phNew, 1, false, false, false, false, NULL, false, 5.0};
    NFBMediaSnapshot vsNew = {NULL, 0, false, false, false, true, NULL, false, 5.0};
    nfb_media_engine_ingest_snapshot(&e, NFBMediaStreamPhotos, &psNew);
    nfb_media_engine_ingest_snapshot(&e, NFBMediaStreamVideos, &vsNew);

    NFBMediaPlan plan;
    nfb_media_engine_compute_plan(&e, 5.0, &plan);
    CHECK(plan.rowCount == 1);
    CHECK(plan.rows[0].statusID == 3000);
    nfb_media_plan_free(&plan);
    nfb_media_engine_destroy(&e);
    printf("PASS: test_pull_to_refresh_reset\n");
}

// 14. NSFW / protected-followed account with sensitive media & non-monotonic IDs.
static void test_nsfw_and_protected_account_preservation(void) {
    NFBMediaEngine e;
    nfb_media_engine_init(&e);

    NFBMediaInputItem ph[4] = {
        make_item(80004, 4, false),
        make_item(80002, 2, false),
        make_item(80003, 1, false), // Out-of-order sensitive tweet
        make_item(80001, 1, false),
    };
    NFBMediaInputItem vd[2] = {
        make_item(80005, 1, false),
        make_item(80000, 1, false),
    };
    NFBMediaSnapshot ps = {ph, 4, false, false, false, false, NULL, false, 1.0};
    NFBMediaSnapshot vs = {vd, 2, false, false, false, false, NULL, false, 1.0};
    nfb_media_engine_ingest_snapshot(&e, NFBMediaStreamPhotos, &ps);
    nfb_media_engine_ingest_snapshot(&e, NFBMediaStreamVideos, &vs);

    NFBMediaPlan plan;
    nfb_media_engine_compute_plan(&e, 1.0, &plan);
    CHECK(plan.rowCount == 6);
    assert_strictly_sorted_non_pinned(&plan);
    for (uint64_t id = 80000; id <= 80005; id++) CHECK(plan_contains(&plan, id));
    nfb_media_plan_free(&plan);
    nfb_media_engine_destroy(&e);
    printf("PASS: test_nsfw_and_protected_account_preservation\n");
}

int main(void) {
    test_lurker99os_videos_first_photos_slow();
    test_rinnnkjmru_dense_photos_sparse_videos();
    test_mega_account_5000_posts_with_urt_pruning();
    test_pure_photo_account();
    test_pure_video_account_empty_photo_response();
    test_extreme_1_to_100_imbalance();
    test_pinned_old_post_does_not_poison_frontier();
    test_all_retweet_page_and_interspersed_retweets();
    test_mixed_duplicate_keeps_higher_attachments();
    test_429_rate_limit_stall_never_skips();
    test_error_cursor_recovery();
    test_cursor_swap_grace_period();
    test_pull_to_refresh_reset();
    test_nsfw_and_protected_account_preservation();
    printf("ALL 14 PROFILE MEDIA ENGINE TESTS PASSED (0 MISSED POSTS)\n");
    return 0;
}
