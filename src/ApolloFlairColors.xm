// ApolloFlairColors.xm
//
// Colors post (link) flairs and user/author flairs with the colors each
// subreddit assigns on Reddit (filled pill background + matching text color),
// instead of Apollo's default flat grey styling.
//
// Why this is non-trivial: Apollo's Mantle data models (RDKLink / RDKComment /
// RDKFlair) DROP Reddit's flair color fields during JSON deserialization — they
// only keep the flair text / richtext, never link_flair_background_color,
// link_flair_text_color, author_flair_background_color or author_flair_text_color.
// So we cannot simply read a property at render time; we have to recover the
// colors from the raw JSON as Mantle ingests it, carry them to the RDKFlair
// objects, then apply them when Apollo's Swift FlairNode renders.
//
// Pipeline:
//   1. Hook -[MTLJSONAdapter modelFromJSONDictionary:error:] (the universal
//      Mantle deserialization entry point, used for both top-level and nested
//      models). When the produced model is an RDKLink / RDKComment, read the
//      four color keys from the JSON dict and (a) attach parsed UIColors onto
//      every RDKFlair instance in the model's flair arrays via associated
//      objects, and (b) record a per-POST color record (link flair + author
//      flair colors and their texts) keyed by the model's fullname.
//   2. Hook _TtC6Apollo9FlairNode (Swift) didLoad / didEnterPreloadState. Read
//      the node's `flairs` (Swift Array<RDKFlair>) and `contentNodes`
//      (Swift Array<ASDisplayNode>) ivars, look up the recovered colors, and —
//      only when the toggle is on — paint the pill background + corner radius
//      and rewrite each text node's foreground color.
//
// Finding the colors for a FlairNode: the RDKFlair objects Apollo renders are
// almost never the instances the JSON produced (device logs: 6 of ~880 flairs),
// so the per-instance annotation alone is not enough. The node walks up its
// supernodes to the cell that owns it (an ivar `link` -> RDKLink or `comment`
// -> RDKComment), looks up that post/comment's record, and picks the link or
// author half by matching the flair's text. It used to fall back to a cache
// keyed only by flair TEXT (shared across every post, so a subreddit that colors
// the same flair differently per post showed the wrong shade) and then to a
// color generated from a hash of the text (so flairs Reddit leaves uncolored,
// ~95% of user flairs, got made-up colors). Both fallbacks are gone.
//
// Gated behind sEnableFlairColors (General settings → "Color Flairs", default
// off). When off, or when Reddit sent no color for that flair, Apollo's default
// styling is left untouched.

#import "ApolloCommon.h"
#import "ApolloHolidayEffects.h"
#import "ApolloState.h"
#import "ApolloSwiftRuntime.h"
#import "ApolloOwnCommentFlair.h"
#import "UserDefaultConstants.h"
#import <math.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import "ApolloClasses.h"

// ASSizeRange is { CGSize min; CGSize max; }. Match the class-dumped
// layoutSpecThatFits: ABI used elsewhere in the tweak.
struct CDStruct_90e057aa { CGSize min; CGSize max; };

// Binary-compatible subset of Texture's ASDimension. We define it locally to
// avoid pulling Texture headers into the tweak build.
typedef NS_ENUM(NSInteger, ApolloFlairASDimensionUnit) {
    ApolloFlairASDimensionUnitAuto = 0,
    ApolloFlairASDimensionUnitPoints = 1,
    ApolloFlairASDimensionUnitFraction = 2,
};

typedef struct {
    ApolloFlairASDimensionUnit unit;
    CGFloat value;
} ApolloFlairASDimension;

#pragma mark - Associated object keys

// Attached to each RDKFlair instance that we recovered colors for.
static char kApolloFlairBackgroundColorKey;
static char kApolloFlairTextColorKey;
// Attached to each flair content TEXT node we've recolored, holding the target
// UIColor foreground. The global ASTextNode/ASTextNode2 setAttributedText: hook
// reads this so it can re-impose our color any time Apollo overwrites the text
// (app foreground re-theme, vote/score refresh, edit, etc.) regardless of
// Texture interface-state timing. nil for every non-flair text node, so the
// hook is a strict no-op for the rest of the app.
static char kApolloFlairTextNodeForegroundKey;
// Attached to a FlairNode the first time we successfully resolve its colors,
// memoizing the exact background + text color. Every later reapply (app
// foreground, re-display) reuses these instead of re-resolving, so a flair
// keeps the color it first got even if its cell is torn down and rebuilt.
static char kApolloFlairNodeResolvedBackgroundKey;
static char kApolloFlairNodeResolvedTextKey;
// Guards the re-tag/recolor pass inside the setBackgroundColor: chokepoint so a
// nested background/text write can't re-enter it.
static char kApolloFlairReentrancyKey;

#pragma mark - Per-post color records

// What one post/comment's JSON said about its flairs. Colors are nil when
// Reddit sent none ("", "transparent", missing). Texts are normalized
// (trimmed, lowercased) and used only to tell the link flair from the author
// flair on a post cell, which can show both.
@interface ApolloFlairColorRecord : NSObject
@property (nonatomic, strong) UIColor *linkBackground;
@property (nonatomic, strong) UIColor *linkText;
@property (nonatomic, strong) UIColor *authorBackground;
@property (nonatomic, strong) UIColor *authorText;
@property (nonatomic, copy) NSSet<NSString *> *linkTexts;
@property (nonatomic, copy) NSSet<NSString *> *authorTexts;
@property (nonatomic, assign) BOOL hasLinkFlair;
@property (nonatomic, assign) BOOL hasAuthorFlair;
@end

@implementation ApolloFlairColorRecord
@end

// Keyed by fullname ("t3_abc" / "t1_def"). Apollo hands cells model instances
// that are not always the ones Mantle built (copies, refreshed listings), so
// the record is found by fullname rather than by object identity. Each fetch
// of a post overwrites its record, so a mod recoloring a flair takes effect on
// the next load.
static NSCache<NSString *, ApolloFlairColorRecord *> *sApolloFlairRecords;
static char kApolloFlairModelRecordKey;

static NSString *ApolloFlairNormalizedText(NSString *text) {
    if (![text isKindOfClass:[NSString class]]) return nil;
    // Reddit's JSON can carry HTML-escaped flair text; RDKFlair holds it decoded.
    if ([text rangeOfString:@"&"].location != NSNotFound) {
        text = [[[text stringByReplacingOccurrencesOfString:@"&lt;" withString:@"<"]
                       stringByReplacingOccurrencesOfString:@"&gt;" withString:@">"]
                       stringByReplacingOccurrencesOfString:@"&amp;" withString:@"&"];
    }
    NSString *trimmed = [[text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString];
    return trimmed.length > 0 ? trimmed : nil;
}

#pragma mark - Color parsing

// Reddit flair background colors arrive as "#rrggbb" (occasionally "#rrggbbaa"),
// or as "transparent" / "" when the subreddit hasn't set one.
static UIColor *ApolloFlairColorFromHex(id value) {
    if (![value isKindOfClass:[NSString class]]) return nil;
    NSString *hex = [(NSString *)value stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (hex.length == 0) return nil;
    if ([hex.lowercaseString isEqualToString:@"transparent"]) return nil;
    if ([hex hasPrefix:@"#"]) hex = [hex substringFromIndex:1];
    if (hex.length != 6 && hex.length != 8) return nil;

    unsigned int raw = 0;
    if (![[NSScanner scannerWithString:hex] scanHexInt:&raw]) return nil;

    CGFloat r, g, b, a;
    if (hex.length == 8) {
        r = ((raw >> 24) & 0xFF) / 255.0;
        g = ((raw >> 16) & 0xFF) / 255.0;
        b = ((raw >> 8) & 0xFF) / 255.0;
        a = (raw & 0xFF) / 255.0;
    } else {
        r = ((raw >> 16) & 0xFF) / 255.0;
        g = ((raw >> 8) & 0xFF) / 255.0;
        b = (raw & 0xFF) / 255.0;
        a = 1.0;
    }
    return [UIColor colorWithRed:r green:g blue:b alpha:a];
}

// Reddit specifies flair text color as the enum "light" (white text) or "dark"
// (near-black text). Default to white, which reads well on the saturated
// backgrounds subreddits typically use.
static UIColor *ApolloFlairTextColorForMode(id mode) {
    if ([mode isKindOfClass:[NSString class]] && [[(NSString *)mode lowercaseString] isEqualToString:@"dark"]) {
        return [UIColor colorWithRed:0.10 green:0.10 blue:0.11 alpha:1.0];
    }
    return [UIColor whiteColor];
}

#pragma mark - Runtime helpers

static id ApolloFlairPerformObject(id target, SEL selector) {
    if (!target || !selector || ![target respondsToSelector:selector]) return nil;
    @try {
        return ((id (*)(id, SEL))objc_msgSend)(target, selector);
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

static NSArray *ApolloFlairArrayProperty(id model, SEL selector) {
    id value = ApolloFlairPerformObject(model, selector);
    return [value isKindOfClass:[NSArray class]] ? (NSArray *)value : nil;
}

static NSString *ApolloFlairStringProperty(id model, SEL selector) {
    id value = ApolloFlairPerformObject(model, selector);
    return [value isKindOfClass:[NSString class]] ? (NSString *)value : nil;
}

static NSString *ApolloFlairText(id flair) {
    return ApolloFlairStringProperty(flair, @selector(text));
}

// Reads a Swift `Array<ObjCClass>` stored as an ivar. The ivar holds a single
// pointer to the array's backing storage; for class-element arrays that storage
// object is a subclass of NSArray (toll-free bridged), so we can use it directly
// once we confirm it answers as an NSArray.
static NSArray *ApolloFlairSwiftArrayIvar(id node, const char *name) {
    @try {
        id object = ApolloReadObjectIvar(node, name);
        if ([object isKindOfClass:[NSArray class]]) return object;
    } @catch (__unused NSException *exception) {
    }
    return nil;
}

#pragma mark - Recovery (Mantle deserialization)

static void ApolloFlairAnnotate(NSArray *flairs, UIColor *background, UIColor *textColor) {
    if (![flairs isKindOfClass:[NSArray class]] || !background) return;
    for (id flair in flairs) {
        objc_setAssociatedObject(flair, &kApolloFlairBackgroundColorKey, background, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(flair, &kApolloFlairTextColorKey, textColor, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

// Reddit sometimes nests the link/comment fields under a "data" sub-dictionary
// (the t3 / t1 "thing" wrapper). Pick whichever dict actually carries the flair
// keys so recovery works regardless of which layer Mantle handed us.
static BOOL ApolloFlairHasFlairKeys(NSDictionary *d) {
    return d[@"link_flair_background_color"] || d[@"author_flair_background_color"] ||
           d[@"link_flair_text"] || d[@"link_flair_richtext"] ||
           d[@"author_flair_text"] || d[@"author_flair_richtext"];
}

static NSDictionary *ApolloFlairFlairSource(NSDictionary *json) {
    if (![json isKindOfClass:[NSDictionary class]]) return nil;
    if (ApolloFlairHasFlairKeys(json)) return json;
    id data = json[@"data"];
    if ([data isKindOfClass:[NSDictionary class]] && ApolloFlairHasFlairKeys(data)) return data;
    return json;
}

// Text of a Reddit richtext array: the "t" of every text element, joined.
// Emoji elements carry no text, which matches RDKFlair.text being nil for them.
static NSString *ApolloFlairRichtextText(id richtext) {
    if (![richtext isKindOfClass:[NSArray class]]) return nil;
    NSMutableString *out = [NSMutableString string];
    for (id element in (NSArray *)richtext) {
        if (![element isKindOfClass:[NSDictionary class]]) continue;
        id t = ((NSDictionary *)element)[@"t"];
        if ([t isKindOfClass:[NSString class]]) [out appendString:t];
    }
    return out;
}

static NSSet<NSString *> *ApolloFlairTextSet(NSArray *candidates) {
    NSMutableSet *set = [NSMutableSet set];
    for (id candidate in candidates) {
        NSString *key = ApolloFlairNormalizedText(candidate);
        if (key) [set addObject:key];
    }
    return set;
}

static NSString *ApolloFlairFullName(NSDictionary *json, BOOL isLink) {
    id name = json[@"name"];
    if ([name isKindOfClass:[NSString class]] && [(NSString *)name length] > 0) return name;
    id identifier = json[@"id"];
    if ([identifier isKindOfClass:[NSString class]] && [(NSString *)identifier length] > 0)
        return [(isLink ? @"t3_" : @"t1_") stringByAppendingString:identifier];
    return nil;
}

// Fullname of a rendered model, for the record lookup.
static NSString *ApolloFlairModelFullName(id model, BOOL isLink) {
    NSString *fullName = ApolloFlairStringProperty(model, @selector(fullName));
    if (fullName.length > 0) return fullName;
    NSString *identifier = ApolloFlairStringProperty(model, @selector(identifier));
    if (identifier.length > 0) return [(isLink ? @"t3_" : @"t1_") stringByAppendingString:identifier];
    return nil;
}

static void ApolloFlairRecoverColors(id model, NSDictionary *rawJson, BOOL isLink) {
    NSDictionary *json = ApolloFlairFlairSource(rawJson);
    if (![json isKindOfClass:[NSDictionary class]]) return;

    ApolloFlairColorRecord *record = [ApolloFlairColorRecord new];

    if (isLink) {
        UIColor *linkBG = ApolloFlairColorFromHex(json[@"link_flair_background_color"]);
        UIColor *linkText = linkBG ? ApolloFlairTextColorForMode(json[@"link_flair_text_color"]) : nil;
        record.linkBackground = linkBG;
        record.linkText = linkText;
        record.linkTexts = ApolloFlairTextSet(@[ json[@"link_flair_text"] ?: [NSNull null],
                                                ApolloFlairRichtextText(json[@"link_flair_richtext"]) ?: [NSNull null] ]);
        record.hasLinkFlair = record.linkTexts.count > 0 ||
                              ([json[@"link_flair_richtext"] isKindOfClass:[NSArray class]] && [json[@"link_flair_richtext"] count] > 0);
        if (linkBG) {
            ApolloFlairAnnotate(ApolloFlairArrayProperty(model, @selector(linkFlair)), linkBG, linkText);
            ApolloFlairAnnotate(ApolloFlairArrayProperty(model, @selector(linkFlairRichText)), linkBG, linkText);
        }
    }

    UIColor *authorBG = ApolloFlairColorFromHex(json[@"author_flair_background_color"]);
    UIColor *authorText = authorBG ? ApolloFlairTextColorForMode(json[@"author_flair_text_color"]) : nil;
    record.authorBackground = authorBG;
    record.authorText = authorText;
    record.authorTexts = ApolloFlairTextSet(@[ json[@"author_flair_text"] ?: [NSNull null],
                                              ApolloFlairRichtextText(json[@"author_flair_richtext"]) ?: [NSNull null] ]);
    record.hasAuthorFlair = record.authorTexts.count > 0 ||
                            ([json[@"author_flair_richtext"] isKindOfClass:[NSArray class]] && [json[@"author_flair_richtext"] count] > 0);
    if (authorBG) {
        ApolloFlairAnnotate(ApolloFlairArrayProperty(model, @selector(authorFlair)), authorBG, authorText);
        ApolloFlairAnnotate(ApolloFlairArrayProperty(model, @selector(authorFlairRichtext)), authorBG, authorText);
    }

    if (!record.hasLinkFlair && !record.hasAuthorFlair) return;
    objc_setAssociatedObject(model, &kApolloFlairModelRecordKey, record, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSString *fullName = ApolloFlairFullName(json, isLink);
    if (fullName) [sApolloFlairRecords setObject:record forKey:fullName];
}

#pragma mark - Application (FlairNode render)

// The post or comment that owns a FlairNode: the first supernode carrying a
// `link` (RDKLink) or `comment` (RDKComment) ivar — the feed/comment cell
// nodes and the comments-view post header all do. nil when the node is not in
// a cell yet (no supernode) or sits somewhere without a model.
static id ApolloFlairOwnerModel(id node, BOOL *outIsLink) {
    id current = node;
    for (NSUInteger depth = 0; current && depth < 16; depth++) {
        // Only cell nodes: a `link` ivar elsewhere (e.g. a link button) can be a
        // Swift value (URL/String), which is not an object to message.
        if (![NSStringFromClass(object_getClass(current)) hasSuffix:@"CellNode"]) {
            current = ApolloFlairPerformObject(current, @selector(supernode));
            continue;
        }
        Class linkClass = ApolloClassRDKLink;
        Class commentClass = ApolloClassRDKComment;
        // Comment first: a comment cell may also hold its parent post in a
        // `link` ivar, and a comment's author flair must use the comment's record.
        id comment = ApolloObjectIvar(current, "comment");
        if (commentClass && [comment isKindOfClass:commentClass]) {
            if (outIsLink) *outIsLink = NO;
            return comment;
        }
        id link = ApolloObjectIvar(current, "link");
        if (linkClass && [link isKindOfClass:linkClass]) {
            if (outIsLink) *outIsLink = YES;
            return link;
        }
        current = ApolloFlairPerformObject(current, @selector(supernode));
    }
    return nil;
}

// Normalized text of the flair pieces a FlairNode renders (RDKFlair.text of
// each piece, joined), to match against the record's link/author texts.
static NSString *ApolloFlairNodeText(NSArray *flairs) {
    NSMutableString *out = [NSMutableString string];
    for (id flair in flairs) {
        NSString *text = ApolloFlairText(flair);
        if (text) [out appendString:text];
    }
    return ApolloFlairNormalizedText(out);
}

typedef NS_ENUM(NSInteger, ApolloFlairResolution) {
    ApolloFlairResolutionUnknown = 0, // can't tell yet (no owner/record): try again later
    ApolloFlairResolutionNoColor,     // Reddit sent no color: leave Apollo's styling
    ApolloFlairResolutionColor,
};

// Resolve the colors Reddit assigned to the flair this FlairNode renders.
static ApolloFlairResolution ApolloFlairResolveColors(id node, NSArray *flairs, UIColor **outBackground, UIColor **outTextColor) {
    if (![flairs isKindOfClass:[NSArray class]] || flairs.count == 0) return ApolloFlairResolutionUnknown;

    // 1. The owning post/comment's record.
    BOOL ownerIsLink = NO;
    id owner = ApolloFlairOwnerModel(node, &ownerIsLink);
    ApolloFlairColorRecord *record = nil;
    if (owner) {
        record = objc_getAssociatedObject(owner, &kApolloFlairModelRecordKey);
        if (!record) {
            NSString *fullName = ApolloFlairModelFullName(owner, ownerIsLink);
            if (fullName) record = [sApolloFlairRecords objectForKey:fullName];
        }
    }
    if (record) {
        NSString *text = ApolloFlairNodeText(flairs);
        BOOL matchesLink = record.hasLinkFlair && text && [record.linkTexts containsObject:text];
        BOOL matchesAuthor = record.hasAuthorFlair && text && [record.authorTexts containsObject:text];
        BOOL isLinkFlair;
        if (matchesLink != matchesAuthor) {
            isLinkFlair = matchesLink;
        } else if (record.hasLinkFlair != record.hasAuthorFlair) {
            // Text didn't decide (emoji-only, or same text on both): only one
            // kind of flair exists on this model.
            isLinkFlair = record.hasLinkFlair;
        } else if (matchesLink && matchesAuthor &&
                   [record.linkBackground isEqual:record.authorBackground] &&
                   [record.linkText isEqual:record.authorText]) {
            isLinkFlair = YES; // same text and same colors: either half is right
        } else {
            ApolloLog(@"[FlairColors] Can't tell link from author flair (owner %@, text length %lu)",
                      ownerIsLink ? @"post" : @"comment", (unsigned long)text.length);
            return ApolloFlairResolutionUnknown;
        }
        UIColor *background = isLinkFlair ? record.linkBackground : record.authorBackground;
        if (!background) return ApolloFlairResolutionNoColor;
        if (outBackground) *outBackground = background;
        if (outTextColor) *outTextColor = isLinkFlair ? record.linkText : record.authorText;
        return ApolloFlairResolutionColor;
    }

    // 2. No owner/record: the exact RDKFlair instance from JSON, when Apollo
    // renders that instance itself (its own colors, never another post's).
    for (id flair in flairs) {
        UIColor *background = objc_getAssociatedObject(flair, &kApolloFlairBackgroundColorKey);
        if (background) {
            if (outBackground) *outBackground = background;
            if (outTextColor) *outTextColor = objc_getAssociatedObject(flair, &kApolloFlairTextColorKey);
            return ApolloFlairResolutionColor;
        }
    }
    return ApolloFlairResolutionUnknown;
}

static void ApolloFlairSetBackground(id node, UIColor *background) {
    ((void (*)(id, SEL, id))objc_msgSend)(node, @selector(setBackgroundColor:), background);
    ((void (*)(id, SEL, double))objc_msgSend)(node, @selector(setCornerRadius:), 4.0);
    // A holly sprig (Holiday > Holly Flairs) hangs over the corner; the corner
    // radius still rounds the fill without clipping.
    ((void (*)(id, SEL, BOOL))objc_msgSend)(node, @selector(setClipsToBounds:), !ApolloHolidayHollyKeepsFlairUnclipped(node));
}

static CGFloat ApolloFlairMaxTextHeight(NSArray *contentNodes) {
    if (![contentNodes isKindOfClass:[NSArray class]]) return 0.0;

    CGFloat maxHeight = 0.0;
    for (id contentNode in contentNodes) {
        id attributed = ApolloFlairPerformObject(contentNode, @selector(attributedText));
        if (![attributed isKindOfClass:[NSAttributedString class]] || [(NSAttributedString *)attributed length] == 0) continue;

        NSAttributedString *text = (NSAttributedString *)attributed;
        __block CGFloat maxLineHeight = 0.0;
        [text enumerateAttribute:NSFontAttributeName
                         inRange:NSMakeRange(0, text.length)
                         options:0
                      usingBlock:^(id value, __unused NSRange range, __unused BOOL *stop) {
            if ([value isKindOfClass:[UIFont class]]) {
                maxLineHeight = MAX(maxLineHeight, [(UIFont *)value lineHeight]);
            }
        }];

        CGRect bounds = [text boundingRectWithSize:CGSizeMake(CGFLOAT_MAX, CGFLOAT_MAX)
                                          options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading
                                          context:nil];
        maxHeight = MAX(maxHeight, ceil(MAX(maxLineHeight, bounds.size.height)));
    }
    return maxHeight;
}

static void ApolloFlairSetLayoutMaxHeight(id layoutElement, CGFloat height) {
    if (!layoutElement || !isfinite(height) || height <= 0.0) return;
    id style = ApolloFlairPerformObject(layoutElement, @selector(style));
    if (!style || ![style respondsToSelector:@selector(setMaxHeight:)]) return;

    ApolloFlairASDimension dimension = { ApolloFlairASDimensionUnitPoints, height };
    ((void (*)(id, SEL, ApolloFlairASDimension))objc_msgSend)(style, @selector(setMaxHeight:), dimension);
}

static void ApolloFlairFixMaxHeight(id node, id layoutSpec) {
    // FlairNode's layout (sub_10056fd54) only caps maxHeight (16pt) for the
    // non-alert stack; alert flairs get setFlexWrap:YES and no cap at all.
    // Swift ivars have an EMPTY ObjC type encoding, so read the Bool byte directly.
    if (ApolloReadBoolIvar(node, "isForAlert", NO)) return;

    NSArray *contentNodes = ApolloFlairSwiftArrayIvar(node, "contentNodes");
    CGFloat textHeight = ApolloFlairMaxTextHeight(contentNodes);
    if (textHeight <= 0.0) return;

    CGFloat nativeMaxHeight = 16.0;
    CGFloat desiredMaxHeight = MAX(nativeMaxHeight, ceil(textHeight + 2.0));
    if (desiredMaxHeight <= nativeMaxHeight + 0.5) return;

    id innerStack = ApolloFlairPerformObject(layoutSpec, @selector(child));
    ApolloFlairSetLayoutMaxHeight(innerStack ?: layoutSpec, desiredMaxHeight);
}

static void ApolloFlairRecolorTextNodes(NSArray *contentNodes, UIColor *textColor) {
    if (![contentNodes isKindOfClass:[NSArray class]]) return;
    UIColor *foreground = textColor ?: [UIColor whiteColor];

    for (id contentNode in contentNodes) {
        // Recolor text runs (leave emoji/image attachments alone).
        if ([contentNode respondsToSelector:@selector(attributedText)] &&
            [contentNode respondsToSelector:@selector(setAttributedText:)]) {
            // Tag the node with our target foreground so the global
            // setAttributedText: chokepoint can re-impose it whenever Apollo
            // rewrites the text later (e.g. on app foreground).
            objc_setAssociatedObject(contentNode, &kApolloFlairTextNodeForegroundKey, foreground, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            id attributed = ApolloFlairPerformObject(contentNode, @selector(attributedText));
            if ([attributed isKindOfClass:[NSAttributedString class]] && [(NSAttributedString *)attributed length] > 0) {
                // Idempotency guard: if the first character already carries our
                // target foreground color, the text is already recolored. This
                // lets us safely re-run on every display-state re-entry (e.g.
                // returning from background) without churning setAttributedText:.
                UIColor *existing = [(NSAttributedString *)attributed attribute:NSForegroundColorAttributeName
                                                                       atIndex:0
                                                                effectiveRange:NULL];
                if ([existing isEqual:foreground]) continue;
                NSMutableAttributedString *recolored = [(NSAttributedString *)attributed mutableCopy];
                [recolored addAttribute:NSForegroundColorAttributeName value:foreground range:NSMakeRange(0, recolored.length)];
                ((void (*)(id, SEL, id))objc_msgSend)(contentNode, @selector(setAttributedText:), recolored);
            }
            continue;
        }
        // A bare ASDisplayNode (not a text or image node) is almost always a
        // background/fill node — tint it so the pill picks up the flair color
        // even when the background isn't drawn by the node itself.
        if (object_getClass(contentNode) == ApolloClassASDisplayNode) {
            ((void (*)(id, SEL, id))objc_msgSend)(contentNode, @selector(setBackgroundColor:), [UIColor clearColor]);
        }
    }
}

// Re-impose our recovered flair foreground color onto an attributed string that
// Apollo is about to set on a tagged flair text node. Returns the input
// untouched for any node we don't own, or when the color is already present.
static NSAttributedString *ApolloFlairRecolorAttributedForNode(id node, NSAttributedString *input) {
    UIColor *foreground = objc_getAssociatedObject(node, &kApolloFlairTextNodeForegroundKey);
    if (!foreground) return input;
    if (![input isKindOfClass:[NSAttributedString class]] || input.length == 0) return input;
    UIColor *existing = [input attribute:NSForegroundColorAttributeName atIndex:0 effectiveRange:NULL];
    if ([existing isEqual:foreground]) return input;
    NSMutableAttributedString *recolored = [input mutableCopy];
    [recolored addAttribute:NSForegroundColorAttributeName value:foreground range:NSMakeRange(0, recolored.length)];
    return recolored;
}

static void ApolloFlairApply(id node, BOOL allowTextRecolor) {
    if (!sEnableFlairColors || !node) return;

    NSArray *flairs = ApolloFlairSwiftArrayIvar(node, "flairs");
    if (flairs.count == 0) return;

    // Reuse the colors we resolved the first time for this node, so the color
    // stays stable across app foreground / re-display without re-walking the
    // supernode chain.
    UIColor *background = objc_getAssociatedObject(node, &kApolloFlairNodeResolvedBackgroundKey);
    UIColor *textColor = objc_getAssociatedObject(node, &kApolloFlairNodeResolvedTextKey);

    if (!background) {
        // Reddit's assigned color for this exact post/comment, or nothing:
        // a flair Reddit left uncolored keeps Apollo's default styling. Unknown
        // (not in a cell yet) is retried on the next lifecycle callback.
        if (ApolloFlairResolveColors(node, flairs, &background, &textColor) != ApolloFlairResolutionColor || !background) return;
        objc_setAssociatedObject(node, &kApolloFlairNodeResolvedBackgroundKey, background, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(node, &kApolloFlairNodeResolvedTextKey, textColor, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    ApolloFlairSetBackground(node, background);

    // Recolor is now idempotent (ApolloFlairRecolorTextNodes skips text nodes
    // already carrying our color), so it's safe to re-run on every render pass.
    // We no longer set a permanent guard — that one-shot guard caused flairs to
    // revert to Apollo's default grey after the app returned from background,
    // because the content text nodes get rebuilt and our recolor was blocked.
    if (allowTextRecolor) {
        NSArray *contentNodes = ApolloFlairSwiftArrayIvar(node, "contentNodes");
        ApolloFlairRecolorTextNodes(contentNodes, textColor);
    }
}

// Recover flair colors for any model produced from a single JSON dictionary.
static void ApolloFlairRecoverForModel(id model, NSDictionary *json) {
    if (!model || ![json isKindOfClass:[NSDictionary class]]) return;
    @try {
        Class linkClass = ApolloClassRDKLink;
        Class commentClass = ApolloClassRDKComment;
        if (linkClass && [model isMemberOfClass:linkClass]) {
            ApolloFlairRecoverColors(model, json, YES);
        } else if (commentClass && [model isMemberOfClass:commentClass]) {
            ApolloFlairRecoverColors(model, json, NO);
        }
    } @catch (__unused NSException *exception) {
    }
}

%hook MTLJSONAdapter

// Universal single-object funnel used by RedditKit. RedditKit calls the class
// methods directly (not the instance method), so we must hook here.
+ (id)modelOfClass:(Class)modelClass fromJSONDictionary:(NSDictionary *)JSONDictionary error:(NSError **)error {
    id model = %orig;
    ApolloFlairRecoverForModel(model, JSONDictionary);
    ApolloOwnCommentFlairInspectModel(model);
    return model;
}

// Listing/array funnel — JSON array and model array are index-parallel.
+ (id)modelsOfClass:(Class)modelClass fromJSONArray:(NSArray *)JSONArray error:(NSError **)error {
    id models = %orig;
    if ([models isKindOfClass:[NSArray class]]) {
        NSArray *modelArray = (NSArray *)models;
        BOOL parallel = [JSONArray isKindOfClass:[NSArray class]] && modelArray.count == JSONArray.count;
        for (NSUInteger i = 0; i < modelArray.count; i++) {
            if (parallel) {
                id json = JSONArray[i];
                if ([json isKindOfClass:[NSDictionary class]])
                    ApolloFlairRecoverForModel(modelArray[i], (NSDictionary *)json);
            }
            // Reads the model itself, so it does not need the parallel JSON.
            ApolloOwnCommentFlairInspectModel(modelArray[i]);
        }
    }
    return models;
}

- (id)modelFromJSONDictionary:(NSDictionary *)JSONDictionary error:(NSError **)error {
    id model = %orig;
    ApolloFlairRecoverForModel(model, JSONDictionary);
    ApolloOwnCommentFlairInspectModel(model);
    return model;
}

%end

%hook _TtC6Apollo9FlairNode

- (id)layoutSpecThatFits:(struct CDStruct_90e057aa)constrainedSize {
    id spec = %orig;
    ApolloFlairFixMaxHeight((id)self, spec);
    return spec;
}

- (void)didLoad {
    %orig;
    ApolloFlairApply(self, YES);
}

- (void)didEnterPreloadState {
    %orig;
    // Reapply background + (idempotent) text in case Apollo re-set them after
    // didLoad.
    ApolloFlairApply(self, YES);
}

- (void)didEnterDisplayState {
    %orig;
    // Fires on scroll / re-display (cell reuse). Idempotent reapply.
    ApolloFlairApply(self, YES);
}

- (void)didEnterVisibleState {
    %orig;
    // Fires when the app returns from the background. This reapply is a best-effort
    // reapply, but it is NOT the guarantee: Apollo's v3.4.0 Theme-Manager repaint
    // re-themes the flair pill grey as part of a trait-change cascade that runs
    // independently of — and can land AFTER — this callback, so a lifecycle-timed
    // reapply cannot reliably win the race. The real guarantee is the write-time
    // setBackgroundColor: chokepoint below (mirroring the text chokepoint). We keep
    // this reapply because it's cheap and idempotent and covers the non-race paths.
    ApolloFlairApply(self, YES);
}

// Write-time chokepoint for the flair PILL BACKGROUND — the missing half of the
// #391 fix. #391 hardened the flair TEXT color with a setAttributedText:
// chokepoint (below) but left the pill background protected only by the
// lifecycle-callback reapply above (ApolloFlairSetBackground, run only from
// ApolloFlairApply). That reapply is a race with no last-writer guarantee: on app
// foreground Apollo re-themes the flair pill to its default grey as part of a
// trait-change / Theme-Manager repaint that runs independently of — and can land
// after — didEnterVisibleState, so the grey write is the final writer and the
// pill stays grey until the next scroll (didEnterDisplayState re-runs
// ApolloFlairApply). We close that race the same way the text color is protected:
// re-impose our memoized background for any FlairNode we've colored, regardless of
// which path issued the grey write. Strict no-op for any flair we never colored
// and when the feature is off.
- (void)setBackgroundColor:(UIColor *)color {
    ApolloHolidayHollyFlairRethemed(self);
    if (!sEnableFlairColors) {
        %orig;
        return;
    }

    UIColor *memo = objc_getAssociatedObject(self, &kApolloFlairNodeResolvedBackgroundKey);
    // Never-colored flair (feature was off when it rendered, or we chose not to
    // color it): pass straight through, behaves exactly like stock.
    if (!memo) {
        %orig;
        return;
    }
    // Our own write (ApolloFlairSetBackground sets exactly this color): pass it
    // through unchanged — no substitution, so there is no write loop. (%orig is the
    // raw setter IMP and never re-enters this hook; this branch just avoids the
    // redundant corner-radius/text work below on our own writes.)
    if ([color isEqual:memo]) {
        %orig;
        return;
    }

    // Apollo tried to paint grey — re-impose our color and restore the pill
    // geometry ApolloFlairSetBackground normally sets.
    %orig(memo);
    ((void (*)(id, SEL, double))objc_msgSend)(self, @selector(setCornerRadius:), 4.0);
    ((void (*)(id, SEL, BOOL))objc_msgSend)(self, @selector(setClipsToBounds:), !ApolloHolidayHollyKeepsFlairUnclipped(self));

    // Apollo rebuilds the content text nodes on the same re-theme; the rebuilt
    // nodes are fresh and untagged, so the setAttributedText: chokepoint no-ops on
    // them until ApolloFlairApply runs again (a scroll). Re-tag and recolor the
    // CURRENT content nodes here so the text survives the re-theme too, without
    // waiting for a scroll. Idempotent; reentrancy-guarded.
    if (!objc_getAssociatedObject(self, &kApolloFlairReentrancyKey)) {
        objc_setAssociatedObject(self, &kApolloFlairReentrancyKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        NSArray *contentNodes = ApolloFlairSwiftArrayIvar(self, "contentNodes");
        UIColor *memoText = objc_getAssociatedObject(self, &kApolloFlairNodeResolvedTextKey);
        ApolloFlairRecolorTextNodes(contentNodes, memoText);
        objc_setAssociatedObject(self, &kApolloFlairReentrancyKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

%end

#pragma mark - Text-node re-theme chokepoint

// Apollo overwrites a flair's content text node back to its default grey on a
// number of pathways that don't reliably re-fire Texture's interface-state
// callbacks — most importantly when the app returns from the background. To
// guarantee our color survives all of them, we intercept setAttributedText: on
// the text node classes and re-impose our recovered foreground for any node we
// previously tagged in ApolloFlairRecolorTextNodes. This is the same proven
// pattern ApolloTranslation uses for translated comment bodies. Strict no-op
// for every untagged node, so the rest of the app is unaffected.

%hook ASTextNode

- (void)setAttributedText:(NSAttributedString *)attributedText {
    if (!sEnableFlairColors) {
        %orig;
        return;
    }
    %orig(ApolloFlairRecolorAttributedForNode(self, attributedText));
}

%end

%hook ASTextNode2

- (void)setAttributedText:(NSAttributedString *)attributedText {
    if (!sEnableFlairColors) {
        %orig;
        return;
    }
    %orig(ApolloFlairRecolorAttributedForNode(self, attributedText));
}

%end

#pragma mark - Constructor

%ctor {
    sApolloFlairRecords = [NSCache new];
    sApolloFlairRecords.countLimit = 4000;
}
