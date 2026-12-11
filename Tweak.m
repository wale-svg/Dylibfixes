// RbxBoost v2
//  1) Caps the Metal drawable resolution (simple, works regardless of engine flags).
//  2) Writes render-performance flags straight into RobloxLib's flag storage at runtime,
//     which skips the client's flag allowlist (the reason ClientAppSettings.json did nothing).
// Only a fixed list of render/perf flags can be changed. Plain ObjC + dyld APIs, no JIT needed.
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>
#import <mach-o/dyld.h>
#import <mach-o/getsect.h>
#import <mach-o/loader.h>
#include <string.h>
#include <stdlib.h>
#include <unistd.h>

// ---------- config ----------
static CGFloat gScale = 0.70;  // Documents/rbx_scale.txt overrides (0.3 to 1.0; 1.0 = off)

// Perf-only flags this tweak is allowed to touch (all 32-bit ints in RobloxLib).
static const char *kAllowed[] = {
    "DebugDynamicRenderKiloPixels",        // fixed render-target pixel budget (default -1 = off)
    "DebugAutomaticDRSAreaScaleOverrideTenths", // dynamic-resolution area scale override (default -1)
    "DebugRUScaleOverridePercent",
    "DebugForceMSAASamples",               // 0 = auto
    "DebugFRMOptionalMSAALevelOverride",
    "DebugFRMQualityLevelOverride",        // force the frame-rate-manager quality level
    "MetalDrawableCountOverride",
    "FRMDrawDistanceScalePercent",         // default 100
    "DebugTextureManagerSkipMips",
    "DebugAdditionalNumberOfMipsToSkipForNonAlbedoTextures",
    "DebugSyntheticLodDistanceScale",      // default 700
    "DebugRenderMeshForceLod",             // default -1
    NULL
};

// Layout decoded from the ls_rbx_fflags section of RobloxLib 2.748.x (arm64).
typedef struct {
    const char *name;
    size_t      nameLen;
    void       *storage;
    uint32_t    kind;   // 1 = static (FInt), 2 = dynamic (DFInt)
    uint32_t    type;   // 0 = bool, 2 = int32, 3 = string, 4 = log
} RbxFlagReg;

// ---------- helpers ----------
static NSString *docsPath(NSString *f) {
    NSArray *d = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    return [d.firstObject stringByAppendingPathComponent:f];
}

static void swizzle(Class c, SEL orig, SEL repl) {
    Method a = class_getInstanceMethod(c, orig), b = class_getInstanceMethod(c, repl);
    if (a && b) method_exchangeImplementations(a, b);
}

static BOOL isAllowed(NSString *n) {
    for (int i = 0; kAllowed[i]; i++) if (strcmp(kAllowed[i], n.UTF8String) == 0) return YES;
    return NO;
}

// Documents/rbx_flags.txt, one per line:  FlagName=123   (# starts a comment)
static NSDictionary<NSString *, NSNumber *> *readWanted(NSMutableArray *problems) {
    NSString *s = [NSString stringWithContentsOfFile:docsPath(@"rbx_flags.txt") encoding:NSUTF8StringEncoding error:nil];
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    for (NSString *raw in [s componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSString *line = [[raw componentsSeparatedByString:@"#"].firstObject
                          stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (!line.length) continue;
        NSArray *kv = [line componentsSeparatedByString:@"="];
        if (kv.count != 2) { [problems addObject:[@"bad line: " stringByAppendingString:line]]; continue; }
        NSString *k = [kv[0] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        NSString *v = [kv[1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (!isAllowed(k)) { [problems addObject:[@"not in allowed list: " stringByAppendingString:k]]; continue; }
        out[k] = @(v.intValue);
    }
    return out;
}

static const struct mach_header_64 *findRobloxLib(void) {
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const char *n = _dyld_get_image_name(i);
        if (n && strstr(n, "RobloxLib.framework/RobloxLib"))
            return (const struct mach_header_64 *)_dyld_get_image_header(i);
    }
    return NULL;
}

static void logLine(NSString *line) {
    NSLog(@"[RbxBoost] %@", line);
    NSString *p = docsPath(@"rbxboost_log.txt");
    NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:p];
    if (!h) { [@"" writeToFile:p atomically:YES encoding:NSUTF8StringEncoding error:nil]; h = [NSFileHandle fileHandleForWritingAtPath:p]; }
    [h seekToEndOfFile];
    [h writeData:[[line stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding]];
    [h closeFile];
}

// One pass: read the file, locate flags, write values. Logs only when something changes.
static void applyFlags(NSMutableDictionary<NSString *, NSNumber *> *lastApplied, BOOL *loggedMissingLib) {
    const struct mach_header_64 *hdr = findRobloxLib();
    if (!hdr) { if (!*loggedMissingLib) { logLine(@"RobloxLib not loaded yet"); *loggedMissingLib = YES; } return; }

    NSMutableArray *problems = [NSMutableArray array];
    NSDictionary *wanted = readWanted(problems);
    for (NSString *p in problems) logLine(p);
    if (!wanted.count) return;

    unsigned long size = 0;
    const RbxFlagReg *const *tbl = (const RbxFlagReg *const *)getsectiondata(hdr, "__DATA_CONST", "ls_rbx_fflags", &size);
    if (!tbl || size < sizeof(void *)) { logLine(@"ls_rbx_fflags section not found (different RobloxLib layout?)"); return; }
    size_t n = size / sizeof(void *);

    NSMutableSet *found = [NSMutableSet set];
    for (size_t i = 0; i < n; i++) {
        const RbxFlagReg *r = tbl[i];
        if (!r || !r->name || r->nameLen == 0 || r->nameLen > 96 || !r->storage) continue;
        if (r->type != 2) continue; // int32 flags only
        NSString *nm = [[NSString alloc] initWithBytes:r->name length:r->nameLen encoding:NSASCIIStringEncoding];
        NSNumber *want = wanted[nm];
        if (!want) continue;
        [found addObject:nm];
        volatile int32_t *p = (volatile int32_t *)r->storage;
        int32_t before = *p;
        *p = (int32_t)want.intValue;
        if (![lastApplied[nm] isEqualToNumber:want]) {
            logLine([NSString stringWithFormat:@"%@: %d -> %d (kind=%u)", nm, before, want.intValue, r->kind]);
            lastApplied[nm] = want;
        }
    }
    for (NSString *k in wanted) if (![found containsObject:k] && !lastApplied[k]) {
        logLine([@"flag not found as int32: " stringByAppendingString:k]);
        lastApplied[k] = @(-999999);
    }
}

// ---------- Metal resolution cap ----------
@interface CAMetalLayer (RbxBoost) @end
@implementation CAMetalLayer (RbxBoost)
- (void)rbx_setDrawableSize:(CGSize)size {
    CGFloat native = UIScreen.mainScreen.nativeScale;
    CGSize b = self.bounds.size;
    if (gScale < 0.999 && b.width > 0 && b.height > 0) {
        CGFloat maxW = floor(b.width  * native * gScale / 2) * 2;
        CGFloat maxH = floor(b.height * native * gScale / 2) * 2;
        size.width  = MIN(size.width,  maxW);   // absolute cap, never compounds
        size.height = MIN(size.height, maxH);
    }
    [self rbx_setDrawableSize:size];
}
@end

__attribute__((constructor))
static void rbxboost_init(void) {
    NSString *s = [NSString stringWithContentsOfFile:docsPath(@"rbx_scale.txt") encoding:NSUTF8StringEncoding error:nil];
    float v = s.floatValue;
    if (v >= 0.3f && v <= 1.0f) gScale = v;
    swizzle([CAMetalLayer class], @selector(setDrawableSize:), @selector(rbx_setDrawableSize:));

    [@"" writeToFile:docsPath(@"rbxboost_log.txt") atomically:YES encoding:NSUTF8StringEncoding error:nil];
    logLine([NSString stringWithFormat:@"loaded, scale=%.2f", gScale]);

    // Re-apply for the life of the app: the engine and the flag reloader can reset values,
    // and re-reading the file means edits take effect without reinstalling.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSMutableDictionary *last = [NSMutableDictionary dictionary];
        BOOL missing = NO;
        for (int tick = 0; ; tick++) {
            @autoreleasepool { applyFlags(last, &missing); }
            sleep(tick < 180 ? 1 : 10);
        }
    });
}
