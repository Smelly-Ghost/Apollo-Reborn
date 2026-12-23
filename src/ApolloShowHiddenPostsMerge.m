#import "ApolloShowHiddenPostsMerge.h"

#import <objc/message.h>

#import "ApolloClasses.h"
#import "ApolloCommon.h"

// See the header. Every Reddit call goes through RedditKit (its listing call
// and -thingsByFullNames:completion:), so requests are signed for `client`'s
// account like any other Apollo makes.
//
// The account's Hidden list is kept as an index (fullname, subreddit, created)
// in Library/Caches, in hide order, newest first. Building it the first time
// takes up to 10 requests; after that one request at the top of the list
// usually finds every new hide (it stops at the first post it already has).
// Posts stay in the index when they fall off the end of Reddit's list (up to
// 10,000), and leave it when Reddit says they are unhidden or gone. A
// page then fetches only its own subreddit's posts in its date range, in one
// /api/info request, unless this launch already has them.

static NSUInteger const kApolloShowHiddenPageSize = 100;
static NSUInteger const kApolloShowHiddenMaxPages = 10;          // Reddit stops at ~1000
// The saved index keeps what it has seen after Reddit's list lets go of it, so
// it reaches further back the longer the setting has been on.
static NSUInteger const kApolloShowHiddenMaxEntries = 10000;
static NSUInteger const kApolloShowHiddenMaxFetch = 1000;        // posts one page asks /api/info for
static NSUInteger const kApolloShowHiddenInfoBatch = 100;        // /api/info limit
static NSTimeInterval const kApolloShowHiddenSyncInterval = 2 * 60;
// Bumped when a saved index can't be trusted (v1 and v2 could mark a partial or failed build complete).
static NSInteger const kApolloShowHiddenIndexVersion = 3;
static NSTimeInterval const kApolloShowHiddenRetryDelay = 60;

typedef void (^ApolloShowHiddenListingCompletion)(NSArray *items, id nextPagination, NSError *error);
typedef void (^ApolloShowHiddenThingsCompletion)(NSArray *things, NSError *error);

@interface ApolloShowHiddenWaiter : NSObject
@property (nonatomic, strong) NSDate *cutoff;                    // nil: needs the whole list
@property (nonatomic, copy) dispatch_block_t ready;
@end

@implementation ApolloShowHiddenWaiter
@end

@interface ApolloShowHiddenIndex : NSObject
@property (nonatomic, copy) NSString *username;
@property (nonatomic, weak) id client;
// Hide order, newest first: @{ @"n": fullname, @"s": lowercased subreddit, @"c": created (seconds since 1970) }.
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *entries;
@property (nonatomic, strong) NSMutableSet<NSString *> *names;
// Building: how far down the list the index reaches (the next page's cursor),
// and whether it reaches the end.
@property (nonatomic, copy) NSString *tailAfter;
@property (nonatomic) BOOL complete;
@property (nonatomic, strong) NSDate *oldestOnTail;              // newest post on the deepest page read
// Syncing new hides at the top.
@property (nonatomic, strong) NSDate *syncedAt;
@property (nonatomic) BOOL headSynced;                           // this sync round reached a known post
@property (nonatomic) BOOL loading;
@property (nonatomic, strong) NSDate *stalledAt;                 // last failed request; wait a minute before the next
@property (nonatomic) NSUInteger headPages;
@property (nonatomic) NSUInteger tailPages;                      // this launch
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *headNew;
@property (nonatomic, strong) NSMutableArray<ApolloShowHiddenWaiter *> *waiters;
@end

@implementation ApolloShowHiddenIndex
@end

// RDKLink objects seen this launch, by fullname (from the Hidden list or /api/info).
static NSMutableDictionary<NSString *, id> *ApolloShowHiddenLinkCache(void) {
    static NSMutableDictionary *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; });
    return cache;
}

static NSMutableDictionary<NSString *, ApolloShowHiddenIndex *> *ApolloShowHiddenIndexes(void) {
    static NSMutableDictionary *indexes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ indexes = [NSMutableDictionary dictionary]; });
    return indexes;
}

static id ApolloShowHiddenSend(id object, SEL selector) {
    return [object respondsToSelector:selector] ? ((id (*)(id, SEL))objc_msgSend)(object, selector) : nil;
}

static BOOL ApolloShowHiddenSendBool(id object, SEL selector) {
    return [object respondsToSelector:selector] ? ((BOOL (*)(id, SEL))objc_msgSend)(object, selector) : NO;
}

static NSString *ApolloShowHiddenString(id object, SEL selector) {
    id value = ApolloShowHiddenSend(object, selector);
    return [value isKindOfClass:NSString.class] ? value : nil;
}

static NSDate *ApolloShowHiddenCreated(id link) {
    id value = ApolloShowHiddenSend(link, @selector(createdUTC));
    return [value isKindOfClass:NSDate.class] ? value : nil;
}

static BOOL ApolloShowHiddenIsPinned(id link) {
    return ApolloShowHiddenSendBool(link, @selector(stickied)) || ApolloShowHiddenSendBool(link, @selector(isStickied));
}

// NO only when the link says it isn't hidden (the account unhid it since the index saw it).
static BOOL ApolloShowHiddenStillHidden(id link) {
    if ([link respondsToSelector:@selector(isHidden)]) return ApolloShowHiddenSendBool(link, @selector(isHidden));
    if ([link respondsToSelector:@selector(hidden)]) return ApolloShowHiddenSendBool(link, @selector(hidden));
    return YES;
}

static NSDictionary *ApolloShowHiddenEntryForLink(id link) {
    NSString *name = ApolloShowHiddenString(link, @selector(fullName));
    NSString *subreddit = ApolloShowHiddenString(link, @selector(subreddit));
    NSDate *created = ApolloShowHiddenCreated(link);
    if (!name || !subreddit || !created) return nil;
    return @{ @"n": name, @"s": subreddit.lowercaseString, @"c": @(created.timeIntervalSince1970) };
}

#pragma mark - Disk

static NSURL *ApolloShowHiddenIndexURL(NSString *username) {
    NSURL *caches = [[NSFileManager defaultManager] URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject;
    NSURL *folder = [caches URLByAppendingPathComponent:@"ApolloReborn/ShowHiddenPosts" isDirectory:YES];
    [[NSFileManager defaultManager] createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil error:NULL];
    return [folder URLByAppendingPathComponent:[username.lowercaseString stringByAppendingPathExtension:@"plist"]];
}

static void ApolloShowHiddenSaveIndex(ApolloShowHiddenIndex *index) {
    NSDictionary *plist = @{ @"v": @(kApolloShowHiddenIndexVersion), @"entries": [index.entries copy], @"complete": @(index.complete),
                             @"tailAfter": index.tailAfter ?: @"" };
    NSURL *url = ApolloShowHiddenIndexURL(index.username);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:plist format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
        [data writeToURL:url options:NSDataWritingAtomic error:NULL];
    });
}

static ApolloShowHiddenIndex *ApolloShowHiddenIndexFor(NSString *username) {
    NSString *key = username.lowercaseString;
    ApolloShowHiddenIndex *index = ApolloShowHiddenIndexes()[key];
    if (index) return index;
    index = [ApolloShowHiddenIndex new];
    index.username = username;
    index.entries = [NSMutableArray array];
    index.names = [NSMutableSet set];
    index.waiters = [NSMutableArray array];
    NSData *data = [NSData dataWithContentsOfURL:ApolloShowHiddenIndexURL(username)];
    NSDictionary *plist = data ? [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:NULL] : nil;
    if ([plist isKindOfClass:NSDictionary.class] && [plist[@"v"] integerValue] != kApolloShowHiddenIndexVersion) {
        ApolloLog(@"[ShowHidden] index for u/%@: saved index is from an older build, rebuilding", key);
        plist = nil;
    }
    if ([plist isKindOfClass:NSDictionary.class]) {
        for (id entry in [plist[@"entries"] isKindOfClass:NSArray.class] ? plist[@"entries"] : @[]) {
            if (![entry isKindOfClass:NSDictionary.class] || ![entry[@"n"] isKindOfClass:NSString.class]) continue;
            if ([index.names containsObject:entry[@"n"]]) continue;
            [index.entries addObject:entry];
            [index.names addObject:entry[@"n"]];
        }
        index.complete = [plist[@"complete"] boolValue];
        NSString *tail = [plist[@"tailAfter"] isKindOfClass:NSString.class] ? plist[@"tailAfter"] : nil;
        index.tailAfter = tail.length > 0 ? tail : nil;
    }
    ApolloLog(@"[ShowHidden] index for u/%@: %lu posts from disk (%@)", key, (unsigned long)index.entries.count,
              index.complete ? @"complete" : @"partial");
    ApolloShowHiddenIndexes()[key] = index;
    return index;
}

#pragma mark - Loading

static void ApolloShowHiddenLoadPage(ApolloShowHiddenIndex *index, NSString *after, ApolloShowHiddenListingCompletion completion) {
    SEL listing = @selector(listingTaskWithPath:parameters:pagination:completion:);
    id client = index.client;
    id pagination = [ApolloClassRDKPagination respondsToSelector:@selector(paginationWithLimit:)]
        ? ((id (*)(id, SEL, unsigned long long))objc_msgSend)(ApolloClassRDKPagination, @selector(paginationWithLimit:), kApolloShowHiddenPageSize)
        : nil;
    if (!pagination || ![client respondsToSelector:listing]) {
        completion(nil, nil, [NSError errorWithDomain:@"ApolloShowHidden" code:1 userInfo:nil]);
        return;
    }
    if (after.length > 0 && [pagination respondsToSelector:@selector(setAfter:)]) {
        ((void (*)(id, SEL, id))objc_msgSend)(pagination, @selector(setAfter:), after);
    }
    NSString *path = [NSString stringWithFormat:@"user/%@/hidden.json", index.username];
    ApolloShowHiddenListingCompletion onMain = ^(NSArray *items, id nextPagination, NSError *error) {
        if ([NSThread isMainThread]) completion(items, nextPagination, error);
        else dispatch_async(dispatch_get_main_queue(), ^{ completion(items, nextPagination, error); });
    };
    ((id (*)(id, SEL, id, id, id, id))objc_msgSend)(client, listing, path, @{}, pagination, onMain);
}

// Whether the index answers a page that needs the list down to `cutoff`: this
// sync round has caught up with the top, and the built part reaches far
// enough. Hide order isn't post order, but for someone who hides what they
// read the two stay close, so once a whole page was made before `cutoff` the
// pages after it are taken to hold nothing newer.
//
// Pages don't wait for the check for new hides once there is an index: Reddit
// still returns a post for a few minutes after it is hidden (show=all), and
// the check runs in the background for the next page.
static BOOL ApolloShowHiddenStalled(ApolloShowHiddenIndex *index) {
    return index.stalledAt && -[index.stalledAt timeIntervalSinceNow] < kApolloShowHiddenRetryDelay;
}

static BOOL ApolloShowHiddenIndexCovers(ApolloShowHiddenIndex *index, NSDate *cutoff) {
    // After a failed request, pages go ahead with what there is.
    if (ApolloShowHiddenStalled(index)) return YES;
    if (!index.headSynced && index.entries.count == 0) return NO;
    if (index.complete) return YES;
    if (!cutoff || !index.oldestOnTail) return NO;
    return [index.oldestOnTail compare:cutoff] == NSOrderedAscending;
}

static void ApolloShowHiddenStep(ApolloShowHiddenIndex *index);

static void ApolloShowHiddenPump(ApolloShowHiddenIndex *index) {
    NSMutableArray<ApolloShowHiddenWaiter *> *ready = [NSMutableArray array];
    for (ApolloShowHiddenWaiter *waiter in index.waiters) {
        if (ApolloShowHiddenIndexCovers(index, waiter.cutoff)) [ready addObject:waiter];
    }
    [index.waiters removeObjectsInArray:ready];
    for (ApolloShowHiddenWaiter *waiter in ready) waiter.ready();
    // Keep building the rest of a first index in the background: later pages,
    // Top and the next launch all want it.
    if (index.loading || !index.client || ApolloShowHiddenStalled(index)) return;
    if (!index.headSynced || !index.complete) ApolloShowHiddenStep(index);
}

static void ApolloShowHiddenNoteLinks(NSArray *items) {
    for (id item in items) {
        NSString *name = ApolloShowHiddenString(item, @selector(fullName));
        if (name) ApolloShowHiddenLinkCache()[name] = item;
    }
}

static void ApolloShowHiddenTrim(ApolloShowHiddenIndex *index) {
    while (index.entries.count > kApolloShowHiddenMaxEntries) {
        [index.names removeObject:index.entries.lastObject[@"n"]];
        [index.entries removeLastObject];
        index.complete = YES;
    }
}

// One request: the next page at the top (new hides) until it reaches a post
// the index has, then the next page at the bottom until the index is built.
static void ApolloShowHiddenStep(ApolloShowHiddenIndex *index) {
    index.loading = YES;
    if (!index.headSynced) {
        BOOL building = index.entries.count == 0;
        NSString *after = index.headPages == 0 ? nil : [index.headNew.lastObject objectForKey:@"n"];
        ApolloShowHiddenLoadPage(index, after, ^(NSArray *items, id nextPagination, NSError *error) {
            index.loading = NO;
            index.headPages++;
            BOOL reachedKnown = NO;
            if (!error && [items isKindOfClass:NSArray.class]) {
                ApolloShowHiddenNoteLinks(items);
                for (id item in items) {
                    NSDictionary *entry = ApolloShowHiddenEntryForLink(item);
                    if (!entry) continue;
                    if ([index.names containsObject:entry[@"n"]]) { reachedKnown = YES; break; }
                    [index.headNew addObject:entry];
                }
            }
            if (error || ![items isKindOfClass:NSArray.class]) {
                // Try again in a minute; what was found so far waits for it.
                ApolloLog(@"[ShowHidden] index for u/%@: checking for new hides failed (%@ %ld: %@)", index.username,
                          error.domain, (long)error.code, error.localizedDescription);
                index.stalledAt = [NSDate date];
                index.headPages = 0;
                [index.headNew removeAllObjects];
                ApolloShowHiddenPump(index);
                return;
            }
            NSString *next = ApolloShowHiddenString(nextPagination, @selector(after));
            BOOL listEnded = items.count == 0 || next.length == 0;
            if (building) {
                // A first build: the top pages are the index.
                NSDate *newest = nil;
                for (id item in items) {
                    NSDate *created = ApolloShowHiddenCreated(item);
                    if (created && (!newest || [created compare:newest] == NSOrderedDescending)) newest = created;
                }
                index.oldestOnTail = newest;
                index.tailAfter = next;
                index.complete = listEnded || index.headPages >= kApolloShowHiddenMaxPages;
            }
            if (reachedKnown || listEnded || index.headPages >= kApolloShowHiddenMaxPages || building) {
                NSIndexSet *front = [NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, index.headNew.count)];
                [index.entries insertObjects:index.headNew atIndexes:front];
                for (NSDictionary *entry in index.headNew) [index.names addObject:entry[@"n"]];
                ApolloLog(@"[ShowHidden] index for u/%@: %lu new hide(s) from %lu request(s), %lu posts%@", index.username,
                          (unsigned long)index.headNew.count, (unsigned long)index.headPages,
                          (unsigned long)index.entries.count, index.complete ? @", complete" : @"");
                [index.headNew removeAllObjects];
                // A first build carries on from tailAfter (ApolloShowHiddenPump).
                index.headSynced = YES;
                index.syncedAt = [NSDate date];
                ApolloShowHiddenTrim(index);
                ApolloShowHiddenSaveIndex(index);
            }
            ApolloShowHiddenPump(index);
        });
        return;
    }

    // Building further down the list.
    ApolloShowHiddenLoadPage(index, index.tailAfter, ^(NSArray *items, id nextPagination, NSError *error) {
        index.loading = NO;
        if (error || ![items isKindOfClass:NSArray.class]) {
            // Keep what was built and carry on from the same place next launch.
            ApolloLog(@"[ShowHidden] index for u/%@: building stopped at %lu posts (%@ %ld: %@)", index.username,
                      (unsigned long)index.entries.count, error.domain, (long)error.code, error.localizedDescription);
            index.stalledAt = [NSDate date];
            ApolloShowHiddenPump(index);
            return;
        }
        ApolloShowHiddenNoteLinks(items);
        NSDate *newest = nil;
        for (id item in items) {
            NSDictionary *entry = ApolloShowHiddenEntryForLink(item);
            if (!entry || [index.names containsObject:entry[@"n"]]) continue;
            [index.entries addObject:entry];
            [index.names addObject:entry[@"n"]];
            NSDate *created = ApolloShowHiddenCreated(item);
            if (created && (!newest || [created compare:newest] == NSOrderedDescending)) newest = created;
        }
        index.oldestOnTail = newest ?: index.oldestOnTail;
        index.tailAfter = ApolloShowHiddenString(nextPagination, @selector(after));
        index.tailPages++;
        // Reddit's list ends at about 1000 posts; the page count is only a backstop.
        if (index.tailAfter.length == 0 || items.count == 0 || index.tailPages >= kApolloShowHiddenMaxPages) index.complete = YES;
        ApolloLog(@"[ShowHidden] index for u/%@: built to %lu posts%@", index.username, (unsigned long)index.entries.count,
                  index.complete ? @", complete" : @"");
        ApolloShowHiddenTrim(index);
        ApolloShowHiddenSaveIndex(index);
        ApolloShowHiddenPump(index);
    });
}

// Fetches the posts named in `names` that this launch hasn't seen, 100 per
// request, all at once, at most kApolloShowHiddenMaxFetch of them (the rest
// wait for a later page). `completion` runs on main with the names Reddit was
// asked for and answered: one of those with no link is a post that is gone.
static void ApolloShowHiddenFetchThings(id client, NSArray<NSString *> *names, void (^completion)(NSSet<NSString *> *answered)) {
    NSMutableArray<NSString *> *missing = [NSMutableArray array];
    for (NSString *name in names) {
        if (!ApolloShowHiddenLinkCache()[name]) [missing addObject:name];
        if (missing.count >= kApolloShowHiddenMaxFetch) break;
    }
    SEL things = @selector(thingsByFullNames:completion:);
    NSMutableSet<NSString *> *answered = [NSMutableSet set];
    if (missing.count == 0 || ![client respondsToSelector:things]) {
        completion(answered);
        return;
    }
    dispatch_group_t group = dispatch_group_create();
    for (NSUInteger start = 0; start < missing.count; start += kApolloShowHiddenInfoBatch) {
        NSArray *batch = [missing subarrayWithRange:NSMakeRange(start, MIN(kApolloShowHiddenInfoBatch, missing.count - start))];
        dispatch_group_enter(group);
        ApolloShowHiddenThingsCompletion done = ^(NSArray *found, NSError *error) {
            void (^note)(void) = ^{
                if (!error && [found isKindOfClass:NSArray.class]) {
                    ApolloShowHiddenNoteLinks(found);
                    [answered addObjectsFromArray:batch];
                } else ApolloLog(@"[ShowHidden] /api/info for %lu post(s) failed: %@ %ld", (unsigned long)batch.count, error.domain, (long)error.code);
                dispatch_group_leave(group);
            };
            if ([NSThread isMainThread]) note(); else dispatch_async(dispatch_get_main_queue(), note);
        };
        ((id (*)(id, SEL, id, id))objc_msgSend)(client, things, batch, done);
    }
    ApolloLog(@"[ShowHidden] fetching %lu hidden post(s) by name", (unsigned long)missing.count);
    dispatch_group_notify(group, dispatch_get_main_queue(), ^{ completion(answered); });
}

void ApolloShowHiddenLinksForPage(id client, NSString *username, NSString *subreddit, NSDate *newerThan,
                                  NSDate *olderThan, NSDate *cutoff, ApolloShowHiddenLinksCompletion completion) {
    if (username.length == 0 || !client || subreddit.length == 0) {
        completion(@[]);
        return;
    }
    ApolloShowHiddenIndex *index = ApolloShowHiddenIndexFor(username);
    index.client = client;
    if (index.headSynced && (!index.syncedAt || -[index.syncedAt timeIntervalSinceNow] >= kApolloShowHiddenSyncInterval) && !index.loading) {
        index.headSynced = NO;
        index.headPages = 0;
    }
    if (!index.headNew) index.headNew = [NSMutableArray array];

    NSString *wanted = subreddit.lowercaseString;
    ApolloShowHiddenWaiter *waiter = [ApolloShowHiddenWaiter new];
    waiter.cutoff = cutoff;
    waiter.ready = ^{
        NSMutableArray<NSString *> *names = [NSMutableArray array];
        for (NSDictionary *entry in index.entries) {
            if (![entry[@"s"] isEqual:wanted]) continue;
            NSDate *created = [NSDate dateWithTimeIntervalSince1970:[entry[@"c"] doubleValue]];
            if (newerThan && [created compare:newerThan] != NSOrderedAscending) continue;
            if (olderThan && [created compare:olderThan] == NSOrderedAscending) continue;
            [names addObject:entry[@"n"]];
        }
        ApolloShowHiddenFetchThings(client, names, ^(NSSet<NSString *> *answered) {
            NSMutableArray *links = [NSMutableArray array];
            // The index only learns of new hides. A post that was unhidden
            // since shows up here as not hidden, and a deleted one doesn't
            // show up at all: drop both from the index.
            NSMutableSet<NSString *> *unhidden = [NSMutableSet set];
            for (NSString *name in names) {
                id link = ApolloShowHiddenLinkCache()[name];
                if (!link) {
                    // Asked for and not returned: deleted, or otherwise gone.
                    if ([answered containsObject:name]) [unhidden addObject:name];
                    continue;
                }
                if (ApolloShowHiddenStillHidden(link)) [links addObject:link];
                else [unhidden addObject:name];
            }
            if (unhidden.count > 0) {
                NSIndexSet *gone = [index.entries indexesOfObjectsPassingTest:^BOOL(NSDictionary *entry, NSUInteger i, BOOL *stop) {
                    return [unhidden containsObject:entry[@"n"]];
                }];
                [index.entries removeObjectsAtIndexes:gone];
                [index.names minusSet:unhidden];
                [ApolloShowHiddenLinkCache() removeObjectsForKeys:unhidden.allObjects];
                ApolloLog(@"[ShowHidden] index for u/%@: dropped %lu post(s) that are no longer hidden or are gone", index.username,
                          (unsigned long)unhidden.count);
                ApolloShowHiddenSaveIndex(index);
            }
            completion(links);
        });
    };
    [index.waiters addObject:waiter];
    ApolloShowHiddenPump(index);
}

void ApolloShowHiddenBuildIndex(id client, NSString *username) {
    if (username.length == 0 || !client) return;
    ApolloShowHiddenIndex *index = ApolloShowHiddenIndexFor(username);
    index.client = client;
    if (!index.headNew) index.headNew = [NSMutableArray array];
    if (index.complete && index.headSynced) return;
    index.stalledAt = nil;
    ApolloLog(@"[ShowHidden] index for u/%@: building ahead of time", index.username);
    // A waiter that needs the whole list keeps the build going to the end.
    ApolloShowHiddenWaiter *waiter = [ApolloShowHiddenWaiter new];
    waiter.ready = ^{};
    [index.waiters addObject:waiter];
    ApolloShowHiddenPump(index);
}

void ApolloShowHiddenForgetHiddenLinks(void) {
    // Sync new hides at the top on the next page.
    for (ApolloShowHiddenIndex *index in ApolloShowHiddenIndexes().allValues) {
        if (!index.loading) index.syncedAt = nil;
    }
}

NSDate *ApolloShowHiddenOldestUnpinned(NSArray *items) {
    NSDate *oldest = nil;
    if (![items isKindOfClass:NSArray.class]) return nil;
    for (id item in items) {
        if (ApolloShowHiddenIsPinned(item)) continue;
        NSDate *created = ApolloShowHiddenCreated(item);
        if (created && (!oldest || [created compare:oldest] == NSOrderedAscending)) oldest = created;
    }
    return oldest;
}

// The value a feed orders its posts by: score for Top, creation time otherwise.
static double ApolloShowHiddenSortKey(id link, BOOL byScore, BOOL *found) {
    if (byScore) {
        BOOL has = [link respondsToSelector:@selector(score)];
        if (found) *found = has;
        return has ? (double)((NSInteger (*)(id, SEL))objc_msgSend)(link, @selector(score)) : 0;
    }
    NSDate *created = ApolloShowHiddenCreated(link);
    if (found) *found = created != nil;
    return created.timeIntervalSince1970;
}

NSArray *ApolloShowHiddenMergePage(NSArray *items, NSArray *hiddenLinks, NSString *subreddit, BOOL byScore,
                                   NSNumber *upperOrNil, BOOL lastPage, NSNumber **lowestOut, NSUInteger *addedOut) {
    if (addedOut) *addedOut = 0;
    if (lowestOut) *lowestOut = nil;
    if (![items isKindOfClass:NSArray.class]) return items;

    NSMutableSet<NSString *> *onPage = [NSMutableSet set];
    BOOL haveLowest = NO;
    double lowest = 0;
    for (id item in items) {
        NSString *name = ApolloShowHiddenString(item, @selector(fullName));
        if (name) [onPage addObject:name];
        if (ApolloShowHiddenIsPinned(item)) continue;
        BOOL found = NO;
        double key = ApolloShowHiddenSortKey(item, byScore, &found);
        if (found && (!haveLowest || key < lowest)) { lowest = key; haveLowest = YES; }
    }
    if (lowestOut && haveLowest) *lowestOut = @(lowest);
    if (hiddenLinks.count == 0 || subreddit.length == 0) return items;
    // A page of pinned posts only: nothing to place hidden posts against.
    if (!haveLowest && !lastPage) return items;

    NSMutableArray *candidates = [NSMutableArray array];
    for (id link in hiddenLinks) {
        NSString *linkSubreddit = ApolloShowHiddenString(link, @selector(subreddit));
        if (!linkSubreddit || [linkSubreddit caseInsensitiveCompare:subreddit] != NSOrderedSame) continue;
        NSString *name = ApolloShowHiddenString(link, @selector(fullName));
        if (!name || [onPage containsObject:name]) continue;
        BOOL found = NO;
        double key = ApolloShowHiddenSortKey(link, byScore, &found);
        if (!found) continue;
        if (upperOrNil && key >= upperOrNil.doubleValue) continue;        // an earlier page's
        if (!lastPage && haveLowest && key < lowest) continue;           // a later page's
        [candidates addObject:link];
    }
    if (candidates.count == 0) return items;

    NSMutableArray *merged = [items mutableCopy];
    for (id link in candidates) {
        double key = ApolloShowHiddenSortKey(link, byScore, NULL);
        NSUInteger index = merged.count;
        for (NSUInteger i = 0; i < merged.count; i++) {
            id item = merged[i];
            if (ApolloShowHiddenIsPinned(item)) continue;
            BOOL found = NO;
            double itemKey = ApolloShowHiddenSortKey(item, byScore, &found);
            if (found && itemKey < key) {
                index = i;
                break;
            }
        }
        [merged insertObject:link atIndex:index];
    }
    if (addedOut) *addedOut = candidates.count;
    return [merged copy];
}
