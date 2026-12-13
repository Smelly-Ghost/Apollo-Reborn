// Show Hidden Posts: subreddit feeds keep the posts the account has hidden.
//
// Reddit leaves hidden posts out of every listing unless the request carries
// show=all, which turns its per-account hide rules off for that listing (the
// same rule also covers the account's "hide posts I voted on" preferences).
// Every post listing Apollo loads goes through RDKClient's listing method, first
// pages and later pages alike, so the parameter is added there, for single
// subreddits only. Home, Popular, All and multireddits keep hiding.
//
// Settings > General > Mark Read / Hiding Posts sets the default
// (ApolloShowHiddenPostsSettings.xm). A subreddit's ••• menu flips it for that
// subreddit until the app quits, or for good with Remember Per Subreddit
// (choices are kept in ApolloShowHiddenPosts.m).

#import <UIKit/UIKit.h>
#import <objc/message.h>

#import "ApolloAccountCredentials.h"
#import "ApolloActionMenu.h"
#import "ApolloActionMenuLayout.h"
#import "ApolloClasses.h"
#import "ApolloCommon.h"
#import "ApolloShowHiddenPosts.h"
#import "ApolloShowHiddenPostsMerge.h"
#import "ApolloSwiftRuntime.h"
#import "ApolloWebJSON.h"
#import "ApolloWebSessionStore.h"

// Defined in ApolloSubredditHeaders.xm: the feed's PostsType case (0 is a
// single subreddit; -1 when unreadable) and the slug it shows.
extern NSInteger ApolloPostsTypeTagFromViewController(UIViewController *viewController);
extern NSString *ApolloSubredditNameFromViewController(UIViewController *viewController);

@interface RDKClient : NSObject
@end

// Reddit ignores show=all for API-key-free accounts on every route they use.
static BOOL ApolloShowHiddenListingEnabled(NSString *subreddit) {
    if (ApolloWebJSONHasUsableSession()) return NO;
    return ApolloShowHiddenEnabledForSubreddit(subreddit, [NSUserDefaults standardUserDefaults]);
}

// The same answer for the account `client` sends a listing as. During an
// account switch an open feed reloads on the new account's client before the
// active account changes, so the request goes by its own client's user. The
// active account stands in while RedditKit hasn't set that user (early in launch).
static BOOL ApolloShowHiddenListingEnabledForClient(id client, NSString *subreddit) {
    id user = [client respondsToSelector:@selector(currentUser)] ? ((id (*)(id, SEL))objc_msgSend)(client, @selector(currentUser)) : nil;
    NSString *username = [user respondsToSelector:@selector(username)] ? ((id (*)(id, SEL))objc_msgSend)(user, @selector(username)) : nil;
    if (![username isKindOfClass:NSString.class] || username.length == 0) return ApolloShowHiddenListingEnabled(subreddit);
    if (ApolloWebSessionFor(username) != nil) return NO;
    return ApolloShowHiddenEnabledForSubreddit(subreddit, [NSUserDefaults standardUserDefaults]);
}

typedef void (^ApolloShowHiddenPageCompletion)(NSArray *items, id nextPagination, NSError *error);

// How long a page waits for the Hidden list before it shows without it.
static const double kApolloShowHiddenWaitSeconds = 8.0;

static NSString *ApolloShowHiddenClientUsername(id client) {
    id user = [client respondsToSelector:@selector(currentUser)] ? ((id (*)(id, SEL))objc_msgSend)(client, @selector(currentUser)) : nil;
    id username = [user respondsToSelector:@selector(username)] ? ((id (*)(id, SEL))objc_msgSend)(user, @selector(username)) : nil;
    return [username isKindOfClass:NSString.class] && [username length] > 0 ? username : nil;
}

// A page's oldest unpinned post date, keyed by the subreddit and the `after`
// cursor that asks for the page following it: the newer edge of that next
// page's share of the Hidden list. Main thread only.
static NSMutableDictionary<NSString *, NSDate *> *ApolloShowHiddenPageBounds(void) {
    static NSMutableDictionary *bounds;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ bounds = [NSMutableDictionary dictionary]; });
    return bounds;
}

static NSString *ApolloShowHiddenBoundKey(NSString *subreddit, NSString *after) {
    return [NSString stringWithFormat:@"%@|%@", subreddit.lowercaseString, after];
}

// ApolloListEmptyState.xm hooks the same method and sends a Random feed's
// r/random to a subreddit it picks. Keep this file after it in the Makefile:
// this hook then runs first and sees r/random, which gets no show=all.
%hook RDKClient

- (id)listingTaskWithPath:(NSString *)path parameters:(id)parameters pagination:(id)pagination completion:(id)completion {
    NSString *subreddit = ApolloShowHiddenSubredditForListingPath(path);
    if (!subreddit) return %orig;
    if (!ApolloShowHiddenListingEnabledForClient(self, subreddit)) {
        ApolloLog(@"[ShowHidden] r/%@: hidden posts not requested (path %@)", subreddit, path);
        return %orig;
    }
    NSString *username = ApolloShowHiddenClientUsername(self) ?: ApolloActiveAccountUsername();
    ApolloLog(@"[ShowHidden] r/%@: listing includes hidden posts (path %@, u/%@)", subreddit, path, username);
    if (!completion || username.length == 0) {
        return %orig(path, ApolloShowHiddenListingParameters(parameters), pagination, completion);
    }

    // Reddit drops hidden posts from listings a few minutes after the hide,
    // show=all or not, so each page also gets this subreddit's posts from the
    // account's Hidden list (ApolloShowHiddenPostsMerge.m). show=all stays: it
    // still covers the minutes right after a hide and "hide posts I voted on".
    NSString *after = [pagination respondsToSelector:@selector(after)] ? ((id (*)(id, SEL))objc_msgSend)(pagination, @selector(after)) : nil;
    if (![after isKindOfClass:NSString.class]) after = nil;
    NSDate *newerThan = after.length > 0 ? ApolloShowHiddenPageBounds()[ApolloShowHiddenBoundKey(subreddit, after)] : nil;
    if (after.length > 0 && !newerThan) {
        ApolloLog(@"[ShowHidden] r/%@: no bound for the page after %@; adding nothing to it", subreddit, after);
    }

    // Top and Controversial rank by score within a time range ("t"), so the
    // Hidden list can't stop at this page's oldest post.
    NSString *sort = [path.lastPathComponent stringByDeletingPathExtension].lowercaseString;
    BOOL rangedSort = [sort isEqualToString:@"top"] || [sort isEqualToString:@"controversial"];
    NSDate *rangeStart = nil;
    if (rangedSort) {
        id range = [parameters isKindOfClass:NSDictionary.class] ? ((NSDictionary *)parameters)[@"t"] : nil;
        if (!range && [pagination respondsToSelector:@selector(dictionaryValue)]) {
            id values = ((id (*)(id, SEL))objc_msgSend)(pagination, @selector(dictionaryValue));
            range = [values isKindOfClass:NSDictionary.class] ? values[@"t"] : nil;
        }
        NSDictionary<NSString *, NSNumber *> *seconds = @{ @"hour": @3600, @"day": @86400, @"week": @604800,
                                                           @"month": @2678400, @"year": @31622400 };
        NSNumber *span = [range isKindOfClass:NSString.class] ? seconds[[range lowercaseString]] : nil;
        rangeStart = span ? [NSDate dateWithTimeIntervalSinceNow:-span.doubleValue] : nil;
    }

    // Hooked self is __unsafe_unretained; hold the client for the page's blocks.
    id strongClient = self;
    ApolloShowHiddenPageCompletion original = completion;
    NSString *loggedSubreddit = [subreddit copy];
    ApolloShowHiddenPageCompletion passed = ^(NSArray *items, id nextPagination, NSError *error) {
        if (error || ![items isKindOfClass:NSArray.class] || (after.length > 0 && !newerThan)) {
            original(items, nextPagination, error);
            return;
        }
        id nextAfterValue = [nextPagination respondsToSelector:@selector(after)] ? ((id (*)(id, SEL))objc_msgSend)(nextPagination, @selector(after)) : nil;
        NSString *nextAfter = [nextAfterValue isKindOfClass:NSString.class] ? nextAfterValue : nil;
        BOOL lastPage = nextAfter.length == 0;

        // Wait for the Hidden list, but never hold the page up for long.
        __block BOOL delivered = NO;
        void (^deliver)(NSArray *) = ^(NSArray *hiddenLinks) {
            if (delivered) return;
            delivered = YES;
            NSDate *oldest = nil;
            NSUInteger added = 0;
            NSArray *merged = ApolloShowHiddenMergePage(items, hiddenLinks, loggedSubreddit, newerThan, lastPage, &oldest, &added);
            if (nextAfter.length > 0 && oldest) ApolloShowHiddenPageBounds()[ApolloShowHiddenBoundKey(loggedSubreddit, nextAfter)] = oldest;
            ApolloLog(@"[ShowHidden] r/%@: page of %lu posts, added %lu of %lu hidden in its range%@", loggedSubreddit,
                      (unsigned long)items.count, (unsigned long)added, (unsigned long)hiddenLinks.count, lastPage ? @", last page" : @"");
            original(merged, nextPagination, error);
        };
        // How far down the Hidden list this page needs to look (see
        // ApolloShowHiddenLinksForPage): to its oldest post, or for Top and
        // Controversial to the start of their time range, all of it for "all".
        NSDate *cutoff = lastPage ? nil : ApolloShowHiddenOldestUnpinned(items);
        if (rangedSort) cutoff = rangeStart;
        void (^start)(void) = ^{
            NSDate *olderThan = lastPage ? nil : ApolloShowHiddenOldestUnpinned(items);
            ApolloShowHiddenLinksForPage(strongClient, username, loggedSubreddit, newerThan, olderThan, cutoff, deliver);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kApolloShowHiddenWaitSeconds * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (!delivered) ApolloLog(@"[ShowHidden] r/%@: Hidden list still loading, showing the page without it", loggedSubreddit);
                deliver(@[]);
            });
        };
        if ([NSThread isMainThread]) start(); else dispatch_async(dispatch_get_main_queue(), start);
    };
    return %orig(path, ApolloShowHiddenListingParameters(parameters), pagination, passed);
}

%end

void ApolloShowHiddenBuildIndexIfEnabled(void) {
    if (!ApolloShowHiddenShowsInSubreddits() || ApolloWebJSONHasUsableSession()) return;
    NSString *username = ApolloActiveAccountUsername();
    id client = [ApolloClassRDKClient respondsToSelector:@selector(sharedClient)]
        ? ((id (*)(id, SEL))objc_msgSend)(ApolloClassRDKClient, @selector(sharedClient)) : nil;
    if (username.length == 0 || !client) return;
    ApolloShowHiddenBuildIndex(client, username);
}

#pragma mark - ••• menu

// The subreddit a feed's ••• sheet belongs to, when it is a single subreddit
// and an account with an API key is signed in. Nil otherwise: signed out,
// nothing is hidden, and API-key-free accounts can't use show=all.
static NSString *ApolloShowHiddenMenuSubreddit(id actionController) {
    if (![ApolloActionMenuContextForController(actionController) isEqualToString:ApolloActionMenuContextFeed]) return nil;
    if (ApolloActiveAccountUsername().length == 0 || ApolloWebJSONHasUsableSession()) return nil;
    UIViewController *feed = ApolloActionMenuOwnerForController(actionController);
    // A Random feed names the community it shows, but loads r/random, which
    // the request hook leaves alone.
    if (ApolloPostsTypeTagFromViewController(feed) != 0) return nil;
    NSString *name = ApolloSubredditNameFromViewController(feed);
    // Same exclusions as the request hook (Popular and All are subreddit-typed feeds).
    return name.length > 0 ? ApolloShowHiddenSubredditForListingPath([@"r/" stringByAppendingString:name]) : nil;
}

static void ApolloShowHiddenMenuToggle(id actionController) {
    NSString *subreddit = ApolloShowHiddenMenuSubreddit(actionController);
    UIViewController *feed = ApolloActionMenuOwnerForController(actionController);
    if (!subreddit || !feed) return;

    BOOL show = !ApolloShowHiddenListingEnabled(subreddit);
    ApolloShowHiddenSetChoiceForSubreddit(subreddit, show, [NSUserDefaults standardUserDefaults]);
    // Turning it on checks the Hidden list for hides since the last check.
    if (show) ApolloShowHiddenForgetHiddenLinks();
    ApolloLog(@"[ShowHidden] r/%@: hidden posts %@ from the ••• menu%@", subreddit, show ? @"shown" : @"hidden",
              ApolloShowHiddenRemembersChoices() ? @" (saved)" : @"");

    SEL refresh = @selector(refreshControlActivatedWithSender:);
    if ([feed respondsToSelector:refresh]) {
        ((void (*)(id, SEL, id))objc_msgSend)(feed, refresh, ApolloReadObjectIvar(feed, "refreshControl"));
    }
}

%ctor {
    %init;

    // With the setting on, build the Hidden list index once Apollo has settled,
    // so the first subreddit page doesn't wait for it.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        ApolloShowHiddenBuildIndexIfEnabled();
    });

    ApolloActionMenuSpec *spec = [ApolloActionMenuSpec new];
    spec.identifier = @"ShowHiddenPosts";
    spec.legacyDismissesSheet = YES;
    spec.matches = ^BOOL(id actionController, NSString *menuTitle) {
        (void)menuTitle;
        return ApolloShowHiddenMenuSubreddit(actionController) != nil;
    };
    spec.title = ^NSString *(id actionController, UITableViewCell *donor) {
        (void)donor;
        return ApolloShowHiddenListingEnabled(ApolloShowHiddenMenuSubreddit(actionController))
            ? @"Stop Showing Hidden Posts" : @"Show Hidden Posts";
    };
    spec.image = ^UIImage *(id actionController, UITableViewCell *donor) {
        (void)donor;
        NSString *symbol = ApolloShowHiddenListingEnabled(ApolloShowHiddenMenuSubreddit(actionController))
            ? @"eye.slash" : @"eye";
        return ApolloActionMenuSymbolIcon(symbol) ?: [UIImage systemImageNamed:symbol];
    };
    spec.perform = ^(id actionController) {
        ApolloShowHiddenMenuToggle(actionController);
    };
    ApolloActionMenuRegister(spec);
}
