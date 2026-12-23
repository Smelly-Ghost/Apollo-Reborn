// Feed post titles: give a flair or NSFW/spoiler tag that wraps under the
// title the width it needs.
//
// Apollo's feed title (Apollo.PostTitleNode) is laid out by hand, not with a
// layout spec. Its title text comes first, then its tags (url, flair, NSFW,
// spoiler) flow after it like words: a tag goes on the current line when it
// fits in what is left of it (4pt gap), else on a new line below (3pt gap).
//
// -calculateSizeThatFits: runs that flow to size the node, but it only widens
// the reported width for a tag that stays on a line it shares; a tag that
// wraps onto a line of its own never adds to the width. So the node reports
// the width of its title text alone. -layout then measures every tag against
// the node's bounds width, which the cell's stack set from that reported
// width, and squeezes each one to it:
//
//   "Art" + a long flair + NSFW  ->  the node is "Art" wide, the flair
//   truncates to "t..", and the NSFW pill (a PostContentAdvisoryNode whose
//   flair stack uses flexWrap) wraps letter by letter, N/S/F/W, down over the
//   author and stats row below.
//
// Shorter titles show it too: a wrapped flair truncates at the title's width
// ("Rule fossil" / "I am sp..."), though there was room for all of it. The
// comments header uses a different layout and is not affected.
//
// The fix is at that source: after the stock size, measure each placed tag
// just as Apollo's layout does. When one is wider than the stock width (so it
// wrapped and the stock width left it out), report the full constrained
// width. -calculateSizeThatFits: decides which tags fit on which line against
// that same width, so -layout, given it as its bounds, makes the same line
// breaks and fills the height that was measured. (Widening only to the widest
// tag would not: a NSFW pill that fit beside a wrapped flair in the measure
// could then wrap again in -layout and overlap the row below.) Long tags then
// truncate at the full available width, and NSFW/spoiler tags keep their
// natural width. Titles whose tags all fit in the stock width keep it.

#import <objc/message.h>
#import <objc/runtime.h>
#import "ApolloCommon.h"
#import "ApolloTextureDecls.h"

static Ivar sApolloPostTitleTagIvars[4];
static NSUInteger sApolloPostTitleTagIvarCount = 0;

// The tag's width as Apollo's own layout measures it: unconstrained height,
// at most the title node's width.
static CGFloat ApolloPostTitleTagWidth(id tag, CGFloat maxWidth) {
    if (!tag || ![tag respondsToSelector:@selector(calculateLayoutThatFits:)]) return 0.0;
    struct ApolloTextureSizeRange range = { CGSizeZero, CGSizeMake(maxWidth, DBL_MAX) };
    id layout = ((id (*)(id, SEL, struct ApolloTextureSizeRange))objc_msgSend)(tag, @selector(calculateLayoutThatFits:), range);
    if (!layout || ![layout respondsToSelector:@selector(size)]) return 0.0;
    CGSize size = ((CGSize (*)(id, SEL))objc_msgSend)(layout, @selector(size));
    return isfinite(size.width) && size.width > 0.0 ? MIN(ceil(size.width), maxWidth) : 0.0;
}

%hook _TtC6Apollo13PostTitleNode

- (CGSize)calculateSizeThatFits:(CGSize)constrainedSize {
    CGSize size = %orig;
    CGFloat maxWidth = constrainedSize.width;
    // Already as wide as it can be, or nothing sane to compare against.
    if (!isfinite(maxWidth) || maxWidth <= 0.0 || size.width >= maxWidth - 0.5) return size;

    for (NSUInteger i = 0; i < sApolloPostTitleTagIvarCount; i++) {
        id tag = object_getIvar(self, sApolloPostTitleTagIvars[i]);
        // Only tags Apollo actually placed in this title.
        if (!tag || ![tag respondsToSelector:@selector(supernode)] ||
            ((id (*)(id, SEL))objc_msgSend)(tag, @selector(supernode)) != self) continue;
        CGFloat tagWidth = ApolloPostTitleTagWidth(tag, maxWidth);
        if (tagWidth > size.width + 0.5) {
            ApolloLog(@"[PostTitleTags] %s %@ %.1f wider than title %.1f; width -> %.1f",
                      ivar_getName(sApolloPostTitleTagIvars[i]), NSStringFromClass([tag class]),
                      tagWidth, size.width, maxWidth);
            size.width = maxWidth;
            break;
        }
    }
    return size;
}

%end

%ctor {
    Class titleClass = objc_getClass("_TtC6Apollo13PostTitleNode");
    if (!titleClass) {
        ApolloLog(@"[PostTitleTags] PostTitleNode missing; hook not installed");
        return;
    }
    static const char *const names[] = { "urlNode", "flairNode", "nsfwNode", "spoilerNode" };
    for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); i++) {
        Ivar ivar = class_getInstanceVariable(titleClass, names[i]);
        if (ivar) sApolloPostTitleTagIvars[sApolloPostTitleTagIvarCount++] = ivar;
    }
    if (!sApolloPostTitleTagIvarCount) {
        ApolloLog(@"[PostTitleTags] PostTitleNode tag ivars missing; hook not installed");
        return;
    }
    %init;
    ApolloLog(@"[PostTitleTags] PostTitleNode wrapped-tag width hook installed (%lu tags)",
              (unsigned long)sApolloPostTitleTagIvarCount);
}
