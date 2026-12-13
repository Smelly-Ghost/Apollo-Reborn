#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

// Show Hidden Posts, second half. Reddit no longer honors show=all for hidden
// posts (it only returns a post for the few minutes after it was hidden), so a
// subreddit feed gets them from the account's own Hidden listing instead:
// /user/<name>/hidden, newest hide first, which Reddit caps at about 1000 posts.
// The saved index of that list keeps posts after they fall off its end.

typedef void (^ApolloShowHiddenLinksCompletion)(NSArray *links);

// The posts `username` has hidden in `subreddit` that were made before
// `newerThan` (nil: any) and not before `olderThan` (nil: any), as RDKLink
// objects, through `client`. Waits until the account's Hidden list index is up
// to date at the top and, while it is still being built, reaches `cutoff`
// (nil: the whole list). See ApolloShowHiddenPostsMerge.m. `completion` runs
// on the main queue. Main thread only.
void ApolloShowHiddenLinksForPage(id client, NSString *username, NSString *subreddit, NSDate *_Nullable newerThan,
                                  NSDate *_Nullable olderThan, NSDate *_Nullable cutoff,
                                  ApolloShowHiddenLinksCompletion completion);

// Builds (or brings up to date) `username`'s Hidden list index in the
// background, so the first subreddit page doesn't wait for it. Main thread only.
void ApolloShowHiddenBuildIndex(id client, NSString *username);

// Builds the active account's index when Show Hidden Posts is on and it's an
// API-key account (ApolloShowHiddenPostsHooks.xm). Main thread only.
void ApolloShowHiddenBuildIndexIfEnabled(void);

// Makes the next page check the top of the Hidden list for new hides, without
// waiting out the usual 2 minutes. Main thread only.
void ApolloShowHiddenForgetHiddenLinks(void);

// The creation date of the oldest unpinned post in `items`, or nil.
NSDate *_Nullable ApolloShowHiddenOldestUnpinned(NSArray *items);

// `items` (one page of `subreddit`'s listing) with the hidden posts from
// `hiddenLinks` that belong to it. The feed is ordered by creation time, or by
// score when `byScore` (Top). A page covers the posts from the lowest value
// among its unpinned posts up to `upperOrNil` (the previous page's lowest; nil
// for a first page, which takes everything above). The last page (`lastPage`)
// also takes everything below. Each added post goes in front of the first
// unpinned post with a lower value. Posts already on the page are left out.
// `lowestOut` gets this page's lowest value, for the next page. Main thread only.
NSArray *ApolloShowHiddenMergePage(NSArray *items, NSArray *hiddenLinks, NSString *subreddit, BOOL byScore,
                                   NSNumber *_Nullable upperOrNil, BOOL lastPage,
                                   NSNumber *_Nullable *_Nullable lowestOut, NSUInteger *_Nullable addedOut);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
