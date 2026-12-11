// RbxBoost v4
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
static CGFloat gScale = 1.0;   // OFF by default: the engine reads the drawable size as the screen size, so lowering it zooms the UI. Documents/rbx_scale.txt can override (0.3 to 1.0).

// Perf-only flags this tweak is allowed to touch. type: 2 = 32-bit int, 0 = bool.
typedef struct { const char *name; uint32_t type; } AllowedFlag;
static const AllowedFlag kAllowed[] = {
    // resolution / pixel budget
    {"DebugDynamicRenderKiloPixels", 2},   // fixed render-target pixel budget (default -1 = off)
    {"DebugAutomaticDRSAreaScaleOverrideTenths", 2}, // dynamic-resolution area scale override (default -1)
    {"DebugRUScaleOverridePercent", 2},
    // frame-rate manager: make the engine's auto-quality chase a frame-time target
    {"FRMUseConstantFrameTimeTarget", 0},
    {"FRMConstantFrameTimeTargetMs", 2},          // default 0
    {"FRMConstantFrameTimeTargetMsStatic", 2},    // default 0
    {"FRMUseSteppedFrameTimeTarget", 0},
    {"FRMUseStaticTargetModes", 0},
    {"FRMSteppedTargetFloorMs", 2},               // default 34
    {"FRMSteppedTargetEndpointMs", 2},            // default 19
    // graphics optimization mode (Performance / Balanced / Quality)
    {"GraphicsOptimizationModeMVPExposureEnrollment", 0},
    {"GraphicsOptimizationModeFRMFrameRateTarget", 2},   // default 60
    {"GraphicsOptimizationModeMinFrameTimeTargetMs", 2}, // default 19
    {"GraphicsOptimizationModeMaxFrameTimeTargetMs", 2}, // default 80
    {"GraphicsOptimizationModePerformanceScalePercent", 2}, // default 100
    {"GraphicsOptimizationModeBalancedScalePercent", 2},
    {"GraphicsOptimizationModeQualityScalePercent", 2},
    {"GraphicsOptimizationModePerformanceBiasPercent", 2},
    // quality / distance / extras
    {"DebugFRMQualityLevelOverride", 2},
    {"DebugForceMSAASamples", 2},                 // 0 = auto
    {"DebugFRMOptionalMSAALevelOverride", 2},
    {"FRMDrawDistanceScalePercent", 2},           // default 100
    {"FRMFinalDistanceMaxStuds", 2},              // default 9999999
    {"FRMMaxGrassDistance", 2},                   // default 290
    {"FRMMinGrassDistance", 2},                   // default 100
    {"FRMUseParticleCountBudget", 0},
    {"FRMParticleBudgetMaxLerp", 2},              // default 8000
    {"FRMParticleBudgetMinLerp", 2},              // default 400
    {"FRMDisableCloudsAtLowQL", 0},
    {"RenderConstantFogAtLowQL", 0},
    {"DebugTextureManagerSkipMips", 2},
    {"DebugAdditionalNumberOfMipsToSkipForNonAlbedoTextures", 2},
    {"DebugSyntheticLodDistanceScale", 2},        // default 700
    {"DebugRenderMeshForceLod", 2},               // default -1
    {"MetalDrawableCountOverride", 2},
    // hitch / dip reducers
    {"GraphicsMetalNoShaderRelease", 0},          // keep compiled shaders alive instead of releasing them
    {"GraphicsMetalMTShaderLoading", 0},          // compile shaders on worker threads (default off)
    {"GraphicsMetalMTShaderLoadingThreadCount", 2}, // default 8
    {"RenderTextureProcessingBudgetMilliseconds", 2}, // per-frame texture upload budget, default 4
    {"PerformanceControlComputePrimaryCapTargetFps", 0}, // keep any battery/thermal FPS cap off
    // texture cache ("orphan" = textures kept in memory after they stop being used)
    {"RenderTextureOrphanBudgetMB", 2},           // default 64
    {"RenderTextureOrphanMaxBudgetMB", 2},        // default 64
    {"DebugDisplayFPS", 0},                       // on-screen FPS counter
    {NULL, 0}
};
static BOOL gMetalHUD = NO;  // set by the line "MetalHUD=1" in rbx_flags.txt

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

static const AllowedFlag *allowedFlag(NSString *n) {
    for (int i = 0; kAllowed[i].name; i++) if (strcmp(kAllowed[i].name, n.UTF8String) == 0) return &kAllowed[i];
    return NULL;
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
        if ([k isEqualToString:@"MetalHUD"]) { gMetalHUD = (v.intValue != 0); continue; }
        if ([k isEqualToString:@"ShaderCache"]) continue; // handled once at launch
        if (!allowedFlag(k)) { [problems addObject:[@"not in allowed list: " stringByAppendingString:k]]; continue; }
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
    static NSMutableSet *seenProblems;
    if (!seenProblems) seenProblems = [NSMutableSet set];
    for (NSString *p in problems) if (![seenProblems containsObject:p]) { [seenProblems addObject:p]; logLine(p); }
    if (!wanted.count) return;

    unsigned long size = 0;
    const RbxFlagReg *const *tbl = (const RbxFlagReg *const *)getsectiondata(hdr, "__DATA_CONST", "ls_rbx_fflags", &size);
    if (!tbl || size < sizeof(void *)) { logLine(@"ls_rbx_fflags section not found (different RobloxLib layout?)"); return; }
    size_t n = size / sizeof(void *);

    NSMutableSet *found = [NSMutableSet set];
    for (size_t i = 0; i < n; i++) {
        const RbxFlagReg *r = tbl[i];
        if (!r || !r->name || r->nameLen == 0 || r->nameLen > 96 || !r->storage) continue;
        NSString *nm = [[NSString alloc] initWithBytes:r->name length:r->nameLen encoding:NSASCIIStringEncoding];
        NSNumber *want = wanted[nm];
        if (!want) continue;
        const AllowedFlag *af = allowedFlag(nm);
        if (!af || r->type != af->type) continue;   // only write when the engine's type matches ours
        [found addObject:nm];
        int32_t before, after;
        if (af->type == 0) {
            volatile uint8_t *p = (volatile uint8_t *)r->storage;
            before = *p; *p = want.intValue ? 1 : 0; after = *p;
        } else {
            volatile int32_t *p = (volatile int32_t *)r->storage;
            before = *p; *p = (int32_t)want.intValue; after = *p;
        }
        if (![lastApplied[nm] isEqualToNumber:want]) {
            logLine([NSString stringWithFormat:@"%@: %d -> %d (%s, kind=%u)", nm, before, after, af->type ? "int" : "bool", r->kind]);
            lastApplied[nm] = want;
        }
    }
    for (NSString *k in wanted) if (![found containsObject:k] && !lastApplied[k]) {
        logLine([@"flag not found (or type mismatch): " stringByAppendingString:k]);
        lastApplied[k] = @(-999999);
    }
}

// ---------- Persistent shader cache (MTLBinaryArchive) ----------
// Saves compiled GPU pipelines to Documents/rbx_shadercache.metalarchive so later sessions skip compiling.
// Enabled by the line "ShaderCache=1" in rbx_flags.txt (read once at launch). Delete the archive file to reset.
// How: each render-pipeline creation first tries the archive with FailOnBinaryArchiveMiss (a hit is fast, a miss
// fails fast), then falls back to the engine's normal path and adds the result to the archive in the background.
typedef id (*RbxOrig1)(id, SEL, MTLRenderPipelineDescriptor *, NSError **);
typedef id (*RbxOrig2)(id, SEL, MTLRenderPipelineDescriptor *, MTLPipelineOption, MTLAutoreleasedRenderPipelineReflection *, NSError **);
typedef void (*RbxOrig3)(id, SEL, MTLRenderPipelineDescriptor *, MTLNewRenderPipelineStateCompletionHandler);
typedef void (*RbxOrig4)(id, SEL, MTLRenderPipelineDescriptor *, MTLPipelineOption, MTLNewRenderPipelineStateWithReflectionCompletionHandler);

static id<MTLBinaryArchive> gArchive;
static dispatch_queue_t gCacheQ;
static NSURL *gCacheURL;
static BOOL gCacheDirty;
static int gCacheHit, gCacheMiss, gAddOK, gAddFail;
static IMP gOrig1, gOrig2, gOrig3, gOrig4;
static SEL gSel1, gSel2, gSel3, gSel4;
static dispatch_source_t gSaveTimer;

static BOOL fileWantsShaderCache(void) {
    NSString *s = [NSString stringWithContentsOfFile:docsPath(@"rbx_flags.txt") encoding:NSUTF8StringEncoding error:nil];
    for (NSString *raw in [s componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSString *line = [[raw componentsSeparatedByString:@"#"].firstObject
                          stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if ([line isEqualToString:@"ShaderCache=1"]) return YES;
    }
    return NO;
}

static void ensureArchive(id<MTLDevice> dev) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSFileManager *fm = NSFileManager.defaultManager;
        MTLBinaryArchiveDescriptor *d = [[MTLBinaryArchiveDescriptor alloc] init];
        NSError *e = nil;
        id<MTLBinaryArchive> a = nil;
        if ([fm fileExistsAtPath:gCacheURL.path]) {
            d.url = gCacheURL;
            a = [dev newBinaryArchiveWithDescriptor:d error:&e];
            if (!a) {
                logLine([@"shader cache load failed, starting fresh: " stringByAppendingString:e.localizedDescription ?: @"?"]);
                [fm removeItemAtURL:gCacheURL error:nil];
            }
        }
        if (!a) {
            e = nil;
            d.url = nil;
            a = [dev newBinaryArchiveWithDescriptor:d error:&e];
        }
        gArchive = a;
        logLine(a ? @"shader cache ready" : [@"shader cache unavailable: " stringByAppendingString:e.localizedDescription ?: @"?"]);
    });
}

static void saveArchive(void) { // runs on gCacheQ
    if (!gArchive || !gCacheDirty) return;
    gCacheDirty = NO;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *tmp = [gCacheURL URLByAppendingPathExtension:@"tmp"];
    [fm removeItemAtURL:tmp error:nil];
    NSError *e = nil;
    if ([gArchive serializeToURL:tmp error:&e]) {
        [fm removeItemAtURL:gCacheURL error:nil];
        [fm moveItemAtURL:tmp toURL:gCacheURL error:&e];
        NSDictionary *attrs = [fm attributesOfItemAtPath:gCacheURL.path error:nil];
        logLine([NSString stringWithFormat:@"shader cache saved: %llu bytes, hits %d, misses %d",
                 [attrs[NSFileSize] unsignedLongLongValue], gCacheHit, gCacheMiss]);
    } else {
        logLine([@"shader cache save failed: " stringByAppendingString:e.localizedDescription ?: @"?"]);
        gCacheDirty = YES;
    }
}

static void enqueueAdd(MTLRenderPipelineDescriptor *d) {
    dispatch_async(gCacheQ, ^{
        NSError *e = nil;
        if (gArchive && [gArchive addRenderPipelineFunctionsWithDescriptor:d error:&e]) {
            gCacheDirty = YES; gAddOK++;
        } else {
            gAddFail++;
            if (gAddFail <= 5) logLine([@"shader cache add failed: " stringByAppendingString:e.localizedDescription ?: @"unknown"]);
        }
    });
}

static MTLRenderPipelineDescriptor *withArchive(MTLRenderPipelineDescriptor *desc) {
    MTLRenderPipelineDescriptor *d2 = [desc copy];
    d2.binaryArchives = @[gArchive];
    return d2;
}

static void hookMethod(Class c, SEL s, id block, IMP *origOut) {
    Method m = class_getInstanceMethod(c, s);
    if (!m) { logLine([@"shader cache: method missing: " stringByAppendingString:NSStringFromSelector(s)]); return; }
    *origOut = method_getImplementation(m);
    class_replaceMethod(c, s, imp_implementationWithBlock(block), method_getTypeEncoding(m));
}

static void installShaderCache(void) {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev) { logLine(@"shader cache: no Metal device"); return; }
    Class c = object_getClass(dev);
    gCacheURL = [NSURL fileURLWithPath:docsPath(@"rbx_shadercache.metalarchive")];
    gCacheQ = dispatch_queue_create("rbxboost.shadercache", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_BACKGROUND, 0));

    gSel1 = @selector(newRenderPipelineStateWithDescriptor:error:);
    gSel2 = @selector(newRenderPipelineStateWithDescriptor:options:reflection:error:);
    gSel3 = @selector(newRenderPipelineStateWithDescriptor:completionHandler:);
    gSel4 = @selector(newRenderPipelineStateWithDescriptor:options:completionHandler:);
    // grab all originals first, then replace
    Method m1 = class_getInstanceMethod(c, gSel1), m2 = class_getInstanceMethod(c, gSel2);
    Method m3 = class_getInstanceMethod(c, gSel3), m4 = class_getInstanceMethod(c, gSel4);
    if (!m1 || !m2 || !m3 || !m4) { logLine(@"shader cache: device class lacks expected methods, not installing"); return; }
    gOrig1 = method_getImplementation(m1); gOrig2 = method_getImplementation(m2);
    gOrig3 = method_getImplementation(m3); gOrig4 = method_getImplementation(m4);

    IMP dummy = NULL;
    hookMethod(c, gSel1, ^id(id self_, MTLRenderPipelineDescriptor *desc, NSError **err) {
        ensureArchive(self_);
        if (!gArchive) return ((RbxOrig1)gOrig1)(self_, gSel1, desc, err);
        MTLRenderPipelineDescriptor *d2 = withArchive(desc);
        NSError *e1 = nil;
        id ps = ((RbxOrig2)gOrig2)(self_, gSel2, d2, MTLPipelineOptionFailOnBinaryArchiveMiss, NULL, &e1);
        if (ps) { __atomic_add_fetch(&gCacheHit, 1, __ATOMIC_RELAXED); if (err) *err = nil; return ps; }
        __atomic_add_fetch(&gCacheMiss, 1, __ATOMIC_RELAXED);
        ps = ((RbxOrig1)gOrig1)(self_, gSel1, d2, err);
        if (ps) enqueueAdd(d2);
        return ps;
    }, &dummy);

    hookMethod(c, gSel2, ^id(id self_, MTLRenderPipelineDescriptor *desc, MTLPipelineOption opt,
                             MTLAutoreleasedRenderPipelineReflection *refl, NSError **err) {
        ensureArchive(self_);
        if (!gArchive) return ((RbxOrig2)gOrig2)(self_, gSel2, desc, opt, refl, err);
        MTLRenderPipelineDescriptor *d2 = withArchive(desc);
        NSError *e1 = nil;
        id ps = ((RbxOrig2)gOrig2)(self_, gSel2, d2, opt | MTLPipelineOptionFailOnBinaryArchiveMiss, refl, &e1);
        if (ps) { __atomic_add_fetch(&gCacheHit, 1, __ATOMIC_RELAXED); if (err) *err = nil; return ps; }
        __atomic_add_fetch(&gCacheMiss, 1, __ATOMIC_RELAXED);
        ps = ((RbxOrig2)gOrig2)(self_, gSel2, d2, opt, refl, err);
        if (ps) enqueueAdd(d2);
        return ps;
    }, &dummy);

    hookMethod(c, gSel3, ^void(id self_, MTLRenderPipelineDescriptor *desc, MTLNewRenderPipelineStateCompletionHandler h) {
        ensureArchive(self_);
        if (!gArchive) { ((RbxOrig3)gOrig3)(self_, gSel3, desc, h); return; }
        MTLRenderPipelineDescriptor *d2 = withArchive(desc);
        MTLNewRenderPipelineStateWithReflectionCompletionHandler tryH =
            ^(id<MTLRenderPipelineState> ps, MTLRenderPipelineReflection *r, NSError *e) {
                if (ps) { __atomic_add_fetch(&gCacheHit, 1, __ATOMIC_RELAXED); h(ps, nil); return; }
                __atomic_add_fetch(&gCacheMiss, 1, __ATOMIC_RELAXED);
                ((RbxOrig3)gOrig3)(self_, gSel3, d2, ^(id<MTLRenderPipelineState> ps2, NSError *e2) {
                    if (ps2) enqueueAdd(d2);
                    h(ps2, e2);
                });
            };
        ((RbxOrig4)gOrig4)(self_, gSel4, d2, MTLPipelineOptionFailOnBinaryArchiveMiss, tryH);
    }, &dummy);

    hookMethod(c, gSel4, ^void(id self_, MTLRenderPipelineDescriptor *desc, MTLPipelineOption opt,
                               MTLNewRenderPipelineStateWithReflectionCompletionHandler h) {
        ensureArchive(self_);
        if (!gArchive) { ((RbxOrig4)gOrig4)(self_, gSel4, desc, opt, h); return; }
        MTLRenderPipelineDescriptor *d2 = withArchive(desc);
        MTLNewRenderPipelineStateWithReflectionCompletionHandler tryH =
            ^(id<MTLRenderPipelineState> ps, MTLRenderPipelineReflection *r, NSError *e) {
                if (ps) { __atomic_add_fetch(&gCacheHit, 1, __ATOMIC_RELAXED); h(ps, r, nil); return; }
                __atomic_add_fetch(&gCacheMiss, 1, __ATOMIC_RELAXED);
                ((RbxOrig4)gOrig4)(self_, gSel4, d2, opt, ^(id<MTLRenderPipelineState> ps2, MTLRenderPipelineReflection *r2, NSError *e2) {
                    if (ps2) enqueueAdd(d2);
                    h(ps2, r2, e2);
                });
            };
        ((RbxOrig4)gOrig4)(self_, gSel4, d2, opt | MTLPipelineOptionFailOnBinaryArchiveMiss, tryH);
    }, &dummy);

    // Save to disk every 45 s (only if something new was added) and when the app goes to the background.
    gSaveTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gCacheQ);
    dispatch_source_set_timer(gSaveTimer, dispatch_time(DISPATCH_TIME_NOW, 45 * NSEC_PER_SEC), 45 * NSEC_PER_SEC, 5 * NSEC_PER_SEC);
    dispatch_source_set_event_handler(gSaveTimer, ^{
        static int lastH = -1, lastM = -1, lastOK = -1, lastF = -1;
        if (gCacheHit != lastH || gCacheMiss != lastM || gAddOK != lastOK || gAddFail != lastF) {
            lastH = gCacheHit; lastM = gCacheMiss; lastOK = gAddOK; lastF = gAddFail;
            logLine([NSString stringWithFormat:@"shader cache status: hits %d, misses %d, added %d, add failures %d",
                     gCacheHit, gCacheMiss, gAddOK, gAddFail]);
        }
        saveArchive();
    });
    dispatch_resume(gSaveTimer);
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil
        usingBlock:^(NSNotification *n) {
            __block UIBackgroundTaskIdentifier bg = [UIApplication.sharedApplication beginBackgroundTaskWithExpirationHandler:^{}];
            dispatch_async(gCacheQ, ^{
                saveArchive();
                if (bg != UIBackgroundTaskInvalid) [UIApplication.sharedApplication endBackgroundTask:bg];
            });
        }];
    logLine(@"shader cache hooks installed");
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
    if (gMetalHUD) { // Metal performance HUD (iOS 16+); looked up at runtime so it can't break the build
        SEL sel = NSSelectorFromString(@"setDeveloperHUDProperties:");
        if ([self respondsToSelector:sel])
            [self performSelector:sel withObject:@{@"mode": @"default"}];
    }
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
    if (fileWantsShaderCache()) installShaderCache();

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
